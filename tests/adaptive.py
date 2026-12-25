"""Black-box adaptive downloading tests. Run after scripts/Build.ps1.

The server listens on loopback only. Each accepted HTTP/1.1 socket gets an ID,
so reuse is measured independently of the downloader's counters. DB and output
files live in a dedicated temporary directory under build/. Use --benchmark
to compare one and four lanes with identical 5 MiB/s per-socket pacing.
"""
import argparse
from collections import Counter
from dataclasses import dataclass
from hashlib import sha256, shake_256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import threading
from time import monotonic, sleep


EXE = Path(__file__).resolve().parents[1] / "build" / "dldm.exe"
MIB = 1 << 20
CAP = 4
TAG = '"adaptive-v1"'
# Different offsets must contain different bytes. Include a partial final block.
DATA = shake_256(b"DLDM/adaptive-v1").digest(32 * MIB + 193)
NORMAL_RATE = 5 * MIB


@dataclass
class Span:
    socket_id: int
    start: int
    stop: int  # exclusive
    opened: float
    status: int = 206
    sent: int = 0
    closed: float = 0


class Server(ThreadingHTTPServer):
    def __init__(self, status, benchmark=False):
        super().__init__(("127.0.0.1", 0), Handler)
        self.benchmark = benchmark
        self.data = memoryview(DATA)[:32 * MIB] if benchmark else memoryview(DATA)
        self.digest = sha256(self.data).hexdigest()
        self.lock = threading.Lock()
        self.sockets = 0
        self.spans = []
        self.status = status
        self.refusal = None
        self.warmup = 0

    def begin(self, socket_id, start, stop):
        with self.lock:
            span = Span(socket_id, start, stop, monotonic())
            slow = not self.benchmark and not self.status and not self.spans
            if len(self.spans) == 1:
                self.warmup = self.spans[0].sent
            # Wait for real concurrent traffic before throttling, so there is
            # room to observe both a reduction and a subsequent increase.
            if self.status and not self.refusal and sum(not s.closed for s in self.spans) >= 2:
                span.status = self.status
                self.refusal = span
            self.spans.append(span)
            return span, slow


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def setup(self):
        super().setup()
        with self.server.lock:
            self.server.sockets += 1
            self.socket_id = self.server.sockets

    def log_message(self, *args):
        pass

    def do_GET(self):
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        if not match:
            return self.send_error(400, "Expected a byte range")
        start, last = map(int, match.groups())
        data = self.server.data
        if not 0 <= start <= last < len(data):
            return self.send_error(416)
        probe = start == last == 0 and "If-Range" not in self.headers
        if not probe and self.headers.get("If-Range") != TAG:
            return self.send_error(412, "Missing or wrong validator")
        span, slow = (None, False) if probe else self.server.begin(self.socket_id, start, last + 1)
        try:
            if span and span.status != 206:
                self.send_response(span.status)
                self.send_header("Retry-After", "1")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(last + 1 - start))
            self.send_header("Content-Range", f"bytes {start}-{last}/{len(data)}")
            self.send_header("ETag", TAG)
            self.end_headers()
            # Pace the fixture using a monotonic deadline rather than assuming
            # Windows sleep() handles every sub-10ms delay precisely.
            speed = 0.6 * MIB if slow else NORMAL_RATE
            epoch = monotonic()
            for pos in range(start, last + 1, 65536):
                block = data[pos:min(pos + 65536, last + 1)]
                # Include the last block in the budget. A fresh range must
                # not gain a free 64 KiB burst on a reused socket.
                due = epoch + (pos - start + len(block)) / speed
                if due > monotonic():
                    sleep(max(0, due - monotonic()))
                self.wfile.write(block)
                if span:
                    span.sent += len(block)
        except (ConnectionError, TimeoutError):
            # An intentional tail split can stop the original response early.
            self.close_connection = True
        finally:
            if span:
                with self.server.lock:
                    span.closed = monotonic()


def cli(env, *args):
    p = subprocess.run([EXE, *args], capture_output=True, env=env, timeout=15)
    assert p.returncode == 0 and p.stdout, (args, p.returncode, p.stdout, p.stderr)
    result = json.loads(p.stdout)
    assert result["ok"], result
    return result


def verify(server, task, samples, cap, elapsed):
    assert task["state"] == "completed" and task["resumable"], task
    assert task["done"] == task["size"] == len(server.data), task
    assert sha256(Path(task["path"]).read_bytes()).hexdigest() == server.digest, task
    assert task["active"] == 0 and 1 <= task["peak"] <= task["segments"] == cap, task
    spans = server.spans
    pieces = [s for s in spans if s.status == 206]
    assert task["requests"] == len(spans), (task, len(spans))
    sockets = Counter(s.socket_id for s in pieces)
    # A split may intentionally leave unused bytes in the original TCP receive
    # buffer. Check for holes in the union, not the sum of announced lengths.
    covered = 0
    for s in sorted(pieces, key=lambda s: s.start):
        assert s.start <= covered, ("Missing bytes", covered, s)
        covered = max(covered, s.start + s.sent)
    assert covered == len(server.data), covered
    if server.benchmark:
        rate = covered / MIB / elapsed
        print(f"--segments {cap}: {elapsed:.2f}s, {rate:.2f} MiB/s, peak {task['peak']}, "
              f"{len(pieces)} ranges, {server.sockets} TCP socket(s) including probe, SHA-256 OK",
              flush=True)
        return
    assert task["growths"] > 0 and task["splits"] > 0 and task["peak"] > 1, task
    assert max(sockets.values()) > 1, ("No socket reused across data requests", sockets)
    overlap = max(sum(s.opened <= now.opened < s.closed for s in pieces) for now in pieces)
    assert overlap > 1, ("Server saw serial traffic", spans)
    stats = (f"{len(pieces)} successful ranges on {len(sockets)} TCP sockets, "
             f"peak {task['peak']}, splits {task['splits']}, steals {task['steals']}, "
             f"growths {task['growths']}, backoffs {task['backoffs']}")
    if not server.status:
        assert task["steals"] > 0, ("Slow tail was not split", task)
        slow = pieces[0]
        # A cold start must see progress before trying more sockets.
        assert 0 < server.warmup < slow.stop - slow.start, ("Unexpected warmup", server.warmup)
        assert any(slow.start < s.start < slow.stop and s.socket_id != slow.socket_id
                   for s in pieces[1:]), ("No other connection helped the slow request", spans)
        print(f"OK  slow first connection, second after {server.warmup} bytes:", stats, flush=True)
        return
    refusal = server.refusal
    assert refusal and task["backoffs"] > 0, ("Rate limit did not trigger", task)
    # Ignore a request already being dispatched when the refusal arrived.
    after = [s for s in pieces if s.opened > refusal.opened + 0.15]
    assert after, ("No retries", spans)
    gap = after[0].opened - refusal.opened
    assert gap >= 0.96, ("Retry-After violated", gap, spans)
    reduced = [t for t in samples if t["backoffs"] and t["target"] < 3]
    assert reduced, ("Did not observe reduced target", task)
    assert task["growths"] > reduced[0]["growths"], ("No recovery after throttling", task)
    assert any(a.opened < b.opened < a.closed for a in after for b in after), (
        "No concurrent requests observed after Retry-After", after)
    print(f"OK  HTTP {server.status}, waited {gap:.2f}s, reduced target {reduced[0]['target']}:",
          stats, flush=True)


def exercise(env, status=0, *, cap=CAP, benchmark=False):
    with Server(status, benchmark) as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            label = f"benchmark-{cap}" if benchmark else f"adaptive-{status}"
            url = f"http://127.0.0.1:{server.server_port}/{label}.bin"
            started = monotonic()
            key = cli(env, "add", url, "--segments", str(cap), "--sha256", server.digest)["id"]
            samples = []
            deadline = monotonic() + 45
            while monotonic() < deadline:
                task = next(t for t in cli(env, "list")["tasks"] if t["id"] == key)
                if task["state"] == "running":
                    samples.append(task)
                elif task["state"] == "completed":
                    elapsed = monotonic() - started
                    break
                elif task["state"] not in ("queued", "probing"):
                    raise AssertionError(task)
                sleep(0.09)
            else:
                raise AssertionError(("Timed out", task))
            # A relinquished TCP tail can take a moment to report a broken pipe.
            deadline = monotonic() + 5
            while any(not s.closed for s in server.spans) and monotonic() < deadline:
                sleep(0.05)
            assert all(s.closed for s in server.spans), server.spans
            verify(server, task, samples, cap, elapsed)
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    options = argparse.ArgumentParser(description=__doc__)
    options.add_argument("--benchmark", action="store_true",
                         help="run just the 32 MiB 1-vs-4 comparison, without injected failures")
    args = options.parse_args()
    with tempfile.TemporaryDirectory(prefix="dldm-adaptive-", dir=EXE.parent) as temp:
        env = dict(os.environ, DLDM_HOME=temp, DLDM_DOWNLOADS=temp)
        try:
            if args.benchmark:
                print(f"Loopback | 32 MiB | {NORMAL_RATE / MIB:g} MiB/s per socket | "
                      "wall time from enqueue to observed completion, including SHA-256", flush=True)
                for cap in (1, CAP):
                    exercise(env, cap=cap, benchmark=True)
            else:
                for status in (0, 429, 503):
                    exercise(env, status)
        finally:
            for task in cli(env, "list")["tasks"]:
                if task["state"] in ("queued", "running", "probing", "paused"):
                    cli(env, "cancel", task["id"])
            # Only the worker for our isolated queue can hold this lock.
            deadline = monotonic() + 12
            while (Path(temp) / "DLDM" / "worker.lock").exists() and monotonic() < deadline:
                sleep(0.1)
            sleep(0.2)
