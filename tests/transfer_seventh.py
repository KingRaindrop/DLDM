"""Real WinHTTP/SOCKS5 jobs on loopback and disposable queues only."""
import argparse
from contextlib import ExitStack, closing
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import socketserver
import sqlite3
import subprocess
import threading
import time

from transfer_fourth import BODY, TARGET, fixture, until
from transfer_sixth import Healthy, assert_retired, erase_hashes

KIB = 1024
WAITING = "Waiting for a download slot"


def progress_busy(engine, seconds):
    class Gate:
        def __init__(self, data):
            self.data = data
            self.entered, self.release = threading.Event(), threading.Event()

        def __len__(self):
            self.entered.set()
            assert self.release.wait(8)
            return len(self.data)

        def __getitem__(self, item):
            return self.data[item]

    with fixture(engine) as (root, db, cli, saved, base, hits, response, switch, pause):
        response.update(prefix=128*KIB, data=BODY[:192*KIB])
        key, _ = pause("/verify")
        switch(engine)
        erase_hashes(db)
        before = saved(key)[1:3]
        assert before[0] >= 64*KIB
        # Short case reaches the mandatory transaction while the writer
        # still owns its lock. Long case outlives the normal busy timeout.
        cli("limit", key, "8" if seconds > 5 else "0")
        gate = Gate(response["data"])
        response["data"] = gate
        cli("resume", key)
        assert gate.entered.wait(6)
        with closing(sqlite3.connect(db)) as c:
            c.execute("BEGIN IMMEDIATE")
            start = time.monotonic()
            gate.release.set()
            time.sleep(seconds)
            assert saved(key)[:3] == ("probing", *before)
            c.execute("UPDATE jobs SET rate=0 WHERE id=?", (key,))
            c.commit()
        until(lambda: saved(key)[0] in ("completed", "failed"))
        assert saved(key)[0] == "completed", (hits, saved(key))
        delay = hits[1][0] - start
        assert hits[1][2] == 0 and delay < .7, hits
        assert (root / "result.bin").read_bytes() == gate.data
        assert_retired(db)
        print(f"OK {seconds}s writer, first verification GET in {delay:.3f}s, durable resume", flush=True)


def bad_relink(engine):
    with fixture(engine) as (root, db, cli, saved, base, hits, response, switch, pause):
        response.update(prefix=256*KIB, data=BODY[:512*KIB])
        key, regions = pause("/fixed")
        switch(engine)
        part = root / f".dldm-{key}.part"
        before = saved(key)
        assert regions[0][1] > 32768
        with closing(sqlite3.connect(db)) as c:
            def identity():
                return c.execute("SELECT secret,effective,filekey,attempt FROM jobs WHERE id=?", (key,)).fetchone()

            original = identity()

            def reject(suffix, expected="Saved data changed"):
                snapshot = saved(key)
                hits.clear()
                reply = cli("relink", key, "--url-stdin", url=base + "/fixed" + suffix, ok=False)
                assert expected in reply["error"], reply
                assert len(hits) == 1 and hits[0][2:] == (0, 0), hits
                assert saved(key) == snapshot and identity() == original and not (root / "result.bin").exists()

            sha = c.execute("SELECT sha FROM checkpoint_hashes WHERE id=? AND first=0", (key,)).fetchone()[0]
            c.execute("UPDATE checkpoint_hashes SET sha=? WHERE id=? AND first=0", ("0"*64, key))
            c.commit()
            reject("?new")
            # Sixty-five extents fail before the digest pass. Sixty-four
            # must still reach the invalid local checkpoint, never a body GET.
            for n in (65, 64):
                parts = "v2:" + ",".join(f"{i*256}-{i*256+128}" for i in range(n))
                c.execute("UPDATE jobs SET positions=?,done=? WHERE id=?", (parts, 128*n, key))
                c.commit()
                reject("?new", "4 MiB" if n == 65 else "Saved data changed")
            c.execute("UPDATE jobs SET positions=?,done=? WHERE id=?", (before[2], before[1], key))
            c.execute("UPDATE checkpoint_hashes SET sha=? WHERE id=? AND first=0", (sha, key))
            c.commit()
            offset = regions[0][1] // 2

            def flip():
                with part.open("r+b") as f:
                    f.seek(offset)
                    b = f.read(1)[0]
                    f.seek(offset)
                    f.write(bytes([b ^ 1]))

            flip()
            reject("")
            flip()
        hits.clear()
        cli("relink", key, "--url-stdin", url=base + "/fixed?new")
        until(lambda: saved(key)[0] == "completed")
        assert hits[1][2:] == (0, regions[0][1]-1), hits
        assert (root / "result.bin").read_bytes() == response["data"]
        print("OK relink budget 64/65, invalid digest and middle byte refused, valid replacement checked", flush=True)


def long_cooldown(engine, phase, status, seconds):
    with fixture(engine) as (root, db, cli, saved, base, hits, response, switch, pause):
        response.update(prefix=128*KIB, data=BODY[:192*KIB])
        if phase in ("verify", "relink"):
            key, _ = pause("/cold")
            switch(engine)
        response["throttle"] = {1 if phase == "probe" else 2: (status, seconds)}
        start = time.time()
        if phase == "verify":
            erase_hashes(db)
            cli("resume", key)
        elif phase == "relink":
            cli("relink", key, "--url-stdin", url=base+"/cold?new", ok=False)
        else:
            key = cli("add", base+"/cold", "--name", "cold.bin")["id"]
        until(lambda: saved(key)[0] == ("paused" if phase == "relink" else "failed"), 5)
        assert len(hits) == (1 if phase == "probe" else 2), hits
        if phase != "relink":
            assert str(status) in saved(key)[3], saved(key)
        # A fresh worker must respect this site's deadline. Check it with a
        # real request instead of waiting for an hour on an overflow value.
        switch(engine)
        peer = cli("add", base+"/peer", "--name", "peer.bin")["id"]
        until(lambda: db.with_name("worker.lock").exists())
        time.sleep(.4)
        assert not hits and saved(peer)[0] == "queued", (hits, saved(peer))
        with closing(sqlite3.connect(db)) as c:
            deadline = c.execute("SELECT until_ms FROM host_cooldowns WHERE host='127.0.0.1'").fetchone()[0] / 1000
        bound = min(3600, seconds)
        assert start+bound-.02 <= deadline <= time.time()+bound+.02, (deadline, start, bound)
        cli("cancel", peer)
        print(f"OK {phase} {status} failed once, same host protected {bound}s across restart", flush=True)


def body_loans(engine):
    # All three tasks cool down after an ordinary payload GET. Three later
    # tasks borrow their permits. Hold the newer responses past expiry and
    # return one full interval; the older retry must precede the next lease.
    with fixture(engine) as ctx, ExitStack() as stack:
        root, db, cli, saved, *_ = ctx
        cold, loans = [], []
        barrier = threading.Barrier(3, timeout=6)
        releases = [threading.Event() for _ in range(3)]
        recovered = threading.Event()
        small, large = BODY[:16384], BODY[:6*1024*KIB]
        assert len(large) > 4*1024*KIB

        class Origin(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                a, b = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
                if b and self.path.startswith("/cold"):
                    first = not any(path == self.path for path, _ in cold)
                    if first:
                        barrier.wait()
                    cold.append((self.path, time.monotonic()))
                    if first:
                        self.send_response(429)
                        self.send_header("Retry-After", "3")
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                        return
                    assert recovered.wait(10)
                if b and self.path.startswith("/ok"):
                    loans.append((self.path, time.monotonic(), a, b))
                    assert releases[int(self.path[-1])].wait(10)
                data = large if self.path == "/ok0" else small
                self.send_response(206)
                self.send_header("ETag", '"loan"')
                self.send_header("Content-Range", f"bytes {a}-{b}/{len(data)}")
                self.send_header("Content-Length", str(b-a+1))
                self.end_headers()
                self.wfile.write(data[a:b+1])

        class Loopback(ThreadingHTTPServer):
            def server_bind(self):
                socketserver.TCPServer.server_bind(self)
                self.server_name, self.server_port = self.server_address

        def serve(host):
            srv = stack.enter_context(Loopback((host, 0), Origin))
            threading.Thread(target=srv.serve_forever, args=(.02,), daemon=True).start()
            stack.callback(srv.shutdown)
            return f"http://{host}:{srv.server_port}"

        origin, peer = serve("127.0.0.1"), serve("127.0.0.2")
        try:
            keys = [cli("add", f"{origin}/cold{i}", "--name", f"cold{i}.bin")["id"] for i in range(3)]
            until(lambda: len(cold) >= 3)
            start = cold[2][1]
            keys += [cli("add", f"{peer}/ok{i}", "--name", f"ok{i}.bin",
                         "--segments", "2")["id"] for i in range(3)]
            until(lambda: len(loans) >= 3, 2.5)
            delay = max(t-start for _, t, _, _ in loans)
            assert delay < 2.5 and len(cold) == 3, (delay, cold)
            until(lambda: all(saved(k)[3] == WAITING for k in keys[:3]), 5)
            assert len(cold) == 3 and len(loans) == 3, (cold, loans)
            released = time.monotonic()
            releases[0].set()
            until(lambda: len(cold) > 3, 3)
            handoff = cold[3][1] - released
            assert cold[3][1] - start >= 2.95 and len(loans) == 3 and len(cold) == 4, (cold, loans)
        finally:
            recovered.set()
            for event in releases:
                event.set()
        until(lambda: all(saved(k)[0] == "completed" for k in keys))
        assert all(not saved(k)[3] for k in keys) and len(cold) == 6
        for i in range(3):
            assert (root/f"cold{i}.bin").read_bytes() == small
            assert (root/f"ok{i}.bin").read_bytes() == (large if not i else small)
        print(f"OK 3 body loans by {delay:.3f}s, older retry {handoff:.3f}s after first boundary", flush=True)


def prepayment(engine, legacy):
    with fixture(legacy or engine, True) as ctx, ThreadingHTTPServer(("127.0.0.1", 0), Healthy) as peer:
        root, db, cli, saved, base, hits, response, switch, _ = ctx
        response.update(prefix=len(BODY), data=BODY[:256*KIB])
        keys = [cli("add", base+TARGET+str(i), "--name", f"test{i}.bin",
                    "--segments", "1", "--limit", "96")["id"] for i in range(3)]
        until(lambda: all(saved(k)[1] > 40960 for k in keys))
        cli("pause-all")
        switch(engine)
        if not legacy:
            erase_hashes(db)
        for key in keys:
            cli("limit", key, "4")
            assert 40960 < saved(key)[1] < len(response["data"])
        response["throttle"] = {10: (429, 4)}
        peer.requests, peer.release = [], threading.Event()
        threading.Thread(target=peer.serve_forever, args=(.02,), daemon=True).start()
        try:
            cli("resume-all")
            until(lambda: len(hits) >= 9)
            assert sum(b-a+1 == 4096 for t, path, a, b in hits) == 6, hits
            time.sleep(1.45)  # the third windows are waiting for rate credit
            cli("limit", keys[0], "0")
            until(lambda: len(hits) >= 10)
            assert hits[9][2] == 8192, hits
            start = hits[9][0]
            env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
            others = []
            for i in range(3):
                p = subprocess.run([root/"dldm.exe", "add", f"http://127.0.0.1:{peer.server_port}/ok{i}",
                                    "--name", f"ok{i}.bin"], env=env, cwd=root,
                                   creationflags=subprocess.CREATE_NO_WINDOW, timeout=8,
                                   capture_output=True, check=True)
                others.append(json.loads(p.stdout)["id"])
            until(lambda: sum(b > 0 for _, _, b in peer.requests) == 3, 2.5)
            starts = sorted(round(t-start, 3) for _, t, b in peer.requests if b)
            assert starts[-1] < 2.5, starts
            for key in keys[1:]:
                cli("limit", key, "0")
            until(lambda: all(saved(k)[3] == WAITING for k in keys), 6)
            tasks = [r for r in cli("list")["tasks"] if r["id"] in keys]
            assert all(r["state"] == "probing" and r["error"] == WAITING for r in tasks), tasks
            cli("pause", keys[-1])
            assert saved(keys[-1])[3] == "" and len(hits) == 10
            peer.release.set()
            until(lambda: all(saved(k)[0] == "completed" for k in others+keys[:-1]))
            assert hits[10][0]-start >= 3.95, hits
            for i in range(2):
                assert sum(a == 0 and b > 0 and path.endswith(str(i)) for t, path, a, b in hits) == 1, hits
            cli("resume", keys[-1])
            until(lambda: saved(keys[-1])[0] == "completed")
            for i in range(3):
                assert (root/f"ok{i}.bin").read_bytes() == BODY[:4096]
                assert (root/f"test{i}.bin").read_bytes() == response["data"]
            assert_retired(db)
            print(f"OK late 429 in prepayment, peers {starts}s, wait, pause and resume", flush=True)
        finally:
            peer.release.set()
            peer.shutdown()


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1]/"build/dldm.exe")
    parser.add_argument("--legacy", type=Path, help="Original V2 worker for a real SOCKS5 migration")
    args = parser.parse_args()
    print("Engine", args.engine, sha256(args.engine.read_bytes()).hexdigest(), flush=True)
    if args.legacy:
        print("Legacy", args.legacy, sha256(args.legacy.read_bytes()).hexdigest(), flush=True)
    body_loans(args.engine)
    prepayment(args.engine, None)
    if args.legacy:
        prepayment(args.engine, args.legacy)
    for hold in (1.25, 5.75):
        progress_busy(args.engine, hold)
    bad_relink(args.engine)
    long_cooldown(args.engine, "probe", 429, 9223372036854775809)
    long_cooldown(args.engine, "body", 503, 121)
    long_cooldown(args.engine, "verify", 429, 121)
    long_cooldown(args.engine, "relink", 503, 121)
