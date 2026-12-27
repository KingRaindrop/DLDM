"""Exercise dldm's real SOCKS5 client using only loopback and a disposable queue.

The test endpoint terminates SOCKS5 itself and serves the HTTP response on
the same socket. It never resolves, connects or relays to an upstream host.
"""
from contextlib import closing, contextmanager
from datetime import datetime, timedelta, timezone
from hashlib import sha256, shake_256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import sqlite3
import ssl
import subprocess
import tempfile
import threading
from time import monotonic, sleep


EXE = Path(__file__).resolve().parents[1] / "build" / "dldm.exe"
HOST = "socks-only.invalid"
USER = "proxy-test-user-账号"
PASS = 'proxy-test-secret-密"&\\码'
DATA = shake_256(b"DLDM/SOCKS5").digest(8 * 1024 * 1024 + 193)
SAMPLES = {
    "/anonymous.bin": DATA[:70003],
    "/retry.bin": DATA[:70005],
    "/redirect.bin": DATA[100000:170017],
    "/stream.bin": DATA[200000:350089],
    "/wrong.bin": DATA[400000:500057],
    "/ranges.bin": DATA,
}
TAG = '"socks-fixture-v1"'
SIGNED = "/signed/%2e%2e/file%2fname?sig=a%2fb%2b9+%20"
SAMPLES[SIGNED] = DATA[100000:170017]


class Endpoint(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = 8

    def log_message(self, *args):
        pass

    def read(self, count):
        data = self.rfile.read(count)
        if len(data) != count:
            raise EOFError()
        return data

    def field(self):
        return self.read(self.read(1)[0])

    def handle(self):
        s = self.server
        if s.mode == "direct":
            s.contacted.set()  # A credential error must not fall back to direct.
            return
        try:
            if self.read(1) != b"\x05":
                return
            method = 2 if s.mode == "auth" else 0
            if method not in self.field():
                self.wfile.write(b"\x05\xff")
                return
            self.wfile.write(bytes([5, method]))
            if method == 2:
                if self.read(1) != b"\x01":
                    return
                s.auth_attempts += 1
                if (self.field(), self.field()) != (USER.encode(), PASS.encode()):
                    s.rejected.set()
                    self.wfile.write(b"\x01\x01")
                    return
                if s.auth_attempts in s.drop_replies:
                    return  # Transient EOF before the proxy can confirm authentication.
                self.wfile.write(b"\x01\x00")
            # CONNECT must pass the name (ATYP 3) for proxy-side DNS.
            if self.read(4) != b"\x05\x01\x00\x03" or self.field() != HOST.encode():
                return
            if int.from_bytes(self.read(2), "big") != 8080:
                return
            s.contacted.set()
            self.wfile.write(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")
            if s.mode == "tls":
                with s.context.wrap_socket(self.connection, server_side=True) as channel:
                    if channel.recv(1):
                        s.http_sent.set()
                return
            self.tunnel = object()  # Stable for all requests on this one socket.
            super().handle()
        except (ConnectionError, TimeoutError, EOFError, ssl.SSLError):
            pass  # Intentional aborts, including pause and TLS refusal.

    def do_GET(self):
        if (self.headers.get("Host") != HOST + ":8080" or
                "Authorization" in self.headers or "Proxy-Authorization" in self.headers):
            return self.send_error(400)
        requested = self.headers.get("Range", "")
        self.server.requests.append((self.path, requested, self.tunnel))
        if self.path in ("/folder/start", "/folder/signed"):
            self.send_response(302)
            self.send_header("Location", "../redirect.bin" if self.path.endswith("/start") else ".." + SIGNED)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        data = SAMPLES.get(self.path)
        if data is None:
            return self.send_error(404)
        full = self.path == "/stream.bin"
        match = re.fullmatch(r"bytes=(\d+)-(\d+)", requested)
        if not full and not match:
            return self.send_error(400)
        start, end = (0, len(data) - 1) if full else map(int, match.groups())
        if not 0 <= start <= end < len(data):
            return self.send_error(416)
        if not full and end > 0:
            if self.headers.get("If-Range") != TAG:
                return self.send_error(412)
            self.server.ranges.append((start, end))
        self.send_response(200 if full else 206)
        if self.path == "/retry.bin" and end == 0:
            self.send_header("Connection", "close")  # Force a separate body handshake.
        self.send_header("Content-Length", str(end - start + 1))
        if not full:
            # A valid probe, followed by a wrong interval on the data request.
            first = start + 1 if self.path == "/wrong.bin" and end else start
            self.send_header("Content-Range", f"bytes {first}-{end}/{len(data)}")
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("ETag", TAG)
        self.end_headers()
        for i in range(start, end + 1, 65536):
            if end > 0:
                sleep(0.012)
            self.wfile.write(data[i:min(i + 65536, end + 1)])


@contextmanager
def endpoint(mode):
    with ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
        server.mode = mode
        server.contacted = threading.Event()
        server.rejected = threading.Event()
        server.auth_attempts = 0
        server.drop_replies = set()
        server.ranges = []
        server.requests = []
        threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True).start()
        try:
            yield server
        finally:
            server.shutdown()


def private(data):
    for marker in ("proxy-test-secret", "proxy-test-user"):
        assert marker.encode() not in data and marker.encode("utf-16le") not in data, "Proxy credential leak"


def cli(*args, settings=None, ok=True):
    payload = b""
    if settings is not None:
        args += ("--socks5-stdin",)
        payload = (json.dumps(settings, ensure_ascii=False) + "\n").encode()
    p = subprocess.run([EXE, *args], input=payload, capture_output=True, env=env, timeout=12)
    private(p.stdout + p.stderr)
    assert p.stdout and (p.returncode == 0) == ok, (args, p.returncode, p.stderr)
    result = json.loads(p.stdout)
    assert result["ok"] == ok, (args, result)
    return result


def wait(job, state, progress=False):
    deadline = monotonic() + 20
    while True:
        task = next(t for t in cli("list")["tasks"] if t["id"] == job)
        assert task["proxy"] == "socks5", task
        if task["state"] == state and (not progress or task["done"] > 0):
            return task
        assert monotonic() < deadline and task["state"] not in ("failed", "completed", "canceled"), task
        sleep(0.06)


def drain():
    # The CLI persists a pause before the coordinator flushes the partial file.
    # Some Windows runtimes hide a delete-on-close lock while it is still held.
    sleep(1.3)
    deadline = monotonic() + 12
    while (queue / "worker.lock").exists():
        assert monotonic() < deadline, "Worker still active"
        sleep(0.06)


def storage(job, cleared=False):
    for path in queue.glob("*"):
        if path.is_file() and path.name != "worker.lock":
            private(path.read_bytes())
    with closing(sqlite3.connect(queue / "queue.db")) as db:
        secret, = db.execute("SELECT secret FROM jobs WHERE id=?", (job,)).fetchone()
    assert secret.startswith("socks5:") and (secret == "socks5:") == cleared


def completed(job, data, resumable=True):
    task = wait(job, "completed")
    assert task["done"] == task["size"] == len(data) and task["resumable"] == resumable, task
    assert Path(task["path"]).read_bytes() == data
    assert "ZoneId=3" in Path(task["path"] + ":Zone.Identifier").read_text()
    return task


def check_tls():
    # A local server certificate valid for HOST but absent from all trust stores.
    try:
        from cryptography import x509
        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import rsa
    except ImportError:
        print("SKIP  untrusted TLS certificate (optional cryptography unavailable)", flush=True)
        return
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, HOST)])
    now = datetime.now(timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
            .public_key(key.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - timedelta(days=1)).not_valid_after(now + timedelta(days=1))
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(HOST)]), critical=False)
            .sign(key, hashes.SHA256()))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    with tempfile.TemporaryDirectory(dir=queue.parent) as temp:
        pem = Path(temp) / "fixture.pem"
        pem.write_bytes(cert.public_bytes(serialization.Encoding.PEM) +
                        key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                          serialization.NoEncryption()))
        context.load_cert_chain(pem)
    with endpoint("tls") as server:
        server.context = context
        server.http_sent = threading.Event()
        guest = dict(host="127.0.0.1", port=server.server_port)
        job = cli("add", f"https://{HOST}:8080/untrusted.bin", settings=guest)["id"]
        task = wait(job, "failed")
        assert server.contacted.is_set() and not server.http_sent.is_set()
        assert "TLS verification failed" in task["error"] and not Path(task["path"]).exists(), task
        cli("cancel", job)
    print("OK  untrusted TLS certificate rejected over SOCKS5", flush=True)


def check_handshake_retries(url, target, proxy, direct):
    with endpoint("auth") as flaky:
        # Disconnect once at probe time and once at transfer time. Both
        # operations must recover using the same authenticated proxy.
        flaky.drop_replies = {1, 3}
        settings = dict(proxy, port=flaky.server_port)
        job = cli("add", url + "/retry.bin", settings=settings)["id"]
        task = completed(job, SAMPLES["/retry.bin"])
        assert flaky.auth_attempts == 4 and task["backoffs"] == 1, task
    with endpoint("auth") as offline:
        offline.drop_replies = set(range(1, 10))
        job = cli("add", target, settings=dict(proxy, port=offline.server_port))["id"]
        task = wait(job, "failed")
        assert task["error"] == "SOCKS5 connection failed", task
        assert offline.auth_attempts == 4, offline.auth_attempts
        assert not direct.contacted.is_set() and not Path(task["path"]).exists()
        cli("cancel", job)
    print("OK  transient proxy handshake recovery and bounded failure without direct fallback", flush=True)


def check(auth, anonymous, direct):
    url = f"http://{HOST}:8080"
    proxy = dict(host="127.0.0.1", port=auth.server_port, username=USER, password=PASS)
    for bad in ({"host": ""}, {"host": "127.0.0.1:1080"}, {"port": 0}, {"port": 65536}, {"port": "1080"},
                {"username": ""}, {"password": ""}, {"password": "密" * 86}, {"password": PASS + "\0"}):
        cli("add", url + "/invalid", settings={**proxy, **bad}, ok=False)
    assert cli("list")["tasks"] == []
    print("OK  invalid SOCKS5 settings rejected before queueing", flush=True)

    target = f"http://127.0.0.1:{direct.server_port}/refused.bin"
    refused = cli("add", target, settings=dict(proxy, password=PASS + "-wrong"))["id"]
    task = wait(refused, "failed")
    assert task["error"] == "SOCKS5 authentication failed" and not Path(task["path"]).exists()
    assert auth.auth_attempts == 1, auth.auth_attempts
    assert auth.rejected.is_set() and not direct.contacted.is_set()
    cli("cancel", refused)
    wait(refused, "canceled")
    print("OK  refused credentials do not fall back to direct", flush=True)
    check_handshake_retries(url, target, proxy, direct)

    guest = dict(host="127.0.0.1", port=anonymous.server_port, username="", password="")
    small = cli("add", url + "/anonymous.bin", settings=guest)["id"]
    completed(small, SAMPLES["/anonymous.bin"])
    assert anonymous.contacted.is_set() and anonymous.ranges
    # Exactly one probe and one body on a single lane with persistent HTTP/1.1.
    tunnels = {conn for _, _, conn in anonymous.requests}
    assert len(anonymous.requests) == 2 and len(tunnels) == 1, (len(anonymous.requests), len(tunnels))
    print("OK  anonymous SOCKS5, remote DNS, two requests on one TCP tunnel", flush=True)

    redirected = cli("add", url + "/folder/start", settings=guest)["id"]
    task = completed(redirected, SAMPLES["/redirect.bin"])
    assert task["name"] == "redirect.bin", task
    assert [(p, r) for p, r, _ in anonymous.requests[2:]] == [
        ("/folder/start", "bytes=0-0"), ("/redirect.bin", "bytes=0-0"), ("/redirect.bin", "bytes=0-70016")]
    signed = cli("add", url + "/folder/signed", "--name", "signed.bin", settings=guest)["id"]
    completed(signed, SAMPLES[SIGNED])
    assert [(p, r) for p, r, _ in anonymous.requests[5:]] == [
        ("/folder/signed", "bytes=0-0"), (SIGNED, "bytes=0-0"), (SIGNED, "bytes=0-70016")]
    stream = cli("add", url + "/stream.bin", settings=guest)["id"]
    task = completed(stream, SAMPLES["/stream.bin"], resumable=False)
    assert task["segments"] == 1 and task["peak"] == 1, task
    assert [r for p, r, _ in anonymous.requests if p == "/stream.bin"] == ["bytes=0-0", ""]
    bad = cli("add", url + "/wrong.bin", settings=guest)["id"]
    task = wait(bad, "failed")
    assert "Mismatched HTTP range" in task["error"] and not Path(task["path"]).exists(), task
    cli("cancel", bad)
    print("OK  relative 302, ignored Range fallback and mismatched Content-Range rejection", flush=True)
    check_tls()

    job = cli("add", url + "/ranges.bin", "--limit", "512", "--segments", "4",
              "--sha256", sha256(DATA).hexdigest(), settings=proxy)["id"]
    wait(job, "running", progress=True)
    cli("pause", job)
    drain()  # Resume in a fresh worker, with no credentials supplied a second time.
    paused = wait(job, "paused")
    assert 0 < paused["done"] < len(DATA) and paused["peak"] == 1, paused
    storage(job)
    storage(small, cleared=True)
    storage(refused, cleared=True)
    auth.ranges.clear()
    auth.contacted.clear()
    cli("limit", job, "0")
    cli("resume", job)
    task = completed(job, DATA)
    assert auth.contacted.is_set() and task["peak"] > 1 and len(auth.ranges) >= 2, task
    # The 512 KiB/s cap restricted the original transfer to one contiguous prefix.
    assert min(start for start, _ in auth.ranges) == paused["done"], (paused, auth.ranges)
    assert not direct.contacted.is_set()
    drain()
    storage(job, cleared=True)
    print("OK  authenticated SOCKS5, credential privacy, multi-range resume, SHA-256 and ZoneId", flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="dldm-proxy-", dir=EXE.parent) as temp:
        queue = Path(temp) / "DLDM"
        env = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
        env.update(DLDM_HOME=temp, DLDM_DOWNLOADS=temp, NO_PROXY="127.0.0.1,localhost")
        with endpoint("auth") as auth, endpoint("anonymous") as anonymous, endpoint("direct") as direct:
            try:
                check(auth, anonymous, direct)
            finally:
                try:
                    for row in cli("list")["tasks"]:
                        if row["state"] not in ("completed", "canceled"):
                            cli("cancel", row["id"])
                finally:
                    drain()
