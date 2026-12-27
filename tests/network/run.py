"""Build the WinHTTP layer and exercise it against a loopback-only fixture."""

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from contextlib import ExitStack
from email.utils import formatdate
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import time
from urllib.parse import unquote, urlsplit


class Files(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        uri = urlsplit(self.path)
        name = unquote(uri.path[1:])
        interval = self.headers.get("Range")
        data = b"abcdef"
        status = 200
        headers = {"Content-Type": "application/octet-stream", "ETag": '"v1"'}
        if (self.headers.get("Accept-Encoding") != "identity"
                or self.headers.get("Cookie") or self.headers.get("Authorization")):
            self.send_error(400, "Unexpected encoding or credentials")
            return
        if name == "文件" and uri.query != "q=%E4%B8%AD%E6%96%87":
            self.send_error(400, "Broken UTF-8 query")
            return
        if name == "move":
            status = 302
            headers.update({"Location": "/ok?x=a%2Bb+c%26d", "Set-Cookie": "foo=bar"})
        elif name == "folder/signed":
            status = 302
            headers["Location"] = "../x%2fy?sig=A%2fb%2b9+%20#ignored"
        elif name == "x/y" and self.path != "/x%2fy?sig=A%2fb%2b9+%20":
            self.send_error(403)
            return
        elif name in ("404", "429"):
            status = int(name)
        elif name in ("throttle", "two-delays", "bad-delay", "overflow-delay"):
            status = 503 if name == "overflow-delay" else 429
            headers["Retry-After"] = {
                "overflow-delay": "9223372036854775809", "bad-delay": "8sec"
            }.get(name, "12")
        elif name in ("date-future", "date-past", "date-huge", "date-invalid"):
            status = 503
            offset = {"date-future": 60, "date-past": -20, "date-huge": 300}.get(name, 0)
            headers["Retry-After"] = (formatdate(time.time() + offset, usegmt=True) if offset
                                      else "Wed, 31 Feb 2099 23:59:59 GMT")
        elif name == "busy" and self.headers.get("If-Range"):
            status = 503
            headers["Retry-After"] = "2"
        elif name == "empty":
            data = b""
            if interval:
                status = 416
                headers["Content-Range"] = "bytes */0"
        elif name == "html":
            headers["Content-Type"] = "Text/HTML; charset=utf-8"
        elif name == "chunked":
            headers["Transfer-Encoding"] = "chunked"
            data = b"3\r\nabc\r\n3\r\ndef\r\n0\r\n\r\n"
        elif interval and name not in ("plain", "unknown"):
            start, end = map(int, interval.removeprefix("bytes=").split("-"))
            is_probe = (start, end) == (0, 0)
            if not is_probe and self.headers.get("If-Range") != '"v1"':
                self.send_error(412, "Missing If-Range")
                return
            status = 206
            size = (1 << 32) + 6 if name == "large" else 6
            if name in ("stop", "extra"):
                size = 131072
                data = b"x" * size
            if name == "large" and not is_probe and start != 1 << 32:
                self.send_error(416, "Offset truncated")
                return
            data = data[start % (1 << 32):end % (1 << 32) + 1]
            headers["Content-Range"] = f"bytes {start}-{end}/{size}"
            if name == "name":
                headers["Content-Disposition"] = (
                    "attachment; filename=old.txt; filename*=UTF-8'zh'%E6%96%87%E4%BB%B6%20+.txt")
            elif name == "quoted-name":
                headers["Content-Disposition"] = 'attachment; filename="report; draft.bin"; size=6'
            elif name == "quoted-utf8":
                headers["Content-Disposition"] = (
                    "attachment; filename=\"old; name\"; filename*=UTF-8''report%3B%20final.bin")
            elif name == "weak":
                headers["ETag"] = 'W/"v1"'
            elif name == "notag":
                del headers["ETag"]
            elif name == "no-total":
                headers["Content-Range"] = "bytes 0-0/*"
            elif name == "compressed":
                headers["Content-Encoding"] = "gzip"
            elif name == "malformed":
                headers["Content-Range"] = "bytes 1-1/6"
            elif name == "overflow":
                headers["Content-Range"] = "bytes 0-0/9223372036854775808"
            elif not is_probe:
                if name == "extra":
                    headers["Transfer-Encoding"] = "chunked"
                    data = b"10000\r\n" + data + b"\r\n1\r\n!\r\n0\r\n\r\n"
                elif name == "wrong-tag":
                    headers["ETag"] = '"v2"'
                elif name == "wrong-size":
                    headers["Content-Range"] = f"bytes {start}-{end}/7"
                elif name == "wrong-span":
                    headers["Content-Range"] = "bytes 2-4/6"
                elif name == "ignored":
                    status = 200
                    del headers["Content-Range"]
                elif name == "stale":
                    status = 416
        elif name == "ok" and self.headers.get("If-Match") != '"v1"':
            self.send_error(412, "Missing If-Match")
            return

        self.send_response(status)
        if name == "duplicate":
            self.send_header("ETag", '"v2"')
        if name == "two-delays":
            self.send_header("Retry-After", "2")
        if name in ("serial", "parallel", "retire"):
            self.send_header("Set-Cookie", "must_not_return=1; Path=/")
        if name == "retire":
            self.send_header("Connection", "close")
        for field, value in headers.items():
            self.send_header(field, value)
        if name != "unknown" and "Transfer-Encoding" not in headers:
            self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        if name == "cut" and len(data) > 1:
            data = data[:1]
        self.wfile.write(data)


class Persistent(Files):
    """The same handler instance services every request on one TCP socket."""
    protocol_version = "HTTP/1.1"
    disable_nagle_algorithm = True

    def do_GET(self):
        path = urlsplit(self.path).path
        with self.server.lock:
            self.server.clients[path].append(self.connection)
        if path == "/parallel":
            # Force four simultaneous in-flight requests before sending responses.
            self.server.wave.wait(timeout=5)
        super().do_GET()


def run():
    here = Path(__file__).resolve().parent
    root = here.parents[1]
    source = root / "src" / "network"
    build = root / "build"
    with tempfile.TemporaryDirectory(prefix="dldm-http-") as temp:
        exe = Path(temp) / "test.exe"
        subprocess.run([
            os.environ.get("CXX", "g++"), "-std=c++17", "-Wall", "-Wextra", "-Wpedantic",
            "-DUNICODE", "-D_UNICODE", "-D_WIN32_WINNT=0x0A00", "-DNOMINMAX", "-static",
            "-DCURL_STATICLIB", "-I", build / "curl-8.24.0" / "include", "-I", source,
            source / "http.cpp", source / "socks.cpp", here / "cases.cpp",
            build / "curl-static" / "lib" / "libcurl.a", "-lwinhttp", "-lnormaliz",
            "-lbcrypt", "-lcrypt32", "-lsecur32", "-lws2_32", "-liphlpapi", "-o", exe,
        ], check=True)
        with ExitStack() as cleanup:
            def serve(handler):
                server = cleanup.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), handler))
                threading.Thread(target=server.serve_forever, daemon=True).start()
                cleanup.callback(server.shutdown)
                return server

            files, persistent = serve(Files), serve(Persistent)
            persistent.lock = threading.Lock()
            persistent.clients = {"/serial": [], "/parallel": [], "/retire": []}
            persistent.wave = threading.Barrier(4)
            urls = [f"http://127.0.0.1:{s.server_port}" for s in (files, persistent)]
            subprocess.run([exe, *urls], check=True, timeout=45)
            for path, expected in [("/serial", (17, 1)), ("/parallel", (12, 4)), ("/retire", (4, 4))]:
                sockets = persistent.clients[path]
                observed = len(sockets), len(set(sockets))
                print(f"HTTP/1.1 {path}: {observed[0]} requests, {observed[1]} TCP socket(s)")
                assert observed == expected, (path, observed, expected)


if __name__ == "__main__":
    run()
