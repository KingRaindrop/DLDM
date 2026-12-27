"""DPAPI compatibility and a real native-message handoff in a disposable queue.

Requires pywin32. No browser registration or external traffic is needed.
"""
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
from uuid import uuid4

import win32crypt

import proxy


ORIGIN = "chrome-extension://joklcacfcndbkoimedhlknndiochioog/"


def message(action, job, **kwargs):
    body = json.dumps(dict(action=action, id=job, **kwargs)).encode()
    process = subprocess.run([proxy.EXE, ORIGIN], env=proxy.env, timeout=10,
                             input=struct.pack("<I", len(body)) + body,
                             capture_output=True, check=True)
    proxy.private(process.stdout + process.stderr)
    assert struct.unpack("<I", process.stdout[:4])[0] == len(process.stdout) - 4
    return json.loads(process.stdout[4:])


def protect(data):
    return win32crypt.CryptProtectData(json.dumps(data, ensure_ascii=False).encode(),
                                       "DLDM", b"DLDM.DownloadDefaults.v1\0", None, None, 1)


def check(root):
    downloads = root / "downloads"
    downloads.mkdir()
    proxy.queue = root / "DLDM"
    proxy.queue.mkdir()
    proxy.env = {k: v for k, v in os.environ.items() if not k.lower().endswith("_proxy")}
    proxy.env.update(DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root), NO_PROXY="127.0.0.1")
    saved = proxy.queue / "downloads.dat"
    with proxy.endpoint("auth") as auth, proxy.endpoint("direct") as direct:
        settings = dict(version=1, directory=str(downloads), segments=16,
                        proxy=dict(host="127.0.0.1", port=auth.server_port,
                                   username=proxy.USER, password=proxy.PASS))
        # No malformed or unreadable defaults can initiate even a system-route probe.
        for malformed in [b"invalid", b"", b"x" * 16385, protect(dict(settings, segments=17)),
                          protect(dict(settings, proxy={})), protect(dict(settings, proxy=""))]:
            saved.write_bytes(malformed)
            result = message("prepare", str(uuid4()), manual=True,
                             url=f"http://127.0.0.1:{direct.server_port}/a.bin")
            assert result["ok"] is False and not direct.contacted.is_set(), result
        assert not auth.contacted.is_set()
        job = str(uuid4())
        payload = proxy.SAMPLES["/anonymous.bin"]
        saved.write_bytes(protect(settings))
        result = message("prepare", job, manual=False, filename="test.bin",
                         url=f"http://{proxy.HOST}:8080/anonymous.bin", size=len(payload),
                         mime="application/octet-stream")
        assert result["ok"] and result["state"] == "ready" and auth.contacted.is_set(), result
        proxy.storage(job)
        # The transaction has captured its own proxy and folder already.
        saved.write_bytes(protect(dict(settings, proxy=None, segments=1, directory="")))
        try:
            assert message("commit", job)["ok"]
            task = proxy.completed(job, payload)
            assert task["requested"] == 16 and Path(task["path"]).parent == downloads, task
            assert auth.auth_attempts >= 2 and not direct.contacted.is_set()
        finally:
            proxy.drain()
        proxy.storage(job, cleared=True)
    print("OK  DPAPI defaults, browser probe, SOCKS5 handoff, fail-closed settings, no credential leaks")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="dldm-defaults-", dir=proxy.EXE.parent) as temp:
        check(Path(temp))
