"""Loopback-only real-engine tests for signed redirects, relink and host admission."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, closing
import hashlib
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

from transfer_recovery import DATA, until


def run(engine, legacy):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dldm-relink-")))
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
        exe = root / "dldm.exe"
        shutil.copyfile(legacy or engine, exe)
        home = root / "DLDM"
        lock = home / "worker.lock"
        hits = defaultdict(list)
        gates = {}
        throttle = {}
        signed = "/signed%2fname?sig=A%2fb%2b9"

        class Source(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                path = self.path
                a, b = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
                hits[path].append((time.monotonic(), a, b))
                if path == "/folder/start":
                    self.send_response(302)
                    self.send_header("Location", ".." + signed)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                if path.lower() == signed.lower() and path != signed:
                    self.send_error(403)
                    return
                if path in throttle and len(hits[path]) == throttle[path][0]:
                    _, code, delay = throttle[path]
                    self.send_response(code)
                    self.send_header("Retry-After", str(delay))
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(206)
                self.send_header("ETag", '"stable"')
                self.send_header("Content-Range", f"bytes {a}-{b}/{len(DATA)}")
                self.send_header("Content-Length", str(b-a+1))
                self.end_headers()
                try:
                    if a == 0 and b >= 262144 and path in gates:
                        self.wfile.write(DATA[:262144])
                        gates[path].wait(12)
                        a = 262144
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

        def cli(*args, url=None, ok=True):
            body = (url + "\n").encode() if url else None
            p = subprocess.run([exe, *args], input=body, capture_output=True, cwd=root, env=env,
                               creationflags=subprocess.CREATE_NO_WINDOW, timeout=25)
            result = json.loads(p.stdout)
            assert (p.returncode == 0) == result["ok"] == ok, (args, result)
            return result

        def sql(query, *args):
            path = (home / "queue.db").as_uri() + "?mode=ro"
            with closing(sqlite3.connect(path, uri=True)) as db:
                return db.execute(query, args).fetchall()

        def state(key):
            return sql("SELECT state FROM jobs WHERE id=?", key)[0][0]

        def finished(key):
            until(lambda: state(key) in ("failed", "completed"))
            row = sql("SELECT state,error,path FROM jobs WHERE id=?", key)[0]
            assert row[0] == "completed" and Path(row[2]).read_bytes() == DATA, row

        def cleanup():
            for e in gates.values():
                e.set()
            for task in cli("list")["tasks"]:
                if task["state"] not in ("completed", "failed", "canceled"):
                    cli("cancel", task["id"])
            until(lambda: not lock.exists(), 18)
            time.sleep(.2)

        def checkpoint(path, *options):
            # Hold the response after a contiguous prefix. The small rate cap
            # prevents discarding an entire response when a pause is delivered.
            endpoint = signed if path == "/folder/start" else path
            event = gates[endpoint] = threading.Event()
            key = cli("add", base + path, "--segments", "1", "--limit", "512", *options)["id"]
            try:
                until(lambda: sql("SELECT done FROM jobs WHERE id=?", key)[0][0] > 0)
                cli("pause", key)
                time.sleep(.1)
            finally:
                event.set()
            until(lambda: not lock.exists())
            saved = sql("SELECT done FROM jobs WHERE id=?", key)[0][0]
            assert state(key) == "paused" and 0 < saved < len(DATA), saved
            cli("limit", key, "0")
            return key, saved

        assert cli("list")["tasks"] == [] and (home / "queue.db").exists()
        stack.callback(cleanup)

        key, saved = checkpoint("/folder/start", "--name", "signed.bin")
        if legacy:
            # The detached worker releases its queue lock just before exit.
            time.sleep(.3)
            shutil.copyfile(engine, exe)
        before = len(hits[signed])
        cli("resume", key)
        finished(key)
        assert hits[signed][before][1:] == (0, 0) and hits[signed][before+1][1] == saved
        print(f"OK signed 302 and {'legacy' if legacy else 'new'} checkpoint resumed at {saved}", flush=True)

        # Force the same task into the worker's deferred map. Relink it
        # before the next sweep while its original host remains blocked.
        key, _ = checkpoint("/old", "--sha256", hashlib.sha256(DATA).hexdigest())
        throttle["/old"] = (len(hits["/old"]) + 1, 429, 4)
        cli("resume", key)
        until(lambda: len(hits["/old"]) >= throttle["/old"][0] and state(key) == "queued")
        start = hits["/old"][-1][0]
        cli("pause", key)
        cli("relink", key, "--url-stdin", url=other + "/new")
        # A pinned hash requires a 1-byte probe and two verification ranges.
        until(lambda: len(hits["/new"]) >= 4)
        free = hits["/new"][3][0] - start
        finished(key)
        assert free < 2 and sql("SELECT host FROM jobs WHERE id=?", key) == [("127.0.0.2",)], free
        peer = cli("add", base + "/blocked")["id"]
        until(lambda: state(peer) == "queued")
        for n in range(4):
            cli("limit", peer, str(n))
        healthy = cli("add", other + "/healthy")["id"]
        finished(healthy)
        cli("limit", peer, "0")
        finished(peer)
        blocked = hits["/blocked"][0][0] - start
        assert hits["/healthy"][0][0] - start < 3.5 and blocked >= 3.95, blocked
        print(f"OK deferred relink and queue-cache invalidation: new host {free:.3f}s, "
              f"old host {blocked:.3f}s", flush=True)

        key, saved = checkpoint("/verify")
        cli("limit", key, "64")
        replacement = "/verify?new"
        throttle[replacement] = (3, 429, 2)
        # Keep a worker alive on another host while the CLI observes a 429.
        gates["/live"] = threading.Event()
        live = cli("add", other + "/live", "--segments", "1")["id"]
        until(lambda: len(hits["/live"]) >= 2)
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(cli, "relink", key, "--url-stdin", url=base + replacement)
            until(lambda: len(hits[replacement]) >= 3)
            origin = hits[replacement][2][0]
            until(lambda: sql("SELECT 1 FROM host_cooldowns WHERE host='127.0.0.1'"))
            peer = cli("add", base + "/peer")["id"]
            other_task = cli("add", other + "/bypass")["id"]
            finished(other_task)
            gates["/live"].set()
            finished(live)
            assert hits["/bypass"][0][0] - origin < 1.8
            future.result(timeout=15)
        cli("limit", key, "0")
        finished(key)
        finished(peer)
        timeline = hits[replacement]
        retry = timeline[3][0] - origin
        peer_delay = hits["/peer"][0][0] - origin
        assert min(retry, peer_delay) >= 1.95 and timeline[2][1:] == timeline[3][1:], timeline
        cursor = 0
        count = 0
        for i, (when, a, b) in enumerate(timeline[1:], 1):
            if a == b == 0:
                assert when - timeline[1][0] >= saved / 65536 + 1.9, timeline
                break
            if i == 2:  # 429, no payload delivered.
                continue
            assert a == cursor and b + 1 <= (when - timeline[1][0] + 1.05) * 65536, timeline
            cursor = b + 1
            count += 1
        assert cursor == saved and count <= 2 + (max(0, saved - 131072) + 262143) // 262144, timeline
        print(f"OK verified {saved} bytes at 64 KiB/s in {count} successful ranges, "
              f"429 retry {retry:.3f}s, independent worker {peer_delay:.3f}s", flush=True)

        # A peer may introduce a cooldown between recheck ranges. A limit
        # edit made *during* that wait must govern the next request.
        key, _ = checkpoint("/downshift")
        cli("limit", key, "64")
        down = "/downshift?new"
        throttle["/external"] = (1, 429, 3)
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(cli, "relink", key, "--url-stdin", url=base + down)
            until(lambda: len(hits[down]) >= 2)
            peer = cli("add", base + "/external")["id"]
            until(lambda: hits["/external"] and state(peer) == "queued")
            time.sleep(1.4)
            cli("limit", key, "1")
            until(lambda: len(hits[down]) >= 3)
            wait = hits[down][2][0] - hits["/external"][0][0]
            cli("limit", key, "0")
            future.result(timeout=5)
        finished(key)
        finished(peer)
        assert wait >= 2.95 and hits[down][2][1:] == (65536, 66559), hits[down]
        print(f"OK relink waited {wait:.3f}s for a peer's cooldown, downshifted to 1 KiB", flush=True)

        key, _ = checkpoint("/cancel")
        throttle["/cancel?new"] = (1, 503, 15)
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(cli, "relink", key, "--url-stdin", url=base + "/cancel?new", ok=False)
            until(lambda: hits["/cancel?new"] and sql("SELECT 1 FROM host_cooldowns WHERE host='127.0.0.1'"))
            start = time.monotonic()
            cli("cancel", key)
            future.result(timeout=3)
            assert state(key) == "canceled" and len(hits["/cancel?new"]) == 1
            print(f"OK canceled 503 probe backoff in {time.monotonic()-start:.3f}s", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1] / "build/dldm.exe")
    parser.add_argument("--legacy", type=Path, help="Optionally create the signed redirect checkpoint with V0 or V1")
    args = parser.parse_args()
    if not __debug__:
        raise RuntimeError("Enable assertions")
    run(args.engine, args.legacy)
