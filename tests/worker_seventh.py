"""Worker startup and directory identity regressions. Disposable local profiles only."""
import _winapi
from contextlib import closing
import json
import os
import re
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import rate_cost
from queue_events import until

ENGINE = Path(os.environ.get("DLDM_TEST_EXE", Path(__file__).resolve().parents[1] / "build/dldm.exe"))


def exercise(port, case):
    with tempfile.TemporaryDirectory(prefix="worker-seventh-") as tmp:
        root = Path(tmp)
        exe = root / "dldm.exe"
        shutil.copyfile(ENGINE, exe)
        a, b, alias = [root / k for k in ("a", "b", "alias")]
        a.mkdir()
        b.mkdir()
        home = a / "DLDM"
        lock = home / "worker.lock"
        note = home / "worker-crash.txt"
        url = f"http://127.0.0.1:{port}/4096/file.bin"

        def options(base=a):
            env = dict(os.environ, DLDM_HOME=str(base), DLDM_DOWNLOADS=str(a), LOCALAPPDATA=tmp)
            return dict(cwd=root, env=env, creationflags=subprocess.CREATE_NO_WINDOW)

        def cli(*args, base=a):
            r = subprocess.run([exe, *args], **options(base), capture_output=True, timeout=12)
            assert r.returncode == 0, (r.returncode, r.stdout, r.stderr)
            return json.loads(r.stdout)

        assert not cli("list")["tasks"]
        if case.startswith("junction"):
            _winapi.CreateJunction(str(a), str(alias))
            if case.endswith("populated"):
                cli("list", base=b)
            before = {p.name: p.read_bytes() for p in (b / "DLDM").glob("*")}
            with subprocess.Popen([exe, "worker"], **options(alias)) as worker:
                until(lock.exists)
                time.sleep(.1)
                old = root / "old-alias"
                assert alias.samefile(a) and alias.resolve().is_relative_to(root.resolve()) and not old.exists()
                alias.rename(old)
                _winapi.CreateJunction(str(b), str(alias))
                assert alias.samefile(b) and worker.poll() is None
                cli("add", url, "--name", "one.bin")
                assert worker.wait(timeout=10) == 0
            assert {p.name: p.read_bytes() for p in (b / "DLDM").glob("*")} == before
            assert (b / "DLDM").exists() == bool(before)
        else:
            # A private delete-on-close lock keeps the automatic child from
            # consuming the job before the writer transaction begins.
            with os.fdopen(os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_TEMPORARY), "wb"):
                cli("add", url, "--name", "one.bin")
                time.sleep(.45)
            assert not lock.exists() and cli("list")["tasks"][0]["state"] == "queued"
            with closing(sqlite3.connect(home / "queue.db")) as db:
                db.execute("BEGIN IMMEDIATE")
                with subprocess.Popen([exe, "worker"], **options(), stdout=subprocess.PIPE) as worker:
                    until(lock.exists)
                    if case == "retry":
                        time.sleep(5.8)
                        assert worker.poll() is None
                        db.rollback()
                    out = worker.communicate(timeout=16)[0]
                    assert not lock.exists() and not note.exists()
                    if case == "blocked":
                        assert worker.returncode == 1 and "busy" in json.loads(out)["error"], out
                        db.rollback()
                        assert cli("list")["tasks"][0]["state"] == "queued"
                        subprocess.run([exe, "worker"], **options(), timeout=10, check=True)
                    else:
                        assert worker.returncode == 0, out
        assert not lock.exists() and not note.exists()
        assert cli("list")["tasks"][0]["state"] == "completed"
        assert (a / "one.bin").read_bytes() == rate_cost.BLOCK[:4096]
        print("OK worker", case, flush=True)


def stalled_tail():
    # Pace a fast single response close to completion, then withhold the last
    # 4 MiB. A coalesced checkpoint must still commit before EOF or pause.
    mib = rate_cost.MIB
    stalled = threading.Event()
    release = threading.Event()
    starts = []

    class Source(rate_cost.LocalSource):
        def do_GET(self):
            start, end = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
            if start or end == 0:
                if end:
                    starts.append(start)
                return super().do_GET()
            self.send_response(206)
            self.send_header("Content-Length", str(end + 1))
            self.send_header("Content-Range", f"bytes 0-{end}/{end+1}")
            self.send_header("ETag", '"cost"')
            self.end_headers()
            began = time.monotonic()
            for i in range(112):
                self.wfile.write(rate_cost.BLOCK)
                time.sleep(max(0, began + (i+1) / 128 - time.monotonic()))
            stalled.set()
            release.wait(8)
            self.close_connection = True

    with rate_cost.ThreadingHTTPServer(("127.0.0.1", 0), Source) as server, \
            tempfile.TemporaryDirectory(prefix="flush-tail-") as tmp:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        root = Path(tmp)
        exe = root / "dldm.exe"
        shutil.copyfile(ENGINE, exe)
        env = dict(os.environ, DLDM_HOME=tmp, DLDM_DOWNLOADS=tmp)
        dbfile = root / "DLDM/queue.db"
        lock = dbfile.with_name("worker.lock")
        kwargs = dict(cwd=tmp, env=env, creationflags=subprocess.CREATE_NO_WINDOW)
        try:
            subprocess.run([exe, "list"], **kwargs, check=True, capture_output=True, timeout=6)
            with subprocess.Popen([exe, "worker"], **kwargs) as worker:
                try:
                    until(lock.exists)
                    url = f"http://127.0.0.1:{server.server_port}/{116*mib}/tail"
                    subprocess.run([exe, "add", url, "--segments", "1", "--name", "tail.bin"],
                                   **kwargs, capture_output=True, check=True, timeout=8)
                    assert stalled.wait(6)
                    start = time.monotonic()
                    with closing(sqlite3.connect(dbfile)) as db:
                        def saved():
                            return db.execute("SELECT max(stop) FROM checkpoint_hashes").fetchone()[0] or 0
                        until(lambda: saved() >= 111*mib, 2.5)
                        durable = saved()
                        delay = time.monotonic() - start
                    assert worker.poll() is None and not (root / "tail.bin").exists()
                finally:
                    if worker.poll() is None:
                        worker.kill()
                    worker.wait(timeout=5)
                    release.set()
            subprocess.run([exe, "worker"], **kwargs, check=True, timeout=15)
            assert starts == [durable], (starts, durable)
            with (root / "tail.bin").open("rb") as f:
                for _ in range(116):
                    assert f.read(mib) == rate_cost.BLOCK
                assert not f.read(1)
            print(f"OK stalled tail checkpoint after {delay:.3f}s, restart from {durable}, bytes verified")
        finally:
            release.set()
            server.shutdown()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    stalled_tail()
    with rate_cost.ThreadingHTTPServer(("127.0.0.1", 0), rate_cost.LocalSource) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for case in ("junction", "junction-populated", "retry", "blocked"):
                exercise(server.server_port, case)
        finally:
            server.shutdown()
