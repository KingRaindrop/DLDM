"""Real-engine, local-only verification and cooldown regressions.

With --legacy pass a pre-migration V2 build to include real SOCKS5 upgrade tests.
All scenarios use private queues, temporary files and loopback endpoints.
"""
import argparse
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
import threading
import time

from transfer_fourth import BODY, TARGET, fixture, until

KIB = 1024


def erase_hashes(db):
    with closing(sqlite3.connect(db)) as c:
        assert c.execute("DELETE FROM checkpoint_hashes").rowcount
        c.commit()


def assert_retired(db):
    with closing(sqlite3.connect(db)) as c:
        assert c.execute("SELECT count(*) FROM verification").fetchone() == (0,)
        assert c.execute("PRAGMA quick_check").fetchone() == ("ok",)


def final_cooldown(engine, code):
    with fixture(engine) as (root, db, cli, saved, base, hits, response, switch, _):
        response.update(data=BODY[:16384], throttle={n: (code, 3 if n == 5 else 0) for n in range(2, 6)})
        key = cli("add", base + "/first", "--name", "first.bin", "--segments", "1")["id"]
        until(lambda: saved(key)[0] == "failed")
        assert len(hits) == 5 and str(code) in saved(key)[3], (hits, saved(key))
        failed = hits[-1][0]
        with closing(sqlite3.connect(db)) as c:
            deadline = c.execute("SELECT max(until_ms) FROM host_cooldowns").fetchone()[0]
            assert deadline and deadline > time.time() * 1000, deadline
        if code == 503:
            switch(engine)  # The last Retry-After must survive an idle worker restart.
        response["throttle"].clear()  # switch() clears the request ordinal too.
        n = len(hits)
        peer = cli("add", base + "/peer", "--name", "peer.bin", "--segments", "1")["id"]
        until(lambda: saved(peer)[0] == "completed")
        delay = hits[n][0] - failed
        assert delay >= 2.95 and (root / "peer.bin").read_bytes() == response["data"], hits
        print(f"OK final {code} cooldown {delay:.3f}s", flush=True)


def charged_once(engine, legacy):
    with fixture(legacy or engine, bool(legacy)) as ctx:
        root, db, cli, saved, base, hits, response, switch, pause = ctx
        response.update(prefix=128 * KIB, data=BODY[:192 * KIB])
        key, regions = pause(TARGET if legacy else "/plain")
        assert len(regions) == 1 and regions[0][0] == 0
        prefix = regions[0][1]
        switch(engine)
        if not legacy:
            erase_hashes(db)
        cli("limit", key, "32")
        cli("resume", key)
        until(lambda: saved(key)[0] in ("completed", "failed"), 16)
        duration = time.monotonic() - hits[0][0]
        assert saved(key)[0] == "completed" and (root / "result.bin").read_bytes() == response["data"]
        assert sum(b - a + 1 for t, _, a, b in hits if b) == len(response["data"]), hits
        assert any(a == prefix for t, _, a, b in hits if b), hits
        assert duration >= 5.85, (duration, hits)
        assert_retired(db)
        print(f"OK charged {prefix} verified + {192*KIB-prefix} fresh at 32 KiB/s in {duration:.3f}s",
              flush=True)


def verification_progress(engine, legacy):
    with fixture(legacy or engine, bool(legacy)) as ctx:
        root, db, cli, saved, base, hits, response, switch, pause = ctx
        if legacy:
            response.update(prefix=6 * 1024 * KIB)
        key, regions = pause(TARGET if legacy else "/verify")
        total = sum(b-a for a, b in regions)
        assert total > (4096 if legacy else 128) * KIB
        switch(engine)
        if not legacy:
            erase_hashes(db)
        cli("limit", key, "64")
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
        with subprocess.Popen([root / "dldm.exe", "view"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, env=env, cwd=root,
                              creationflags=subprocess.CREATE_NO_WINDOW) as view:
            def request():
                view.stdin.write(b'{"group":"all"}\n')
                view.stdin.flush()
                row = json.loads(view.stdout.readline())
                assert row["ok"], row
                return row.get("tasks", row.get("updates", []))

            try:
                cli("resume", key)
                until(lambda: len(hits) >= 2)
                first = request()[0]
                assert first["checkTotal"] == total and first["state"] == "probing", first
                until(lambda: len(hits) >= 3)
                if first["checked"]:
                    until(lambda: len(hits) >= 4)
                update = request()[0]
                assert first["checked"] < update["checked"] <= total and update["checkTotal"] == total
                assert update["done"] == total and update["speed"] == 0, update
                task = cli("list")["tasks"][0]
                assert task["checkTotal"] == total and task["checked"] >= update["checked"], task
                cli("pause", key)
                paused = request()[0]
                assert paused["done"] == total and paused["state"] == "paused" and "checked" not in paused
                assert_retired(db)
            finally:
                view.stdin.close()
                view.wait(timeout=6)
        switch(engine)
        cli("limit", key, "0")
        cli("resume", key)
        until(lambda: saved(key)[0] == "completed")
        assert hits[1][2] == 0 and (root / "result.bin").read_bytes() == BODY
        assert_retired(db)
        print("OK verification updates", first["checked"], update["checked"], "of", total,
              "paused, retired and restarted", flush=True)


def bad_digest(engine, legacy):
    with fixture(legacy, True) as (root, db, cli, saved, base, hits, response, switch, pause):
        response.update(prefix=6 * 1024 * KIB)
        key, regions = pause(TARGET)
        assert regions[0][1] > 4 * 1024 * KIB
        before = saved(key)[1:3]
        with closing(sqlite3.connect(db)) as c:
            assert c.execute("UPDATE checkpoint_hashes SET sha=? WHERE id=? AND first=0",
                             ("0" * 64, key)).rowcount == 1
            c.commit()
        switch(engine)
        cli("resume", key)
        until(lambda: saved(key)[0] in ("failed", "completed"))
        row = saved(key)
        assert row[0] == "failed" and row[1:3] == before and "Saved data changed" in row[3], row
        assert len(hits) == 1 and hits[0][2:] == (0, 0) and not (root / "result.bin").exists(), hits
        assert_retired(db)
        print("OK rejected local digest before migration payload,", before[0], "saved bytes", flush=True)


def canceled_relink(engine):
    class SlowBody:
        def __init__(self, data):
            self.data = data
            self.entered, self.release = threading.Event(), threading.Event()

        def __len__(self):
            return len(self.data)

        def __getitem__(self, span):
            if span.stop > 1:
                self.entered.set()
                assert self.release.wait(10)
            return self.data[span]

    with fixture(engine) as (root, db, cli, saved, base, hits, response, switch, pause):
        response.update(prefix=128 * KIB, data=BODY[:384 * KIB])
        key, _ = pause("/plain")
        switch(engine)
        slow = SlowBody(response["data"])
        response["data"] = slow
        part = root / f".dldm-{key}.part"
        lock = db.with_name("worker.lock")
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(cli, "relink", key, "--url-stdin", url=base + "/plain?refresh", ok=False)
            try:
                assert slow.entered.wait(4)
                cli("cancel", key)
                until(lock.exists, 3)
                until(lambda: not lock.exists(), 5)
                assert part.exists()
            finally:
                slow.release.set()
            future.result(timeout=6)
        until(lambda: not part.exists())
        until(lambda: cli("list")["tasks"][0]["canClear"])
        assert saved(key)[0] == "canceled" and not (root / "result.bin").exists()
        print("OK canceled relink collected after exclusive handle release and worker exit", flush=True)


class Healthy(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        a, b = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
        self.server.requests.append((self.path, time.monotonic(), b))
        self.send_response(206)
        self.send_header("Content-Range", f"bytes {a}-{b}/4096")
        self.send_header("ETag", '"good"')
        self.send_header("Content-Length", str(b-a+1))
        self.end_headers()
        if b:
            self.server.release.wait(10)
        self.wfile.write(BODY[a:b+1])


def cooldown_jobs(engine, legacy):
    with fixture(legacy or engine, True) as ctx, ThreadingHTTPServer(("127.0.0.1", 0), Healthy) as srv:
        root, db, cli, saved, base, hits, response, switch, _ = ctx
        response.update(prefix=len(BODY), data=BODY[:1024 * KIB])
        keys = [cli("add", base + TARGET + str(i), "--name", f"test{i}.bin",
                    "--segments", "1", "--limit", "256")["id"] for i in range(3)]
        until(lambda: all(saved(k)[1] > 32768 for k in keys))
        cli("pause-all")
        switch(engine)
        checkpoints = [saved(k)[1] for k in keys]
        assert all(32768 < n < len(response["data"]) for n in checkpoints), checkpoints
        for k in keys:
            cli("limit", k, "32")
        if not legacy:
            erase_hashes(db)
        response["throttle"] = {7: (429, 4)}
        srv.requests, srv.release = [], threading.Event()
        threading.Thread(target=srv.serve_forever, args=(.02,), daemon=True).start()
        try:
            cli("resume-all")
            until(lambda: len(hits) >= 7)
            origin = hits[6][0]
            assert hits[6][2:] == (32768, 65535), hits
            env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
            peers = []
            for i in range(3):
                p = subprocess.run([root / "dldm.exe", "add", f"http://127.0.0.1:{srv.server_port}/ok{i}",
                                    "--name", f"ok{i}.bin"], env=env, cwd=root,
                                   creationflags=subprocess.CREATE_NO_WINDOW, capture_output=True,
                                   check=True, timeout=7)
                peers.append(json.loads(p.stdout)["id"])
            for k in keys:
                cli("limit", k, "0")
            until(lambda: sum(b > 0 for _, t, b in srv.requests) == 3, 6)
            first_peer = srv.requests[0][1] - origin
            assert first_peer < 3 and time.monotonic()-origin < 3.9, (first_peer, hits)
            # All three permits now belong to the healthy site. Passing the
            # deadline must *not* start a fourth active transfer.
            before = len(hits)
            time.sleep(max(0, origin + 4.3 - time.monotonic()))
            assert len(hits) == before and all(saved(k)[0] == "probing" for k in keys), hits
            srv.release.set()
            until(lambda: all(saved(k)[0] == "completed" for k in peers+keys))
            assert hits[before][0] - origin >= 4.25, hits
            for i in range(3):
                assert (root / f"ok{i}.bin").read_bytes() == BODY[:4096]
                assert (root / f"test{i}.bin").read_bytes() == response["data"]
                # Never reissue the successful first verification window.
                assert sum(a == 0 and b > 0 and path.endswith(str(i)) for _, path, a, b in hits) == 1
            assert_retired(db)
            print(f"OK three cooling verifications, peer after {first_peer:.3f}s,"
                  " maximum three active, preserved verified offsets", flush=True)
        finally:
            srv.release.set()
            srv.shutdown()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1] / "build/dldm.exe")
    parser.add_argument("--legacy", type=Path, help="Original pre-migration V2 worker")
    args = parser.parse_args()
    print("Engine", args.engine, sha256(args.engine.read_bytes()).hexdigest(), flush=True)
    if args.legacy:
        print("Legacy", args.legacy, sha256(args.legacy.read_bytes()).hexdigest(), flush=True)
    for name in [None] + ([args.legacy] if args.legacy else []):
        cooldown_jobs(args.engine, name)
        charged_once(args.engine, name)
        verification_progress(args.engine, name)
    if args.legacy:
        bad_digest(args.engine, args.legacy)
    canceled_relink(args.engine)
    for code in (429, 503):
        final_cooldown(args.engine, code)
