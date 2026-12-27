"""Loopback-only checkpoint identity, downgrade, migration and cooldown regressions.

Pass --older build/.../dldm.exe repeatedly for real upgrade and downgrade pairs.
Pass --prehash build/.../dldm.exe for a real 0.5.1 checkpoint. Without it the
fixture removes only the digest rows of a real paused test job.
"""
import argparse
from contextlib import contextmanager, ExitStack, closing
from hashlib import sha256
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

import proxy
from transfer_recovery import until

BODY = proxy.DATA
TARGET = "/test%2fname"
SIGNED = "/signed%2fname?sig=A%2fb%2b9"
PREFIX = 512 * 1024


@contextmanager
def fixture(engine, socks=False):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dldm-wire-")))
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
        exe = root / "dldm.exe"
        db = root / "DLDM" / "queue.db"
        lock = db.with_name("worker.lock")
        shutil.copyfile(engine, exe)
        hits = []
        gate = threading.Event()
        response = dict(tag='"stable"', data=BODY, prefix=PREFIX, throttle={})

        class Origin(proxy.Endpoint):
            def handle(self):
                if socks:
                    return super().handle()
                try:
                    BaseHTTPRequestHandler.handle(self)
                except ConnectionError:
                    pass

            def do_GET(self):
                a, b = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
                path = self.raw_requestline.split()[1].decode("ascii")
                hits.append((time.monotonic(), path, a, b))
                if path == "/folder/start" or len(hits) in response["throttle"]:
                    if path == "/folder/start":
                        self.send_response(302)
                        self.send_header("Location", ".." + SIGNED)
                    else:
                        code, seconds = response["throttle"][len(hits)]
                        self.send_response(code)
                        self.send_header("Retry-After", str(seconds))
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                data = response["data"]
                if "validators" in response:
                    response["validators"].append(self.headers.get("If-Range"))
                self.send_response(206)
                self.send_header("ETag", response["tag"])
                if response.get("duplicate"):
                    self.send_header("ETag", '"other"')
                self.send_header("Content-Range", f"bytes {a}-{b}/{len(data)}")
                self.send_header("Content-Length", str(b-a+1))
                self.end_headers()
                if not gate.is_set() and b-a >= response["prefix"]:
                    stop = a + response["prefix"]
                    self.wfile.write(data[a:stop])
                    gate.wait(12)
                    a = stop
                self.wfile.write(data[a:b+1])

        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Origin))
        server.mode = "anon"
        server.contacted = threading.Event()
        threading.Thread(target=server.serve_forever, args=(.04,), daemon=True).start()
        stack.callback(server.shutdown)
        base = f"http://{proxy.HOST}:8080" if socks else f"http://127.0.0.1:{server.server_port}"

        def cli(*args, url=None, ok=True):
            body = ""
            if url:
                body = url + "\n"
            if args[0] == "add" and socks:
                args += ("--socks5-stdin",)
                body += json.dumps(dict(host="127.0.0.1", port=server.server_port)) + "\n"
            p = subprocess.run([exe, *args], input=body.encode(), capture_output=True, timeout=18,
                               creationflags=subprocess.CREATE_NO_WINDOW, env=env, cwd=root)
            result = json.loads(p.stdout)
            assert (p.returncode == 0) == result["ok"] == ok, (args, result)
            return result

        def saved(key):
            with closing(sqlite3.connect(db.as_uri() + "?mode=ro", uri=True)) as conn:
                return conn.execute("SELECT state,done,positions,error FROM jobs WHERE id=?", (key,)).fetchone()

        def idle():
            # The delete-on-close lock can disappear before the detached
            # worker releases its executable, DB and current directory.
            if lock.exists():
                return False
            try:
                with exe.open("r+b"):
                    return True
            except PermissionError:
                return False

        def cleanup():
            gate.set()
            for row in cli("list")["tasks"]:
                if row["state"] in ("queued", "probing", "running"):
                    cli("cancel", row["id"])
                    time.sleep(1.1)
            until(idle, 15)
            time.sleep(.15)

        def switch(target):
            until(idle)
            time.sleep(.25)
            shutil.copyfile(target, exe)
            hits.clear()

        def pause(path, lanes=1, pin=False):
            args = ["--name", "result.bin", "--segments", str(lanes)]
            if pin:
                args += ["--sha256", sha256(BODY).hexdigest()]
            key = cli("add", base + path, *args)["id"]
            until(lambda: saved(key)[1] > 0 and (lanes == 1 or len(hits) >= 3))
            cli("pause", key)
            time.sleep(.1)
            gate.set()
            until(idle)
            state, done, positions, error = saved(key)
            assert state == "paused" and 0 < done < len(BODY), (state, done, error, hits)
            ranges = [tuple(map(int, r.split("-"))) for r in positions[3:].split(",")]
            assert len(ranges) >= (1 if lanes == 1 else 2), (ranges, hits)
            return key, ranges

        assert cli("list")["tasks"] == [] and db.exists()
        stack.callback(cleanup)
        yield root, db, cli, saved, base, hits, response, switch, pause


def target(first, second, path=TARGET, lanes=1, case="same"):
    socks = path != "/folder/start"
    with fixture(first, socks) as (root, _, cli, saved, base, hits, response, switch, pause):
        if case in ("migrate-large", "long"):
            response["prefix"] = 5 * 1024 * 1024
        elif lanes > 1:
            response["prefix"] = 640 * 1024  # Enough to grow a second disjoint lane.
        key, regions = pause(path, lanes, case == "pinned")
        old = hits[-1][1]
        before = saved(key)
        part = root / f".dldm-{key}.part"
        previous = part.read_bytes()
        switch(second)
        # Distinguish objects by the actual wire route. Use a single changed
        # byte well inside the final extent so sampling the ends cannot pass.
        expected = path if socks else SIGNED
        if case in ("long", "migrate-large"):
            assert before[1] > 4 * 1024 * 1024, (old, expected, before)
            if case == "long":
                assert old == expected, (old, expected)
        changed = case in ("different", "pinned", "relink") and old != expected
        if changed:
            a, b = regions[-1]
            copy = bytearray(BODY)
            copy[(a+b)//2] ^= 1
            response["data"] = bytes(copy)
        if case == "new-tag":
            response["tag"] = '"changed"'
        if case == "relink":
            cli("relink", key, "--url-stdin", url=base+path, ok=not changed)
        else:
            cli("resume", key)
        dest = root / "result.bin"
        until(lambda: saved(key)[0] in ("completed", "failed", "paused"))
        state, done, positions, error = saved(key)
        wire = hits[0 if socks else 1][1]
        if case != "rollback":
            assert wire == expected, (wire, expected)
        if changed or case in ("rollback", "new-tag"):
            assert state in ("failed", "paused") and not dest.exists(), (state, hits)
            assert (done, positions) == before[1:3] and part.read_bytes() == previous
            if case in ("rollback", "new-tag"):
                assert "Source changed" in error and len(hits) == 1, (error, hits)
            else:
                assert len(hits) >= len(regions)+1 and hits[-1][2:] == (regions[-1][0], regions[-1][1]-1)
            if case == "rollback":
                switch(first)
                cli("resume", key)
                until(lambda: saved(key)[0] in ("completed", "failed"))
                assert saved(key)[0] == "completed" and dest.read_bytes() == BODY
        else:
            assert state == "completed" and dest.read_bytes() == BODY, (state, error, hits)
            actual = [(a, b+1) for _, _, a, b in hits if b > 0]
            if case in ("current", "long") or path == "/ordinary.bin":
                assert min(a for a, _ in actual) >= regions[0][1], (actual, regions)
            elif case == "migrate-large":
                window = 4 * 1024 * 1024
                checks = [(x, min(x + window, b)) for a, b in regions for x in range(a, b, window)]
                assert actual[:len(checks)] == checks, (actual, checks)
            elif socks or old != expected:
                assert actual[:len(regions)] == regions, (actual, regions)
        label = "same-target" if case == "different" and not changed else case
        print(f"OK {label} {old} -> {wire}, {len(regions)} extents, {before[1]} bytes, {state}", flush=True)


def cooldown(engine, prehash, scenario):
    with fixture(prehash or engine) as (root, db, cli, saved, base, hits, response, switch, pause):
        key, regions = pause("/verify")
        switch(engine)
        if not prehash:
            with closing(sqlite3.connect(db)) as conn:
                assert conn.execute("DELETE FROM checkpoint_hashes WHERE id=?", (key,)).rowcount
                conn.commit()
        cli("limit", key, "64")
        index = 2 if scenario == "first" else 3
        response["throttle"] = {index: (503 if scenario == "second" else 429, 2)}
        cli("resume", key)
        until(lambda: len(hits) >= (2 if scenario == "external" else index))
        peer = cli("add", base + "/peer", "--segments", "1")["id"]
        until(lambda: len(hits) >= index)
        start = hits[index-1]
        assert start[1] == ("/peer" if scenario == "external" else "/verify"), hits
        if scenario == "cancel":
            cli("cancel", key)
            until(lambda: saved(key)[0] == "canceled" and not (root / f".dldm-{key}.part").exists())
        elif scenario == "external":
            # Wait for the first 64 KiB to be paid at 64 KiB/s. A change
            # while still paying for it would correctly carry that debt.
            time.sleep(1.25)
            cli("limit", key, "1")
        until(lambda: any(p == "/verify" for _, p, _, _ in hits[index:]) or scenario == "cancel")
        if scenario != "cancel":
            cli("limit", key, "0")
        until(lambda: saved(peer)[0] == "completed" and saved(key)[0] in ("completed", "canceled"))
        elapsed = hits[index][0]-start[0]
        assert elapsed >= 1.95, (elapsed, hits)
        requests = [(a, b) for _, p, a, b in hits[index:] if p == "/verify"]
        if scenario == "cancel":
            assert not requests and not (root / "result.bin").exists()
        else:
            assert (root / "result.bin").read_bytes() == BODY
            if scenario == "external":
                assert requests[0] == (65536, 66559), requests
            else:
                assert requests[0] == start[2:], requests
        print(f"OK {scenario} cooldown {elapsed:.3f}s, saved {regions}", flush=True)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1] / "build/dldm.exe")
    parser.add_argument("--older", type=Path, action="append", default=[])
    parser.add_argument("--prehash", type=Path)
    args = parser.parse_args()
    current = args.engine
    print("Testing", current, sha256(current.read_bytes()).hexdigest(), flush=True)
    target(current, current, case="current")
    target(current, current, lanes=4, case="current")
    target(current, current, case="new-tag")
    for older in args.older:
        print("Pair", older, sha256(older.read_bytes()).hexdigest(), flush=True)
        target(older, current, case="different")
        target(older, current, lanes=4, case="different")
        target(older, current, path="/dir/%2e%2e/test", case="different")
        target(older, current, path="/signed?sig=a%2fb%2b9", case="long")
        target(older, current, path="/test%2Fname", case="long")
        target(older, current, path="/ordinary.bin")
        target(older, current, path="/folder/start")
        target(older, current, path="/folder/start", case="different")
        target(older, current, case="pinned")
        target(older, current, case="relink")
        target(older, current, case="migrate-large")
        target(current, older, case="rollback")
        target(current, older, lanes=4, case="rollback")
    for scenario in ("external", "first", "second", "cancel"):
        cooldown(current, args.prehash, scenario)
