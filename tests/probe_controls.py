"""Isolated WinHTTP regression tests for probe admission, limits and suggestions."""

import argparse
from collections import defaultdict
from contextlib import ExitStack
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import threading
import time


DATA = bytes(range(256)) * 8192
NAMES = {
    "/long.bin": "a" * 201 + ".bin",
    "/path.bin": "a" * 185 + ".bin",
    "/device.bin": "CON.txt",
    "/quoted.bin": "report; draft.bin",
}


class Source(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        first, last = map(int, re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers["Range"]).groups())
        hits = self.server.hits[self.path]
        hits.append(time.monotonic())
        status = delay = None
        if self.path == "/budget":
            status = 429
        elif self.path == "/too-late":
            status, delay = 503, formatdate(time.time() + 300, usegmt=True)
        elif len(hits) == 1:
            if self.path == "/cooling":
                status, delay = 429, "4"
            elif self.path == "/date":
                status, delay = 503, formatdate(time.time() + 3, usegmt=True)
            elif self.path in ("/limit", "/unlimit", "/limit429", "/cancel"):
                # The command lands after the worker read the row but before
                # it starts waiting. A 500 uses the original in-task retry.
                self.server.changed.wait(5)
                status, delay = (429, "2") if self.path in ("/limit429", "/cancel") else (500, None)
        if status:
            self.send_response(status)
            if delay:
                self.send_header("Retry-After", delay)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(206)
        self.send_header("ETag", '"probe-test"')
        if self.path in NAMES:
            self.send_header("Content-Disposition", f'attachment; filename="{NAMES[self.path]}"')
        self.send_header("Content-Range", f"bytes {first}-{last}/{len(DATA)}")
        self.send_header("Content-Length", str(last + 1 - first))
        self.end_headers()
        try:
            self.wfile.write(DATA[first:last + 1])
        except ConnectionError:
            pass  # Canceled while throttled.


def until(test, timeout=8):
    end = time.monotonic() + timeout
    while not test():
        if time.monotonic() > end:
            raise AssertionError(f"timeout at line {test.__code__.co_firstlineno}")
        time.sleep(.02)


def run(engine, baseline=False):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="dldm-probes-")))
        exe = root / "dldm.exe"
        shutil.copyfile(engine, exe)
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))

        def serve(host):
            server = stack.enter_context(ThreadingHTTPServer((host, 0), Source))
            server.hits = defaultdict(list)
            server.changed = threading.Event()
            threading.Thread(target=server.serve_forever, daemon=True).start()
            stack.callback(server.shutdown)
            return server, f"http://{host}:{server.server_port}"

        source, base = serve("127.0.0.1")
        other, healthy = serve("127.0.0.2")
        hits = source.hits

        def cli(*args, ok=True):
            out = subprocess.run([exe, *args], capture_output=True, timeout=10, env=env,
                                 creationflags=subprocess.CREATE_NO_WINDOW)
            result = json.loads(out.stdout)
            assert (out.returncode == 0) == ok == result["ok"], (args, result)
            return result

        def task(key):
            return next(t for t in cli("list")["tasks"] if t["id"] == key)

        def add(path, *args):
            return cli("add", base + path, "--segments", "1", *args)["id"]

        def complete(key):
            until(lambda: task(key)["state"] in ("completed", "failed"))
            row = task(key)
            assert row["state"] == "completed" and Path(row["path"]).read_bytes() == DATA, row
            return row["name"]

        def cleanup():
            source.changed.set()
            for t in cli("list")["tasks"]:
                if t["state"] not in ("canceled", "completed", "failed"):
                    cli("cancel", t["id"])
            until(lambda: not (root / "DLDM" / "worker.lock").exists(), 15)
            time.sleep(.2)

        assert not cli("list")["tasks"] and (root / "DLDM" / "queue.db").exists()
        stack.callback(cleanup)
        label = "baseline" if baseline else "candidate"
        for path in ("/limit429", "/limit", "/unlimit"):
            source.changed.clear()
            remove = path == "/unlimit"
            key = add(path, "--limit", "1" if remove else "0")
            until(lambda: hits[path])
            cli("limit", key, "0" if remove else "1")
            time.sleep(.1)
            source.changed.set()
            until(lambda: len(hits[path]) >= 3)
            time.sleep(1.1)
            row = task(key)
            if row["state"] == "running":
                # Freeze the first sample and read the drained file. Live
                # queue counters can lag a slow transfer by a sample tick.
                cli("pause", key)
                partial = root / f".dldm-{key}.part"

                def drained():
                    try:
                        with partial.open("rb"):
                            return True
                    except PermissionError:
                        return False

                until(drained)
                written = partial.stat().st_size
            else:
                written = Path(row["path"]).stat().st_size
            print(label, path, "written in ~1.1s:", written, "bytes", flush=True)
            if not baseline:
                assert row["limit"] == (0 if remove else 1024)
                if remove:
                    assert row["state"] == "completed", row
                    complete(key)
                else:
                    assert row["state"] == "running" and 0 < written <= 4096, row
            if row["state"] != "completed":
                cli("cancel", key)

        # More than three blocked rows force the worker to look beyond the
        # original admission window. Use a second numeric loopback address.
        queued = [add("/cooling")]
        until(lambda: hits["/cooling"])
        time.sleep(.15)
        queued += [add(f"/waiting{i}") for i in range(5)]
        start = time.monotonic()
        free = cli("add", healthy + "/healthy")["id"]
        complete(free)
        elapsed = other.hits["/healthy"][0] - start
        for key in queued:
            complete(key)
        delay = min(hits["/cooling"][1], *(hits[f"/waiting{i}"][0] for i in range(5))) - hits["/cooling"][0]
        print(label, f"healthy host admitted in {elapsed:.3f}s, cooling host resumed after {delay:.3f}s",
              flush=True)
        assert delay >= 3.95
        if baseline:
            return
        assert elapsed < 2 and delay < 6

        complete(add("/date"))
        assert 1.95 <= hits["/date"][1] - hits["/date"][0] <= 4
        key = add("/budget")
        until(lambda: task(key)["state"] == "failed")
        assert len(hits["/budget"]) == 4, hits["/budget"]

        deep = root / ("d" * max(1, 100 - len(str(root))))
        deep.mkdir()
        for path in NAMES:
            expected = NAMES[path] if path == "/quoted.bin" else path[1:]
            assert complete(add(path, "--dir", str(deep))) == expected
        # The raw suggestion fits, but " (1)" would cross MAX_PATH.
        suggested = "n" * (256 - len(str(deep)) - 5) + ".bin"
        occupied = deep / suggested
        assert len(str(occupied)) == 256 and len(suggested) <= 200
        occupied.write_bytes(b"keep")
        NAMES["/fallback.bin"] = suggested
        assert complete(add("/fallback.bin", "--dir", str(deep))) == "fallback.bin"
        cli("add", base + "/explicit", "--name", suggested, "--dir", str(deep), ok=False)
        assert occupied.read_bytes() == b"keep" and not hits["/explicit"]
        del NAMES["/fallback.bin"]
        cli("add", base + "/invalid", "--name", "CON.txt", ok=False)
        assert not hits["/invalid"]
        assert complete(add("/quoted.bin", "--name", "manual.bin")) == "manual.bin"
        key = add("/cancel")
        until(lambda: hits["/cancel"])
        until(lambda: task(key)["state"] == "queued")
        cli("cancel", key)
        until(lambda: not (root / "DLDM" / "worker.lock").exists())
        assert task(key)["state"] == "canceled" and len(hits["/cancel"]) == 1
        # This failure now cools the whole site, so perform it last.
        key = add("/too-late")
        until(lambda: task(key)["state"] == "failed")
        assert len(hits["/too-late"]) == 1, hits["/too-late"]
        assert not list(root.glob("*.part"))
        print("OK probe controls, backoffs, host fairness, filenames and cancellation")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1] / "build/dldm.exe")
    parser.add_argument("--baseline", type=Path)
    args = parser.parse_args()
    if not __debug__:
        raise RuntimeError("Enable Python assertions")
    if args.baseline:
        run(args.baseline, baseline=True)
    run(args.engine)
