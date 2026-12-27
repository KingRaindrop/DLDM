"""Compare two Windows workers on identical local, verified downloads.

python -B tests/rate_cost.py --rounds 4
Pass --caps 0 to test uncapped transfers. Temporary queues share the output
directory. Requires psutil.
"""
import argparse
from contextlib import closing
import ctypes
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import sqlite3
from statistics import median
import subprocess
import tempfile
import threading
import time

import psutil


ROOT = Path(__file__).resolve().parents[1] / "build" / "standard-051"
OUTPUT = ROOT / "engine"
MIB = 1024 * 1024
BLOCK = memoryview(hashlib.shake_256(b"DLDM-rate-051").digest(MIB))


def worker_cycles(worker):
    """Capture the worker's cycles alongside the coarser Windows CPU timer."""
    value = ctypes.c_ulonglong()
    if not ctypes.windll.kernel32.QueryProcessCycleTime(
            ctypes.c_void_p(int(worker._handle)), ctypes.byref(value)):
        raise ctypes.WinError()
    return value.value


class LocalSource(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def handle(self):
        try:
            super().handle()
        except (ConnectionError, TimeoutError):
            self.close_connection = True

    def do_GET(self):
        span = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not span:
            return self.send_error(400)
        start, end = map(int, span.groups())
        size = int(self.path.split("/")[1])
        if not 0 <= start <= end < size:
            return self.send_error(416)
        self.send_response(206)
        self.send_header("Content-Length", str(end + 1 - start))
        self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.send_header("ETag", '"cost"')
        self.end_headers()
        while start <= end:
            offset = start % MIB
            n = min(end - start + 1, MIB - offset, 256 * 1024)
            self.wfile.write(BLOCK[offset:offset+n])
            start += n


def measure(exe, port, mib, cap, segments):
    with tempfile.TemporaryDirectory(dir=OUTPUT, prefix="rate-") as path:
        env = dict(os.environ, DLDM_HOME=path, DLDM_DOWNLOADS=path)
        root = Path(path)
        home = root / "DLDM"

        def cli(*args):
            output = subprocess.check_output([exe, *args], env=env, timeout=12, stderr=subprocess.PIPE,
                                             creationflags=subprocess.CREATE_NO_WINDOW)
            return json.loads(output)

        assert not cli("list")["tasks"] and (home / "queue.db").is_file()
        with closing(sqlite3.connect(home / "queue.db", isolation_level=None)) as db, \
                subprocess.Popen([exe, "worker"], env=env, creationflags=subprocess.CREATE_NO_WINDOW) as worker:
            proc = psutil.Process(worker.pid)
            # Measure the transfer, not cold process startup. A busy machine
            # can take longer than 100 ms to create the worker lock.
            deadline = time.monotonic() + 5
            while not (home / "worker.lock").exists():
                assert worker.poll() is None, "worker exited before taking the queue lock"
                assert time.monotonic() < deadline, "worker did not acquire the queue lock"
                time.sleep(.01)
            time.sleep(.10)
            assert (home / "worker.lock").exists() and worker.poll() is None
            base = proc.cpu_times()
            start_cycles = worker_cycles(worker)
            before = proc.io_counters()
            samples = []
            started = time.monotonic()
            key = cli("add", f"http://127.0.0.1:{port}/{mib*MIB}/test.bin", "--segments",
                      str(segments), "--name", "test.bin", "--limit", str(cap * 1024))["id"]
            try:
                while True:
                    state, done, error = db.execute("SELECT state,done,error FROM jobs WHERE id=?", (key,)).fetchone()
                    if state == "completed":
                        break
                    assert state in ("queued", "probing", "running"), (state, error)
                    assert time.monotonic() - started < 30 + mib / (cap or 16)
                    with proc.oneshot():
                        mem = proc.memory_full_info()
                        samples.append((mem.uss / MIB, mem.rss / MIB, proc.num_handles(), proc.num_threads()))
                    time.sleep(.05)
                elapsed = time.monotonic() - started
                cpu = proc.cpu_times()
                cycles = worker_cycles(worker) - start_cycles
                after = proc.io_counters()
                seconds = (cpu.user + cpu.system) - (base.user + base.system)
                assert done == mib * MIB and (not cap or mib / elapsed <= cap * 1.03)
                with (root / "test.bin").open("rb") as f:
                    for _ in range(mib):
                        assert f.read(MIB) == BLOCK
                    assert not f.read(1)
                assert worker.wait(timeout=6) == 0
                counts = db.execute("SELECT peak,requests FROM transfer_stats WHERE id=?", (key,)).fetchone()
                result = dict(cap=cap, mib=mib, elapsed=elapsed, speed=mib / elapsed, cpu_s=seconds,
                              cycles_M=cycles / 1e6,
                              user_s=cpu.user-base.user, kernel_s=cpu.system-base.system,
                              cost=seconds*1024 / mib, write_ops=after.write_count-before.write_count,
                              read_ops=after.read_count-before.read_count, writes=after.write_bytes-before.write_bytes,
                              peak_lanes=counts[0], requests=counts[1], samples=len(samples))
                for i, field in enumerate(("uss", "rss", "handles", "threads")):
                    values = [s[i] for s in samples]
                    result[field] = sum(values) / len(values)
                    result["peak_" + field] = max(values)
                return result
            finally:
                if worker.poll() is None:
                    cli("cancel", key)
                    worker.wait(timeout=10)


def main(args):
    OUTPUT.mkdir(parents=True, exist_ok=True)
    names = {"before": args.baseline.resolve(), "after": args.candidate.resolve()}
    raw = {"sha256": {label: hashlib.sha256(exe.read_bytes()).hexdigest() for label, exe in names.items()},
           "segments": args.segments, "cores": psutil.cpu_count(), "samples": []}
    with ThreadingHTTPServer(("127.0.0.1", 0), LocalSource) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            for cap in args.caps:
                for n in range(args.rounds):
                    order = list(names) if not n % 2 else list(reversed(names))
                    for label in order:
                        res = measure(names[label], server.server_port, cap*args.seconds if cap else args.uncapped_mib,
                                      cap, args.segments)
                        raw["samples"].append(dict(label=label, round=n+1, **res))
                        args.output.write_text(json.dumps(raw, indent=2), encoding="utf8")
                        print(label, cap, n+1, "MiB/s %.2f, cpu %.3fs, uss %.2f, handles %.1f, writes %d" %
                              tuple(res[k] for k in ("speed", "cpu_s", "uss", "handles", "write_ops")), flush=True)
                for label in names:
                    rows = [s for s in raw["samples"] if s["cap"] == cap and s["label"] == label]
                    print("median", label, cap, {k: round(median(r[k] for r in rows), 4)
                          for k in ("speed", "cpu_s", "cycles_M", "cost", "uss", "rss", "handles", "threads", "write_ops")})
        finally:
            server.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, default=ROOT / "baseline" / "dldm.exe")
    parser.add_argument("--candidate", type=Path, default=ROOT.parent / "flutter" / "dldm.exe")
    parser.add_argument("--output", type=Path, default=OUTPUT / "rate-release.json")
    parser.add_argument("--rounds", type=int, default=4)
    parser.add_argument("--seconds", type=int, default=6)
    parser.add_argument("--caps", type=int, nargs="+", default=[100, 1])
    parser.add_argument("--uncapped-mib", type=int, default=1024, help="file size for --caps 0")
    parser.add_argument("--segments", type=int, default=16)
    args = parser.parse_args()
    if args.uncapped_mib <= 0 or any(c < 0 for c in args.caps):
        parser.error("Use positive sizes and non-negative limits")
    OUTPUT = args.output.resolve().parent
    main(args)
