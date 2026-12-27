"""Queue identity and progress checks with disposable Windows profiles."""
import ctypes
from contextlib import closing, contextmanager
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import uuid

import history
import rate_cost

K = ctypes.WinDLL("kernel32", use_last_error=True)
K.CreateEventW.restype = ctypes.c_void_p


@contextmanager
def event(root, role):
    tag = 14695981039346656037
    encoded = str(root.resolve()).encode("utf-16-le")
    for i in range(0, len(encoded), 2):
        tag = (tag ^ int.from_bytes(encoded[i:i+2], "little")) * 1099511628211 & ((1 << 64) - 1)
    h = ctypes.c_void_p(K.CreateEventW(None, False, False, f"Local\\DLDM.{role}.{tag}"))
    assert h.value
    try:
        yield lambda: K.WaitForSingleObject(h, 0) == 0
    finally:
        K.CloseHandle(h)


def until(test, seconds=10):
    deadline = time.monotonic() + seconds
    while not test():
        assert time.monotonic() < deadline, "timed out waiting for queue"
        time.sleep(.02)


def separate_queues(port):
    with tempfile.TemporaryDirectory(prefix="queue-events-", dir=history.EXE.parent) as tmp:
        relative = "q-" + uuid.uuid4().hex
        a, b = [Path(tmp) / folder / relative for folder in ("a", "b")]
        for base in (a, b):
            base.mkdir(parents=True)

        def options(base, override=None):
            env = dict(os.environ, DLDM_HOME=override or base.name, DLDM_DOWNLOADS=str(base), LOCALAPPDATA=str(base))
            return dict(env=env, cwd=base.parent, creationflags=subprocess.CREATE_NO_WINDOW)

        def cli(base, *args, override=None):
            proc = subprocess.run([history.EXE, *args], capture_output=True, timeout=10, **options(base, override))
            assert proc.returncode == 0, (args, proc.returncode, proc.stdout, proc.stderr)
            return history.decode(proc.stdout)[0]

        for base in (a, b):
            assert not cli(base, "list")["tasks"]
        url = f"http://127.0.0.1:{port}/4096/file.bin"
        with subprocess.Popen([history.EXE, "worker"], **options(a)) as left:
            until(lambda: (a / "DLDM/worker.lock").exists())
            time.sleep(.10)
            cli(b, "add", url, "--name", "one.bin")
            assert left.poll() is None
            assert left.wait(timeout=6) == 0
        until(lambda: (b / "one.bin").exists() and not (b / "DLDM/worker.lock").exists())
        assert (b / "one.bin").read_bytes() == rate_cost.BLOCK[:4096]
        assert not cli(a, "list")["tasks"]
        print("OK same relative override in two working directories launches distinct workers")
        with event(b, "rescan"):
            cli(b, "add", url, "--name", "two.bin")
            until(lambda: (b / "two.bin").exists() and not (b / "DLDM/worker.lock").exists())
            assert (b / "two.bin").read_bytes() == rate_cost.BLOCK[:4096]
        print("OK stale rescan event cannot replace the queue owner")
        with closing(sqlite3.connect(b / "DLDM/queue.db")) as db:
            db.execute(history.INSERT, history.task(42, state="paused"))
            db.commit()
        with event(a, "view") as other, event(b, "view") as target:
            for idx, alias in enumerate((b.name, str(b), str(b) + "\\.", str(b) + "\\", b.name.upper()), 1):
                cli(b, "limit", history.task_id(42), str(idx), override=alias)
                assert target() and not other(), alias
        print("OK relative, absolute, dot, trailing slash and case variants notify one queue")


def progress():
    with history.queue() as (env, db), history.view(env) as child:
        key = history.task_id(7)
        db.execute(history.INSERT, history.task(7, state="probing"))
        db.commit()
        def read():
            return history.request(child, focus=key)[0]
        initial = read()["tasks"][0]
        assert "checkTotal" not in initial
        for n in (0, 65536, 524288):
            db.execute("INSERT OR REPLACE INTO verification VALUES(?,0,?,1048576)", (key, n))
            db.commit()
            result = read()
            task = result["updates"][0]
            assert task["checked"] == result["focus"]["checked"] == n
            assert task["checkTotal"] == task["done"] == initial["done"]
            assert result["speed"] == task["speed"] == 0
            assert read().get("same")
        db.execute("UPDATE verification SET attempt=1")
        db.commit()
        assert "checkTotal" not in read()["updates"][0]
        db.execute("UPDATE jobs SET state='paused'")
        db.commit()
        assert not db.execute("SELECT * FROM verification").fetchall()
        assert "checked" not in history.cli(env, "list")["tasks"][0]
        print("OK verification snapshot, incremental rows, focus, attempt boundary and retirement")


def run():
    progress()
    with rate_cost.ThreadingHTTPServer(("127.0.0.1", 0), rate_cost.LocalSource) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            separate_queues(server.server_port)
        finally:
            server.shutdown()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    # Use a private copy like the packaged CLI. Both producers and event
    # listeners must be able to access the same temporary Windows profile.
    with tempfile.TemporaryDirectory(prefix="events-") as path:
        exe = Path(path) / "dldm.exe"
        shutil.copyfile(history.EXE, exe)
        assert history.EXE.read_bytes() == exe.read_bytes()
        history.EXE = exe
        run()
