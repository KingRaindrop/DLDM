"""DLDM integration tests. Only the test's temporary queue and loopback server are used."""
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
import tempfile
import threading
import time

EXE = Path(__file__).resolve().parents[1] / "build" / "dldm.exe"
DATA = bytes(range(251)) * 20000
DIGEST = sha256(DATA).hexdigest()
requests = []
version = '"fixed-v1"'
lock = threading.Lock()
dropped = {}
retry_release = threading.Event()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        path = self.path.split("?")[0]
        tag = version if path == "/change" else '"fixed"'
        blob = b"" if path == "/empty" else DATA
        if self.path == "/rotate?token=wrong":
            blob = b"!" * len(blob)  # same length and tag, different saved prefix
        if self.path == "/rotate?token=changed":
            tag = '"new-tag"'
        start, end = 0, len(blob) - 1
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
        partial = bool(match and path not in ("/single", "/empty", "/unknown", "/stream-drop"))
        if partial:
            start, end = map(int, match.groups())
        with lock:
            requests.append((path, start, end, self.headers.get("If-Range")))
            drop = path not in dropped and ((path == "/disconnect" and end > start + 1)
                                            or (path == "/stream-drop" and not match))
            if drop:
                # Only the response body is truncated, not the advertised length.
                cut = min(start + 180000, start + (end - start + 1) // 2)
                dropped[path] = (start, cut, end)
        self.send_response(206 if partial else 200)
        self.send_header("Content-Type", "application/octet-stream")
        if path != "/unknown":
            self.send_header("Content-Length", str(end - start + 1))
        if partial:
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(blob)}")
        if path != "/weak":
            self.send_header("ETag", tag)
        if path == "/named":
            self.send_header("Content-Disposition", "attachment; filename*=UTF-8''%E6%B5%8B%E8%AF%95.zip")
        self.end_headers()
        try:
            if drop:
                self.wfile.write(blob[start:cut])
                self.close_connection = True
                return
            for i in range(start, end + 1, 65536):
                self.wfile.write(blob[i:min(i + 65536, end + 1)])
                if path == "/quick" and i == start and end > start:
                    # Keep the old request alive until both commands have returned.
                    retry_release.wait(timeout=4)
                # Recovery checks remove the client rate limit and compare
                # request intervals, so avoid triggering slow-tail stealing there.
                if path == "/many" and end > 1:
                    time.sleep(0.012)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass


def cli(*args, ok=True):
    result = subprocess.run([EXE, *args], env=env, capture_output=True, timeout=10)
    assert result.stdout, (result.returncode, result.stderr)
    value = json.loads(result.stdout)
    assert value["ok"] == ok and (result.returncode == 0) == ok, (args, value, result.stderr)
    if ok and args[0] == "add" and args[1].lower().startswith("http://"):
        assert b"HTTP is unencrypted" in result.stderr
        assert b"secret1234" not in result.stderr
    return value


def task(id):
    return next(t for t in cli("list")["tasks"] if t["id"] == id)


def wait(id, state="completed", predicate=None, seconds=20):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        t = task(id)
        if t["state"] == state and (not predicate or predicate(t)):
            return t
        if t["state"] in ("failed", "canceled") and t["state"] != state:
            raise AssertionError(t)
        time.sleep(0.06)
    raise AssertionError(("timeout", task(id)))


def add(path, *args):
    return cli("add", base + path, *args)["id"]


def done(id, expected=DATA):
    t = wait(id)
    assert t["size"] == len(expected) == t["done"] and t["speed"] == 0, t
    assert Path(t["path"]).read_bytes() == expected, t
    assert "ZoneId=3" in Path(t["path"] + ":Zone.Identifier").read_text(), t
    return t


def data_spans(path, since=0):
    # Ignore the one-byte probe. Real range requests carry a strong If-Range.
    with lock:
        return [(start, end + 1) for p, start, end, tag in requests[since:] if p == path and tag]


def assert_coverage(spans):
    """Every byte must belong to exactly one checkpoint or new fast request."""
    cursor = 0
    for start, end in sorted(spans):
        assert cursor == start < end <= len(DATA), spans
        cursor = end
    assert cursor == len(DATA), spans


def checkpoint(id):
    with closing(sqlite3.connect(root / "DLDM" / "queue.db")) as sql:
        saved, = sql.execute("SELECT positions FROM jobs WHERE id=?", (id,)).fetchone()
    assert saved.startswith("v2:"), saved
    if not saved[3:]:
        return []
    spans = []
    for field in saved[3:].split(","):
        assert re.fullmatch(r"\d+-\d+", field), saved
        start, end = map(int, field.split("-"))
        assert 0 <= start < end <= len(DATA) and (not spans or spans[-1][1] <= start), saved
        spans.append((start, end))
    return spans


def pause_and_drain(id):
    wait(id, "running", lambda t: t["done"] > 0)
    cli("pause", id)
    wait(id, "paused")
    # The CLI persists the pause request before the coordinator flushes progress.
    # Windows prevents opening this file while the worker holds its exclusive handle.
    part = root / f".dldm-{id}.part"
    deadline = time.monotonic() + 8
    while True:
        try:
            with part.open("rb"):
                pass
            break
        except PermissionError:
            if time.monotonic() >= deadline:
                raise
            time.sleep(0.05)
    return part


def check_relink():
    id = add("/rotate?token=old", "--segments", "16", "--limit", "1024")
    part = pause_and_drain(id)
    saved = checkpoint(id)
    assert saved and task(id)["hasCheckpoint"]
    original = part.read_bytes()

    def replace(path, ok):
        response = subprocess.run([EXE, "relink", id, "--url-stdin"],
                                  input=(base+path+"\r\n").encode(), env=env,
                                  capture_output=True, timeout=15)
        assert b"token=" not in response.stdout + response.stderr
        assert json.loads(response.stdout)["ok"] == ok, response
        assert (response.returncode == 0) == ok
    query = json.dumps(dict(focus=id))
    snapshot = json.loads(subprocess.check_output([EXE, "view"], env=env,
                                                  input=(query+"\n").encode(), timeout=5))
    ranges = snapshot["focus"]["ranges"]
    assert snapshot["nonResumable"] == 0
    assert [(a,b) for a,b,_ in ranges if a<b] == saved
    assert sum(b-a for a,b,_ in ranges) == task(id)["done"]
    for invalid in ("/rotate?token=wrong","/rotate?token=changed","/newpath?token=old"):
        replace(invalid, False)
        assert task(id)["state"] == "paused" and checkpoint(id) == saved
        assert part.read_bytes() == original
    cli("limit", id, "0")
    before = len(requests)
    replace("/rotate?token=new-private", True)
    done(id)
    # The replacement lacks a trusted SHA. Verify every saved region once
    # before accepting it, followed only by requests into the remaining gaps.
    payload = data_spans("/rotate", before)
    assert payload[:len(saved)] == saved, (payload,saved)
    assert_coverage(payload)
    assert all(b"new-private" not in p.read_bytes() for p in (root/"DLDM").glob("queue.db*"))
    replace("/rotate?token=too-late", False)
    print("OK  real saved ranges, changed validator, content mismatch, path check, verified signed URL resume", flush=True)

    id = add("/old-source", "--sha256", DIGEST, "--limit", "1024")
    pause_and_drain(id)
    cli("limit", id, "0")
    replace("/new-source?token=updated", True)
    done(id)
    print("OK  verified cross-path renewal with expected SHA-256", flush=True)


def check_legacy():
    id = add("/legacy", "--segments", "3", "--limit", "512", "--sha256", DIGEST)
    part = pause_and_drain(id)
    # Emulate the old static three-lane format. Preserve the real file identity,
    # URL and strong ETag. The untouched third lane starts beyond the current EOF.
    block = len(DATA) // 3
    saved = [(0, 123456), (block, block + 32123)]
    with part.open("r+b") as f:
        f.truncate(0)
        for begin, end in saved:
            f.seek(begin)
            f.write(DATA[begin:end])
    partial_hash = sha256(part.read_bytes()).digest()

    def replace_checkpoint(value):
        with closing(sqlite3.connect(root / "DLDM" / "queue.db")) as sql:
            # Like a crash, leave a misleading progress counter ahead of disk.
            sql.execute("UPDATE jobs SET positions=?,segments=3,done=?,rate=0 WHERE id=?",
                        (value, len(DATA) - 1, id))
            sql.commit()

    for bad in ("v2:0-17,5-21", "v2:4-3", "v2:0-44x", f"v2:0-{len(DATA) + 1}",
                f"v2:0-{part.stat().st_size + 1}", f"42,{block}"):
        replace_checkpoint(bad)
        before = len(requests)
        cli("resume", id)
        failed = wait(id, "failed")
        assert failed["error"] and not Path(failed["path"]).exists(), (bad, failed)
        assert not data_spans("/legacy", before), bad
        assert sha256(part.read_bytes()).digest() == partial_hash, bad

    replace_checkpoint(f"{saved[0][1]},{saved[1][1]},{block * 2}")
    before = len(requests)
    cli("resume", id)
    done(id)
    assert_coverage(saved + data_spans("/legacy", before))
    print("OK  corrupt checkpoints rejected; legacy cursors preserve disjoint verified bytes", flush=True)


def check():
    global version
    assert cli("list")["tasks"] == []
    for invalid in ("../escape", "CON.txt", "bad:stream", "x.", r"C:\file", "AUX"):
        cli("add", base + "/test", "--name", invalid, ok=False)
    cli("add", "file:///C:/Windows/win.ini", ok=False)
    cli("add", "https://u:p@example.com/test", ok=False)
    cli("add", base + "/test", "--segments", "0", ok=False)
    print("OK  input validation", flush=True)

    (root / "测试.zip").write_bytes(b"keep existing file")
    t = done(add("/named?token=secret1234", "--sha256", DIGEST))
    assert t["name"] == "测试 (1).zip" and t["segments"] == 4 and t["resumable"], t
    assert (root / "测试.zip").read_bytes() == b"keep existing file"
    assert "secret1234" not in json.dumps(cli("list"))
    assert all(b"secret1234" not in p.read_bytes() for p in (root / "DLDM").glob("queue.db*"))
    assert 1 <= t["peak"] <= t["segments"] and t["active"] == 0, t
    assert t["requests"] == len(data_spans("/named")) and t["requests"] >= t["peak"], t
    print("OK  4-lane ceiling, SHA-256, zone marker, Unicode, no overwrite, URL privacy", flush=True)

    for path in ("/single", "/weak", "/unknown", "/empty"):
        t = done(add(path), b"" if path == "/empty" else DATA)
        assert t["segments"] == 1 and not t["resumable"], t
    print("OK  ignored Range, no validator, unknown size, empty file", flush=True)
    done(add("/stream-drop"))
    assert "/stream-drop" in dropped and len([r for r in requests if r[0] == "/stream-drop"]) >= 3
    done(add("/disconnect"))
    start, cut, end = dropped["/disconnect"]
    spans = data_spans("/disconnect")
    spans.remove((start, end + 1))
    assert any(start < resume <= cut for resume, _ in spans), (start, cut, spans)
    print("OK  interrupted stream restarts; disconnected range resumes", flush=True)

    id = add("/quick", "--segments", "1")
    try:
        wait(id, "running", lambda t: t["done"] > 0)
        cli("pause", id)
        before = len(requests)
        cli("retry", id)
    finally:
        retry_release.set()
    t = done(id)
    assert t["segments"] == t["peak"] == 1 and t["resumable"], t
    assert_coverage(data_spans("/quick", before))
    print("OK  single lane, immediate pause/retry cannot restore stale progress", flush=True)

    id = add("/slow", "--limit", "640", "--name", "带 空格.bin")
    pause_and_drain(id)
    snap = wait(id, "paused")
    assert 0 < snap["done"] < len(DATA) and snap["limit"] == 640 * 1024, snap
    saved = checkpoint(id)
    assert sum(end - begin for begin, end in saved) == snap["done"], (saved, snap)
    before = len(requests)
    cli("limit", id, "0")
    cli("resume", id)
    done(id)
    assert_coverage(saved + data_spans("/slow", before))
    print("OK  limit, pause, resume missing bytes only", flush=True)

    id = add("/missing-part", "--limit", "512")
    part = pause_and_drain(id)
    moved = part.with_suffix(".saved")
    part.rename(moved)
    original = moved.read_bytes()
    cli("resume", id)
    assert "Missing partial file" in wait(id, "failed")["error"]
    assert not part.exists(), "Never resume an old checkpoint on an empty file"
    cli("limit", id, "0")
    before = len(requests)
    cli("retry", id)
    done(id)
    assert_coverage(data_spans("/missing-part", before))
    assert moved.read_bytes() == original
    print("OK  missing partial blocks resume, explicit retry safely creates a new file", flush=True)

    id = add("/change", "--limit", "1024")
    pause_and_drain(id)
    version = '"fixed-v2"'
    cli("resume", id)
    t = wait(id, "failed")
    assert "changed" in t["error"] and not Path(t["path"]).exists(), t
    cli("limit", id, "0")
    cli("retry", id)
    done(id)
    print("OK  version mismatch rejected, explicit retry starts fresh", flush=True)
    id = add("/hash", "--sha256", "0" * 64)
    t = wait(id, "failed")
    assert "SHA-256" in t["error"] and not Path(t["path"]).exists(), t
    cli("cancel", id)
    wait(id, "canceled")
    deadline = time.monotonic() + 3
    while list(root.glob("*.part")):
        assert time.monotonic() < deadline, list(root.glob("*.part"))
        time.sleep(0.05)
    print("OK  SHA-256 failure never published, cancellation removed only the partial file", flush=True)
    check_legacy()
    check_relink()

    # In a dedicated queue, own the worker subprocess so the crash test never
    # terminates an unrelated process, even when the user is also running DLDM.
    time.sleep(1.6)
    worker = subprocess.Popen([EXE, "worker"], env=env)
    try:
        time.sleep(0.2)
        id = add("/restart", "--limit", "512")
        wait(id, "running", lambda t: t["done"] > 700000 and checkpoint(id))
        assert worker.poll() is None
    finally:
        worker.kill()
        worker.wait(timeout=5)
    saved = checkpoint(id)
    assert saved
    before = len(requests)
    cli("limit", id, "0")
    cli("start")
    done(id)
    assert_coverage(saved + data_spans("/restart", before))
    print("OK  abrupt worker termination and checkpoint recovery", flush=True)

    with ThreadPoolExecutor(max_workers=5) as pool:
        ids = list(pool.map(lambda _: add("/many", "--name", "mirror.bin"), range(5)))
    names = {done(item)["name"] for item in ids}
    assert len(names) == len(ids)
    print("OK  concurrent producers, queue draining, duplicate filenames", flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="dldm-test-", dir=EXE.parent) as temp:
        root = Path(temp)
        env = dict(os.environ, DLDM_HOME=temp, DLDM_DOWNLOADS=temp)
        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        base = "http://127.0.0.1:" + str(server.server_port)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check()
        finally:
            try:
                for row in cli("list")["tasks"]:
                    if row["state"] in ("running", "probing", "queued", "paused", "failed"):
                        cli("cancel", row["id"])
            finally:
                server.shutdown()
                server.server_close()
                time.sleep(1.8)
