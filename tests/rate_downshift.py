"""Two isolated 32 MiB loopback transfers. Lower a live multi-lane job to
16 KiB/s, then uncap directly or pause and recover its saved byte ranges.
"""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import threading
from time import monotonic, sleep

from adaptive import Server

BUILD = Path(__file__).resolve().parents[1] / 'build'


def until(check, seconds=8):
    deadline = monotonic() + seconds
    while monotonic() < deadline:
        if check():
            return
        sleep(.04)
    raise AssertionError(f'condition timed out at line {check.__code__.co_firstlineno}')


def exercise(exe, pause):
    with tempfile.TemporaryDirectory(prefix='dldm-drop-', dir=BUILD) as tmp, Server(0) as server:
        root = Path(tmp)
        home = root/'DLDM'
        env = dict(os.environ, DLDM_HOME=tmp, DLDM_DOWNLOADS=tmp, TEMP=tmp, TMP=tmp)
        thread = threading.Thread(target=server.serve_forever, args=(.05,), daemon=True)
        thread.start()

        def cli(*args):
            p = subprocess.run([exe, *args], env=env, capture_output=True, timeout=12,
                               creationflags=subprocess.CREATE_NO_WINDOW)
            assert not p.returncode, (p.stdout, p.stderr)
            result = json.loads(p.stdout)
            assert result['ok'], result
            return result

        def concurrent():
            with server.lock:
                return sum(not span.closed for span in server.spans) >= 2

        try:
            assert not cli('list')['tasks'] and (home/'queue.db').is_file()
            url = f'http://127.0.0.1:{server.server_port}/drop.bin'
            key = cli('add', url, '--segments', '8', '--dir', tmp, '--name', 'drop.bin')['id']
            with closing(sqlite3.connect(home/'queue.db', isolation_level=None)) as db:
                db.row_factory = sqlite3.Row

                def job():
                    row = db.execute('SELECT state,error,done,positions,target,active,peak,backoffs '
                                     'FROM jobs LEFT JOIN transfer_stats USING(id) WHERE id=?', (key,)).fetchone()
                    assert row and row['state'] != 'failed', dict(row) if row else key
                    return row

                def reduced():
                    r = job()
                    return (r['state'] == 'running' and r['peak'] >= 2
                            and r['active'] == r['target'] == 1 and not r['backoffs'])

                until(concurrent)
                started = monotonic()
                cli('limit', key, '16')
                until(reduced, 5)
                latency = monotonic() - started
                done = job()['done']
                until(lambda: job()['done'] > done, 5)
                assert reduced()
                if pause:
                    cli('pause', key)
                    until(lambda: not (home/'worker.lock').exists())
                    row = job()
                    assert row['state'] == 'paused' and row['positions'].startswith('v2:')
                    saved = [tuple(map(int, span.split('-'))) for span in row['positions'][3:].split(',')]
                    assert sum(b - a for a, b in saved) == row['done'] > 0
                    with server.lock:
                        prior = len(server.spans)
                cli('limit', key, '0')
                if pause:
                    cli('resume', key)
                until(lambda: job()['state'] == 'completed', 35)
                row = job()
                assert row['done'] == len(server.data) and row['peak'] > 1 and not row['backoffs']
                if pause:
                    with server.lock:
                        fresh = server.spans[prior:]
                    assert fresh and all(s.stop <= a or s.start >= b for s in fresh for a, b in saved)
                with (root/'drop.bin').open('rb') as f:
                    assert hashlib.file_digest(f, 'sha256').hexdigest() == server.digest
                print(f'OK  live limit drop to one lane in {latency:.3f}s, pause={pause}, '
                      'parallel recovery and SHA-256 passed', flush=True)
        finally:
            try:
                if (home/'queue.db').is_file():
                    for item in cli('list')['tasks']:
                        if item['state'] in ('running', 'paused', 'queued', 'probing'):
                            cli('cancel', item['id'])
                    until(lambda: not (home/'worker.lock').exists(), 15)
            finally:
                server.shutdown()
                thread.join()


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Assertions required')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--exe', type=Path, default=BUILD/'dldm.exe')
    cfg = parser.parse_args()
    for pause in (False, True):
        exercise(cfg.exe.resolve(), pause)
