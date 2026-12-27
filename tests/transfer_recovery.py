"""Real-engine, loopback-only regressions for cooldowns, publication and relink."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time


DATA = bytes(range(256)) * 8192
CONFLICT = b"unrelated destination"


def until(check, timeout=12):
    end = time.monotonic() + timeout
    while not check():
        if time.monotonic() >= end:
            raise AssertionError(f"timeout on line {check.__code__.co_firstlineno}")
        time.sleep(.02)


def run(engine):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dldm-recovery-")))
        exe = root / "dldm.exe"
        shutil.copyfile(engine, exe)
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
        lock = root / "DLDM" / "worker.lock"
        db_path = root / "DLDM" / "queue.db"
        hits = defaultdict(list)
        changed = set()
        forbidden = set()
        deadlines = {}
        hold = {}

        class Source(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                path = self.path
                a, b = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
                hits[path].append((time.monotonic(), a, b))
                if path in hold:
                    hold[path].wait(6)
                if path in forbidden:
                    self.send_error(403)
                    return
                if path.startswith("/hop-"):
                    self.send_response(302)
                    self.send_header("Location", other + "/" + path[5:])
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if (path in ("/429", "/503", "/restart") and len(hits[path]) == 1 or
                        path == "/lane" and len(hits[path]) == 2):
                    self.send_response(503 if path == "/503" else 429)
                    now = time.time()
                    duration = 4
                    if path == "/503":
                        due = int(now + duration)
                        self.send_header("Retry-After", formatdate(due, usegmt=True))
                        deadlines[path] = due - now
                    else:
                        self.send_header("Retry-After", str(duration))
                        deadlines[path] = duration
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if path.startswith("/publish") and len(hits[path]) == 2 and "?" not in path:
                    # Reserve the path after the worker's preflight, before its rename.
                    (root / path[1:]).write_bytes(CONFLICT)
                self.send_response(206)
                self.send_header("ETag", '"other"' if path in changed else '"same"')
                self.send_header("Content-Range", f"bytes {a}-{b}/{len(DATA)}")
                self.send_header("Content-Length", str(b-a+1))
                self.end_headers()
                try:
                    self.wfile.write(DATA[a:b+1])
                except ConnectionError:
                    pass

        def serve(ip):
            server = stack.enter_context(ThreadingHTTPServer((ip, 0), Source))
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.shutdown)
            return f"http://{ip}:{server.server_port}"

        base = serve("127.0.0.1")
        other = serve("127.0.0.2")

        def cli(*args, body=None, ok=True):
            out = subprocess.run([exe, *args], capture_output=True, input=body, cwd=root,
                                 timeout=18, env=env, creationflags=subprocess.CREATE_NO_WINDOW)
            result = json.loads(out.stdout)
            assert (out.returncode == 0) == result["ok"] == ok, (args, result)
            return result

        def task(key):
            return next(row for row in cli("list")["tasks"] if row["id"] == key)

        def add(url, *args):
            return cli("add", url, "--segments", "1", *args)["id"]

        def sql(query, *args):
            with closing(sqlite3.connect(db_path.as_uri() + "?mode=ro", uri=True)) as db:
                return db.execute(query, args).fetchall()

        def cleanup():
            for row in cli("list")["tasks"]:
                if row["state"] not in ("completed", "failed", "canceled"):
                    cli("cancel", row["id"])
            until(lambda: not lock.exists(), 18)
            time.sleep(.2)

        def finished(key, state="completed"):
            until(lambda: task(key)["state"] in ("completed", "failed"))
            row = task(key)
            assert row["state"] == state, row
            if state == "completed":
                assert Path(row["path"]).read_bytes() == DATA
            return row

        assert not cli("list")["tasks"] and db_path.exists()
        stack.callback(cleanup)

        for code in ("429", "503"):
            path = "/" + code
            redirected = add(base + "/hop-" + code)
            until(lambda: hits[path] and task(redirected)["state"] == "queued")
            start = hits[path][0][0]
            healthy = add(base + "/healthy-" + code)
            direct = add(other + "/direct-" + code)
            indirect = add(base + "/hop-redirect-" + code)
            for key in (healthy, redirected, direct, indirect):
                finished(key)
            free = hits["/healthy-" + code][0][0] - start
            times = [hits[path][1][0], hits["/direct-" + code][0][0], hits["/redirect-" + code][0][0]]
            blocked = min(times) - start
            assert free < 2 and deadlines[path] - .05 <= blocked < 7, (free, blocked)
            print(f"OK {code} source admitted in {free:.3f}s, direct and redirected target waited "
                  f"{blocked:.3f}s (minimum {deadlines[path]:.3f}s)", flush=True)

        for path in ("/restart", "/lane"):
            key = add(base + path)
            until(lambda: sql("SELECT host FROM host_cooldowns WHERE host='127.0.0.1'") and
                  (path == "/lane" or task(key)["state"] == "queued"))
            start = hits[path][-1][0]
            cli("pause", key)
            until(lambda: not lock.exists())
            rows = sql("SELECT host,until_ms FROM host_cooldowns WHERE host='127.0.0.1'")
            assert len(rows) == 1 and 0 < rows[0][1] - time.time()*1000 <= 4001, rows
            cli("resume", key)
            peer = add(base + path + "-peer")
            healthy = add(other + path + "-healthy")
            for job in (healthy, peer, key):
                finished(job)
            free = hits[path + "-healthy"][0][0] - start
            retry = hits[path][2 if path == "/lane" else 1][0]
            blocked = min(retry, hits[path + "-peer"][0][0]) - start
            assert free < 3.5 and 3.95 <= blocked < 7, (free, blocked)
            print(f"OK {path} across worker exit: other host {free:.3f}s, same host {blocked:.3f}s",
                  flush=True)
        until(lambda: not lock.exists())
        finished(add(base + "/expired"))
        assert not sql("SELECT * FROM host_cooldowns")

        def conflict(path):
            key = add(base + path)
            row = finished(key, "failed")
            assert row["canRepublish"] and not row["hasCheckpoint"], row
            dest = Path(row["path"])
            assert dest.read_bytes() == CONFLICT
            return key, dest

        key, dest = conflict("/publish")
        cli("resume", key)
        assert finished(key, "failed")["canRepublish"] and dest.read_bytes() == CONFLICT
        dest.rename(root / "moved")
        before = len(hits["/publish"])
        cli("resume", key)
        assert not finished(key)["canRepublish"]
        assert [(a, b) for _, a, b in hits["/publish"][before:]] == [(0, 0)]
        print("OK repeated conflict did not overwrite, republished 2 MiB with a 1-byte probe", flush=True)

        path = "/publish-lock"
        key, dest = conflict(path)
        part = root / f".dldm-{key}.part"
        with part.open("rb"):
            cli("resume", key)
            row = finished(key, "failed")
            assert "Windows 32" in row["error"] and row["canRepublish"], row
        until(lambda: not lock.exists())
        assert task(key)["canRepublish"] and part.read_bytes() == DATA
        cli("resume", key)
        assert finished(key, "failed")["canRepublish"] and dest.read_bytes() == CONFLICT
        dest.rename(root / "moved-lock")
        cli("resume", key)
        finished(key)
        assert [(a, b) for _, a, b in hits[path][2:]] == [(0, 0)] * 3
        print("OK temporary file lock retained republish across restart without receiving the body again", flush=True)

        path = "/publish-probe"
        key, dest = conflict(path)
        dest.rename(root / "moved-probe")
        forbidden.add(path)
        cli("resume", key)
        row = finished(key, "failed")
        assert "403" in row["error"] and row["canRepublish"] and not row["hasCheckpoint"], row
        assert row["done"] == row["size"] == len(DATA) and not dest.exists()
        until(lambda: not lock.exists())
        assert task(key)["canRepublish"]
        forbidden.remove(path)
        before = len(hits[path])
        cli("resume", key)
        assert not finished(key)["canRepublish"]
        assert [(a, b) for _, a, b in hits[path][before:]] == [(0, 0)]
        print("OK HTTP 403 retained republish across worker exit, restored with 1-byte probe", flush=True)

        for command in ("pause", "cancel"):
            path = "/publish-inflight-" + command
            key, dest = conflict(path)
            part = root / f".dldm-{key}.part"
            before = len(hits[path])
            hold[path] = threading.Event()
            try:
                cli("resume", key)
                until(lambda: len(hits[path]) > before)
                cli(command, key)
            finally:
                hold[path].set()
            until(lambda: not lock.exists())
            assert dest.read_bytes() == CONFLICT
            if command == "pause":
                assert task(key)["state"] == "paused" and part.read_bytes() == DATA
                dest.rename(root / "moved-paused")
                cli("resume", key)
                finished(key)
            else:
                assert task(key)["state"] == "canceled" and not part.exists()
        print("OK pause/cancel during republish preserved the unrelated destination", flush=True)

        # Recreate the durable on-disk state of a crash between the rename
        # and the final SQLite commit. The original file identity must match.
        key, dest = conflict("/publish-crash")
        until(lambda: not lock.exists())
        dest.rename(root / "moved-crashed")
        (root / f".dldm-{key}.part").rename(dest)
        with closing(sqlite3.connect(db_path)) as db:
            db.execute("UPDATE jobs SET state='running',error='' WHERE id=? AND publishing=1", (key,))
            db.commit()
        before = len(hits["/publish-crash"])
        cli("start")
        finished(key)
        assert len(hits["/publish-crash"]) == before
        print("OK recovered post-rename crash state without another HTTP request", flush=True)

        for cause in ("changed", "replaced", "damaged"):
            path = "/publish-" + cause
            key, dest = conflict(path)
            dest.rename(root / ("moved-" + cause))
            part = root / f".dldm-{key}.part"
            if cause == "changed":
                changed.add(path)
            elif cause == "replaced":
                part.rename(root / "original")
                part.write_bytes(DATA)
            else:
                with part.open("r+b") as f:
                    f.write(b"!")
            cli("resume", key)
            assert not finished(key, "failed")["canRepublish"] and not dest.exists()
        key = add(base + "/hash", "--sha256", "0"*64)
        assert not finished(key, "failed")["canRepublish"]
        print("OK source change, file replacement, damaged checkpoint and SHA mismatch rejected", flush=True)

        def prepare_relink(path):
            key, dest = conflict(path)
            dest.rename(root / ("moved-" + path[1:]))
            cli("limit", key, "768")
            cli("retry", key)
            until(lambda: task(key)["done"] > 0)
            cli("pause", key)
            until(lambda: not lock.exists())
            row = task(key)
            assert row["hasCheckpoint"] and not row["canRepublish"], row
            assert sql("SELECT publishing FROM jobs WHERE id=?", key) == [(0,)]
            cli("limit", key, "1")
            return key, row["done"]

        for cancel in (False, True):
            path = "/publish-" + ("cancel" if cancel else "retry")
            key, saved = prepare_relink(path)
            new_path = path + "?new"
            with ThreadPoolExecutor(max_workers=1) as pool:
                future = pool.submit(cli, "relink", key, "--url-stdin",
                                     body=(base + new_path + "\n").encode(), ok=not cancel)
                until(lambda: len(hits[new_path]) >= 3)
                first, second = hits[new_path][1:3]
                delay = second[0] - first[0]
                assert not future.done() and delay >= .95, delay
                assert first[1:] == (0, 1023) and second[1:] == (1024, 2047)
                start = time.monotonic()
                if cancel:
                    cli("cancel", key)
                else:
                    cli("limit", key, "0")
                future.result(timeout=4)
                elapsed = time.monotonic() - start
                if cancel:
                    assert task(key)["state"] == "canceled" and not (root / path[1:]).exists()
                    until(lambda: not (root / f".dldm-{key}.part").exists())
                else:
                    finished(key)
                    # Byte coverage includes the recheck and the resumed payload.
                    cursor = 0
                    for _, a, b in hits[new_path][1:]:
                        if a == b == 0:
                            assert cursor == saved
                            continue
                        assert a == cursor
                        cursor = b + 1
                    assert cursor == len(DATA)
                print(f"OK retry checkpoint {saved} bytes. 1 KiB windows {delay:.3f}s apart, "
                      f"{'cancel' if cancel else 'unlimit'} in {elapsed:.3f}s", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1] / "build/dldm.exe")
    if not __debug__:
        raise RuntimeError("Enable assertions")
    run(parser.parse_args().engine)
