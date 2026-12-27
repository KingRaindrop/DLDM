"""Isolated view, Windows path reservation and private stdin regressions."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time

import history as h


def recovery():
    # Keep one view alive across the lock transition. A new process or a
    # forced request masks the stale same-connection data_version problem.
    with tempfile.TemporaryDirectory(dir=h.EXE.parent) as tmp:
        env = dict(os.environ, DLDM_HOME=tmp, DLDM_DOWNLOADS=tmp)
        assert h.cli(env, "list")["tasks"] == []
        home = Path(tmp) / "DLDM"
        with closing(sqlite3.connect(home / "queue.db")) as db, h.view(env) as child:
            db.execute(h.INSERT, h.task(1, "running", 123456))
            db.commit()
            with (home / "worker.lock").open("wb"):
                assert h.request(child, force=True)[0]["counts"] == [1, 1, 0, 0, 0]
                assert h.request(child)[0]["same"]
            result = h.request(child)[0]
            assert db.execute("SELECT state,speed FROM jobs").fetchone() == ("paused", 0)
            assert (home / "worker-crash.txt").exists()
            assert result["counts"] == [1, 0, 1, 0, 0] and result["speed"] == 0
            assert result["tasks"][0]["state"] == "paused"
            assert h.request(child)[0]["same"]
    print("PASS live view recovers an interrupted worker on the first poll")


def navigation():
    with h.queue() as (env, db), h.view(env) as child:
        current = []
        previous = None

        def verify(page, search=".zip", group="all"):
            nonlocal current, previous
            db.commit()
            response, _ = h.request(child, page=page, search=search, group=group)
            if not response.get("same"):
                previous = response
                if "tasks" in response:
                    current = response["tasks"]
                else:
                    delta = {t["id"]: t for t in response["updates"]}
                    current = [delta.get(t["id"], t) for t in current]
            where = {"all": "state!='ready'", "issues": "state IN ('canceled','failed')",
                     "active": "state IN ('queued','probing','running')"}[group]
            rows = db.execute(f"SELECT id,path,host,state FROM jobs WHERE {where} ORDER BY rowid DESC")
            expected = [(id_, s) for id_, p, host, s in rows
                        if search in p.rsplit('\\', 1)[-1].lower() or search in host.lower()]
            n = min(page, max(0, (len(expected)-1)//50))
            assert previous["matched"] == len(expected) and previous["page"] == n, previous
            assert [(t["id"], t["state"]) for t in current] == expected[n*50:(n+1)*50], (page, group, search)

        verify(0)
        states = ("failed", "queued", "probing", "running", "canceled", "ready", "paused")
        def add(begin, end):
            db.executemany(h.INSERT, (h.task(i, states[i % 7], name=f"{i}.{'ZIP' if i%3 else 'iso'}")
                                      for i in range(begin, end)))
        add(0, 1800)
        for group in ("all", "active", "issues"):
            for term in ("", ".zip"):
                for page in (0, 1, 2, 3, 2, 1, 0, 999, 4, 5, 4):
                    verify(page, term, group)
        verify(9)
        for a, b in ((1800, 1801), (1801, 1803), (1803, 1903), (1903, 2201)):
            add(a, b)
            for page in (9, 0, 1, 10, 11, 999):
                verify(page)
        # An older ready row becomes visible while a new row also arrives.
        db.execute("UPDATE jobs SET state='queued' WHERE id=?", (h.task_id(5),))
        db.execute(h.INSERT, h.task(2201))
        verify(0)
        verify(999)
        db.execute("UPDATE jobs SET path='renamed.bin' WHERE id=?", (h.task_id(2201),))
        db.execute("DELETE FROM jobs WHERE id=?", (h.task_id(2),))
        verify(999)
        verify(0, "rare.host")
        db.execute(h.INSERT, h.task(2202, host="Rare.Host"))
        verify(0, "rare.host")
        db.execute(h.INSERT, h.task(2203, name="unrelated.iso"))
        verify(0, "rare.host")
        verify(0, "rare.host", "active")
        db.execute("UPDATE jobs SET state='queued' WHERE id=?", (h.task_id(2202),))
        verify(0, "rare.host", "active")
    print("PASS adjacent pages, append, old hidden rows, mutations and zero-match searches")


def compact_anchors():
    with h.queue() as (env, db), h.view(env) as child:
        # Cross the bounded bookmark table in both growth directions.
        n = 50*2048
        db.executemany(h.INSERT, (h.task(i) for i in range(n)))
        for extra in (0, 49, 1, 51, 200):
            db.executemany(h.INSERT, (h.task(i) for i in range(n, n+extra)))
            db.commit()
            n += extra
            for page in (0, 1, 2047, 2048, 4000, 14, 0):
                data, _ = h.request(child, page=page, search=".zip")
                assert data["matched"] == n
                start = n - min(page, (n-1)//50) * 50
                assert [t["id"] for t in data["tasks"]] == [h.task_id(i) for i in range(start-1, max(-1,start-51),-1)]
    print("PASS 102,701 results and bounded bookmark compaction")


def stdin_and_names():
    with h.queue() as (env, db):
        # history.queue holds the worker lock. These URLs never leave the machine.
        root = Path(env["DLDM_HOME"])
        token = b"review-secret"
        url = b"http://127.0.0.1:1/safe.zip?sig=" + token
        proxy = b'{"host":"127.0.0.1","port":1,"username":"local","password":"review-secret"}'

        def send(name, data, socks=False, ok=True):
            args = [h.EXE, "add", "--url-stdin", "--name", name]
            if socks:
                args.append("--socks5-stdin")
            p = subprocess.run(args, input=data, capture_output=True, env=env, timeout=10)
            assert token not in p.stdout + p.stderr
            assert (p.returncode == 0) == ok and json.loads(p.stdout)["ok"] == ok, p.stdout
            if ok:
                assert b'HTTP is unencrypted' in p.stderr
        send("test.zip", url + b"\n")
        send("TEST.zip", url + b"\r\n" + proxy + b"\n", socks=True)
        send("École.zip", url + b"\n")
        send("école.zip", url + b"\n")
        send("bad.zip", b"", ok=False)
        send("bad.zip", b"https://test.invalid/\x00a\n", ok=False)
        send("bad.zip", url + b"\n", socks=True, ok=False)
        send("a"*205, url + b"\n", ok=False)
        rows = db.execute("SELECT path,secret,state FROM jobs ORDER BY rowid").fetchall()
        assert len(rows)==4 and all(state=="queued" for _,_,state in rows)
        assert all(token.decode() not in secret for _, secret, _ in rows)
        assert rows[1][1].startswith("socks5:") and not rows[0][1].startswith("socks5:")
        (root / "École.zip").write_bytes(b"sample")
        sensitive = not (root / "école.zip").exists()
        assert [Path(p).name for p,_,_ in rows] == [
            "test.zip", "TEST.zip" if sensitive else "TEST (1).zip",
            "École.zip", "école.zip" if sensitive else "école (1).zip"]
        time.sleep(.5)  # detached workers must observe the fixture lock before cleanup
    print("PASS private add, optional proxy, invalid input, ASCII and Unicode case collisions")


if __name__ == "__main__":
    assert __debug__
    recovery()
    navigation()
    compact_anchors()
    stdin_and_names()
