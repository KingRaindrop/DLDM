"""Observe one x64 worker across repeated local transfers. Requires psutil.

No system settings or user jobs are touched. Only the process created by this
test is sampled. Successful files and the test database live in a private tempdir.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from hashlib import sha256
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
import uuid

import psutil


EXE = Path(__file__).resolve().parents[1] / "build" / "dldm.exe"
MIB = 1024 * 1024
BLOCK = bytes(range(256)) * 256


class Server(ThreadingHTTPServer):
    request_queue_size = 64
    lock = threading.Lock()
    connections = live = peak = requests = 0


class Endpoint(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 8

    def log_message(self, *args):
        pass

    def handle(self):
        s = self.server
        with s.lock:
            s.connections += 1
            s.live += 1
            s.peak = max(s.live, s.peak)
        try:
            super().handle()
        except (ConnectionError, TimeoutError):
            pass
        finally:
            with s.lock:
                s.live -= 1

    def do_GET(self):
        match = re.fullmatch(r"/(\d+)/(\d+)\.bin", self.path)
        span = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not match or not span:
            return self.send_error(400)
        size, number = map(int, match.groups())
        start, end = map(int, span.groups())
        if not 0 <= start <= end < size:
            return self.send_error(416)
        with self.server.lock:
            self.server.requests += 1
        self.send_response(206)
        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("ETag", '"stable"')
        if number % 3 == 0:
            self.send_header("Connection", "close")
        self.end_headers()
        # Data is deterministic regardless of where a range starts.
        while start <= end:
            offset = start % len(BLOCK)
            chunk = BLOCK[offset:offset + end - start + 1]
            self.wfile.write(chunk)
            start += len(chunk)
            if start <= end:
                time.sleep(0.002)


def expected(size):
    digest = sha256()
    for _ in range(size // len(BLOCK)):
        digest.update(BLOCK)
    digest.update(BLOCK[:size % len(BLOCK)])
    return digest.hexdigest()


def check_cleanup(root, env):
    # Fill a complete batch with unrelated files. The next batches contain
    # stale records with missing files/directories. They must not be starved,
    # and the worker must still exit when nothing useful remains to do.
    root = Path(root)
    db = root / "DLDM" / "queue.db"
    protected = []
    with closing(sqlite3.connect(db)) as conn:
        for i in range(97):
            key = str(uuid.uuid4())
            parent = root if i < 65 else root / "missing"
            if i < 32:
                part = root / f".dldm-{key}.part"
                part.write_bytes(b"unrelated")
                protected.append(part)
            conn.execute("INSERT INTO jobs(id,secret,path,state,filekey) VALUES(?,'',?,'canceled','moved')",
                         (key, str(parent / f"stale-{i}.bin")))
        conn.commit()
    subprocess.run([EXE, "worker"], env=env, check=True, timeout=8)
    with closing(sqlite3.connect(db)) as conn:
        count, = conn.execute("SELECT count(*) FROM jobs WHERE state='canceled' AND filekey<>''").fetchone()
    assert count == len(protected) and all(f.read_bytes() == b"unrelated" for f in protected)
    print("OK  cancellation cleanup crossed batch boundaries, left unrelated files alone and exited")


def measure(root, server):
    env = dict(os.environ, DLDM_HOME=root, DLDM_DOWNLOADS=root)

    def cli(*args):
        result = subprocess.run([EXE, *args], capture_output=True, env=env, timeout=12)
        assert result.returncode == 0, result.stdout
        return json.loads(result.stdout)

    def submit(index):
        url = f"http://127.0.0.1:{server.server_port}/{size}/{index}.bin"
        return cli("add", url, "--segments", "16", "--sha256", digest)["id"]

    def sample():
        assert worker.poll() is None, "Worker exited before finishing the workload"
        info = process.memory_info()
        return [info.private, info.rss, process.num_handles(), process.num_threads()]

    cli("list")
    worker = subprocess.Popen([EXE, "worker"], env=env)
    process = psutil.Process(worker.pid)
    settled = []
    peak = [0] * 4
    count = total = 0
    try:
        time.sleep(0.2)
        with ThreadPoolExecutor(max_workers=3) as pool:
            for mb in (12, 12, 12, 12, 12, 12, 12, 12, 96):
                size = mb * MIB + 193
                digest = expected(size)
                ids = set(pool.map(submit, range(count, count + 3)))
                assert len(ids) == 3
                deadline = time.monotonic() + 35
                while True:
                    peak = list(map(max, peak, sample()))
                    rows = [t for t in cli("list")["tasks"] if t["id"] in ids]
                    assert len(rows) == 3 and all(t["state"] != "failed" for t in rows), rows
                    if all(t["state"] == "completed" for t in rows):
                        break
                    assert time.monotonic() < deadline, rows
                    time.sleep(0.08)
                assert all(t["size"] == t["done"] == size and 1 <= t["peak"] <= t["requested"] <= 16 for t in rows)
                assert all(Path(t["path"]).stat().st_size == size for t in rows)
                count += len(rows)
                total += size * len(rows)
                time.sleep(0.2)  # let completed lane threads exit before sampling
                post = sample()
                settled.append(post)
                print(f"jobs={count:2} private={post[0]/MIB:.2f}MiB rss={post[1]/MIB:.2f}MiB "
                      f"handles={post[2]} threads={post[3]}", flush=True)
        assert worker.wait(timeout=10) == 0
        deadline = time.monotonic() + 5
        while server.live and time.monotonic() < deadline:
            time.sleep(0.05)
        assert not server.live, "Loopback sockets still open after process exit"
        # Broad regression guards, not a promise of exact memory usage.
        assert settled[-1][0] - settled[1][0] < 32 * MIB, settled
        assert settled[-1][2] - settled[1][2] < 64, settled
        assert settled[-1][3] - settled[1][3] < 16, settled
        print(f"OK {count} files, {total/MIB:.2f} MiB, SHA-256 verified; "
              f"sampled peaks private={peak[0]/MIB:.2f}MiB rss={peak[1]/MIB:.2f}MiB "
              f"handles={peak[2]} threads={peak[3]}; HTTP requests={server.requests}, "
              f"TCP connections={server.connections}, peak open={server.peak}, final={server.live}")
        check_cleanup(root, env)
    finally:
        if worker.poll() is None:
            worker.kill()
            worker.wait(timeout=5)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="dldm-resources-", dir=EXE.parent) as root:
        with Server(("127.0.0.1", 0), Endpoint) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            try:
                measure(root, server)
            finally:
                server.shutdown()
