"""Windows-only worker regressions. Loopback only, isolated queue, allow 260 MiB.

python -B tests/transfer_events.py [--exe path/to/dldm.exe] [--baseline old.exe]
Add --cooldown for a long server backoff and idle lane recovery (330 MiB free).
Uses psutil for Windows *process* I/O counters, not physical disk activity.
"""
import argparse
from contextlib import closing
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import tempfile
import threading
import time

import psutil


ROOT = Path(__file__).resolve().parents[1] / 'build'
MIB = 1 << 20
BODY = memoryview(hashlib.shake_256(b'DLDM-offset-batch').digest(64 * MIB + 379))
DIGEST = hashlib.sha256(BODY).hexdigest()


class Source(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    disable_nagle_algorithm = True

    def log_message(self, *args):
        pass

    def handle(self):
        try:
            super().handle()
        except ConnectionResetError:
            # Canceled clients may also reset while waiting for the next GET.
            self.close_connection = True

    def do_GET(self):
        match = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if not match:
            return self.send_error(400)
        first, last = map(int, match.groups())
        size = (1 << 56) if self.path == '/full' else len(BODY)
        probe = first == last == 0 and not self.headers.get('If-Range')
        server = self.server
        if self.path == '/full' and not probe:
            server.requested_oversize_body = True
            return self.send_error(400)
        if self.path == '/cooldown' and first and not server.throttled.is_set():
            self.send_response(429)
            self.send_header('Retry-After', '12')
            self.send_header('Content-Length', '0')
            self.end_headers()
            server.throttled.set()
            return
        self.send_response(206)
        self.send_header('ETag', '"test-v1"')
        self.send_header('Content-Length', str(last + 1 - first))
        self.send_header('Content-Range', f'bytes {first}-{last}/{size}')
        self.end_headers()
        if probe:
            self.wfile.write(BODY[0:1])
            return
        # Ensure the first post-cooldown range lasts long enough for the
        # scheduler to increase the target and actually recreate lane two.
        recovering = self.path == '/cooldown' and first > 0
        paced = self.path.startswith('/parallel') or recovering
        with server.lock:
            if paced:
                server.active += 1
                server.peak = max(server.peak, server.active)
        try:
            epoch = time.monotonic()
            for pos in range(first, last + 1, 65536):
                part = BODY[pos:min(pos + 65536, last + 1)]
                if paced:
                    due = epoch + (pos - first + len(part)) / ((8 if recovering else 2) * MIB)
                    if due > time.monotonic():
                        time.sleep(max(0, due - time.monotonic()))
                self.wfile.write(part)
                if self.path == '/cooldown' and first == 0 and pos == MIB:
                    # Keep the first lease busy until the second one starts.
                    server.throttled.wait(3)
                    time.sleep(.08)
        except (ConnectionError, TimeoutError):
            self.close_connection = True  # canceled jobs or split tails
        finally:
            if paced:
                with server.lock:
                    server.active -= 1


def until(condition, message, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = condition()
        if value:
            return value
        time.sleep(.025)
    raise AssertionError(message)


def run(server, exe, benchmark_only, cooldown=False):
    with tempfile.TemporaryDirectory(dir=ROOT, prefix='transfer-') as tmp:
        root = Path(tmp)
        env = dict(os.environ, DLDM_HOME=tmp, DLDM_DOWNLOADS=tmp)
        base = f'http://127.0.0.1:{server.server_port}/'

        def cli(*args):
            output = subprocess.run([exe, *args], env=env, capture_output=True, timeout=10)
            assert not output.returncode, (args, output.stdout, output.stderr)
            return json.loads(output.stdout)

        cli('list')
        home = root / 'DLDM'
        with closing(sqlite3.connect(home / 'queue.db', isolation_level=None)) as db:
            db.row_factory = sqlite3.Row

            def job(key):
                row = db.execute("SELECT * FROM jobs WHERE id=?", (key,)).fetchone()
                assert row and row['state'] != 'failed', dict(row) if row else key
                return row

            def complete(key):
                until(lambda: job(key)['state'] == 'completed', 'missing completion', 40)
                with open(job(key)['path'], 'rb') as file:
                    assert hashlib.file_digest(file, 'sha256').hexdigest() == DIGEST

            with subprocess.Popen([exe, 'worker'], env=env) as worker:
                until(lambda: (home / 'worker.lock').exists(), 'worker startup', 3)
                process = psutil.Process(worker.pid)
                try:
                    baseline = process.io_counters()
                    key = cli('add', base+'write', '--segments', '1', '--limit', '32768')['id']
                    complete(key)
                    sample = process.io_counters()
                    report = {name: getattr(sample, name) - getattr(baseline, name)
                              for name in ('read_count', 'read_bytes', 'write_count', 'write_bytes')}
                    print('Single stream, 32 MiB/s limit, SHA-256 OK:', exe.name, report, flush=True)
                    if benchmark_only:
                        return

                    key = cli('add', base+'full')['id']
                    until(lambda: job(key)['state'] == 'paused', 'space guard')
                    assert 'disk space' in job(key)['error'] and not job(key)['filekey']
                    assert not server.requested_oversize_body and not list(root.glob('*.part'))
                    print('OK oversized content-length stopped before temporary file and body', flush=True)

                    key = cli('add', base+'slow', '--limit', '1', '--segments', '16')['id']
                    until(lambda: job(key)['done'] > 0, '1 KiB/s transfer progress', 5)
                    assert job(key)['segments'] == 16
                    started = time.monotonic()
                    cli('cancel', key)
                    until(lambda: not job(key)['filekey'], 'interrupt throttled waiter', 2)
                    assert job(key)['state'] == 'canceled' and not list(root.glob('*.part'))
                    print(f'OK canceled 1 KiB/s job and removed partial in {time.monotonic()-started:.3f}s',
                          flush=True)

                    keys = [cli('add', base+f'parallel{i}', '--segments', '16')['id'] for i in range(3)]
                    for key in keys:
                        complete(key)
                        assert job(key)['segments'] == 16
                    assert 3 <= server.peak <= 16, server.peak
                    print('OK 3 concurrent transfers, SHA-256 OK, peak parallel bodies:', server.peak,
                          flush=True)
                    if cooldown:
                        with server.lock:
                            server.peak = 0
                        key = cli('add', base+'cooldown', '--segments', '2')['id']
                        assert server.throttled.wait(5)
                        time.sleep(1.7)
                        def metrics():
                            return db.execute("SELECT rowid,peak,requests,backoffs FROM transfer_stats WHERE id=?",
                                              (key,)).fetchone()
                        early = metrics()
                        assert early['peak'] == 2 and early['backoffs'] == 1
                        before = process.num_threads()
                        time.sleep(8.7)
                        assert job(key)['state'] == 'running' and metrics() == early
                        after = process.num_threads()
                        complete(key)
                        final = metrics()
                        assert server.peak == 2, 'expected a second live lane after cooldown'
                        assert final['rowid'] == early['rowid'] and final['requests'] > early['requests']
                        print(f'OK 12 s cooldown, threads {before} -> {after}, stable stats row, SHA-256 OK',
                              flush=True)
                finally:
                    for row in db.execute("SELECT id FROM jobs WHERE state IN ('queued','running','probing')"):
                        cli('cancel', row['id'])
                    assert worker.wait(timeout=12) == 0


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--exe', type=Path, default=ROOT / 'dldm.exe')
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--cooldown', action='store_true')
    args = parser.parse_args()
    with ThreadingHTTPServer(('127.0.0.1', 0), Source) as fixture:
        fixture.lock = threading.Lock()
        fixture.active = fixture.peak = 0
        fixture.requested_oversize_body = False
        fixture.throttled = threading.Event()
        thread = threading.Thread(target=fixture.serve_forever, daemon=True)
        thread.start()
        try:
            if args.baseline:
                run(fixture, args.baseline.resolve(), True)
            run(fixture, args.exe.resolve(), False, args.cooldown)
        finally:
            fixture.shutdown()
            thread.join()
