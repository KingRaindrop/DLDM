"""Loopback regression for bounded request-target migration across 0.5.3 builds.

Use --legacy with an unmarked V2 executable and --marked with a V4 executable.
The current executable alone exercises WinHTTP tags and a high-cap downshift.
"""
import argparse
from contextlib import closing
from hashlib import sha256
from pathlib import Path
import sqlite3
import threading
import time

import rate_cost
from transfer_fourth import BODY, TARGET, fixture, target, until

MIB = 1024 * 1024
WINDOW = 4 * MIB


def migration(legacy, engine, scenario, count=0):
    ordinary = scenario == "ordinary"
    redirect = scenario == "redirect"
    path = "/folder/start" if redirect else "/plain.bin" if ordinary else TARGET
    with fixture(legacy, not redirect and not ordinary) as ctx:
        root, db, cli, saved, base, hits, response, switch, pause = ctx
        response["prefix"] = 6 * MIB
        pinned = scenario == "pinned"
        key, original = pause(path, pin=pinned)
        # Keep the genuine file, DPAPI state, source and ETag. Limit the
        # checkpoint to reproducible exact extents inside its first range.
        stop = WINDOW if scenario == "exact" else WINDOW + 1
        regions = [(i*4096, i*4096+2048) for i in range(count)] if count else [(0, stop)]
        assert original[0][0] == 0 and original[0][1] >= regions[-1][1], original
        positions = "v2:" + ",".join(f"{a}-{b}" for a, b in regions)
        total = sum(b-a for a, b in regions)
        with closing(sqlite3.connect(db)) as conn:
            conn.execute("UPDATE jobs SET positions=?,done=? WHERE id=?", (positions, total, key))
            conn.execute("DELETE FROM checkpoint_hashes WHERE id=?", (key,))
            if not pinned and scenario not in ("ordinary", "legacy"):
                conn.executemany("INSERT INTO checkpoint_hashes(id,first,stop,sha) VALUES(?,?,?,?)",
                                 [(key, a, b, sha256(BODY[a:b]).hexdigest()) for a, b in regions])
            if scenario == "digest":
                conn.execute("UPDATE checkpoint_hashes SET sha=? WHERE id=?", ("0"*64, key))
            conn.commit()

        def identity():
            with closing(sqlite3.connect(db)) as conn:
                return (conn.execute("SELECT done,positions,effective,secret,filekey FROM jobs WHERE id=?",
                                     (key,)).fetchone(),
                        conn.execute("SELECT first,stop,sha FROM checkpoint_hashes WHERE id=? ORDER BY first",
                                     (key,)).fetchall())

        before = identity()
        part = root / f".dldm-{key}.part"
        initial = part.read_bytes()
        dest = root / "result.bin"
        switch(engine)
        if scenario in ("tail", "pinned"):
            data = bytearray(BODY)
            data[regions[-1][1]-1] ^= 1
            response["data"] = bytes(data)
        elif scenario in ("pause", "cancel"):
            cli("limit", key, "16")
        elif scenario == "retry":
            response["throttle"] = {3: (503, 1)}
        if scenario == "relink":
            rejected = cli("relink", key, "--url-stdin", url=base + path + "?token=new", ok=False)
            assert "4 MiB" in rejected["error"] and len(hits) == 1, (rejected, hits)
            assert saved(key)[0] == "paused" and identity() == before and part.read_bytes() == initial
            assert not dest.exists()
        else:
            cli("resume", key)
            if scenario in ("pause", "cancel"):
                until(lambda: len(hits) >= 2)
                assert hits[1][2:] == (0, 16383), hits
                cli(scenario, key)
                if scenario == "cancel":
                    until(lambda: saved(key)[0] == "canceled" and not part.exists())
                    assert len(hits) == 2 and not dest.exists(), hits
                    print("OK cancel: limited window interrupted, partial cleaned", flush=True)
                    return
                until(lambda: saved(key)[0] == "paused")
                switch(engine)  # Wait for the paused worker to release the handle.
                assert identity() == before and part.read_bytes() == initial and not dest.exists()
                cli("limit", key, "0")
                cli("resume", key)
            until(lambda: saved(key)[0] in ("failed", "completed"), 30)
            state, done, _, error = saved(key)
            if scenario in ("tail", "pinned", "digest", "ordinary"):
                assert state == "failed" and not dest.exists(), (state, error, hits)
                assert identity() == before and part.read_bytes() == initial
                if ordinary:
                    assert "4 MiB" in error and len(hits) == 1, (error, hits)
                else:
                    assert "Saved data changed" in error, (error, hits)
            else:
                assert state == "completed" and done == len(BODY), (state, error, hits)
                assert dest.read_bytes() == BODY
            if not ordinary:
                payload = hits[2 if redirect else 1:]
                expected = [(x, min(x+WINDOW, b)) for a,b in regions for x in range(a,b,WINDOW)]
                if scenario == "digest":
                    # A bad local digest must fail before any payload GET.
                    expected = []
                if scenario == "retry":
                    assert payload[2][0]-payload[1][0] >= .95, payload
                    expected.insert(2, expected[1])
                actual = [(a, b+1) for _,_,a,b in payload]
                assert actual[:len(expected)] == expected, (actual, expected)
                if state == "failed":
                    assert actual == expected
                else:
                    assert all(b <= x or a >= y for a,b in actual[len(expected):]
                               for x,y in regions), actual
        print("OK", scenario, len(regions), "regions,", total, "saved bytes,", len(hits), "requests", flush=True)


def high_cap(engine):
    # A large direct download may have a large read in flight when the user
    # edits the rate. Ensure the new cap takes effect within the sample window,
    # pause and verify that the fresh worker resumes the exact remaining bytes.
    with fixture(engine) as ctx, rate_cost.ThreadingHTTPServer(("127.0.0.1", 0),
                                                               rate_cost.LocalSource) as server:
        root, _, cli, saved, _, _, _, switch, _ = ctx
        threading.Thread(target=server.serve_forever, args=(.04,), daemon=True).start()
        try:
            size = 192
            url = f"http://127.0.0.1:{server.server_port}/{size*MIB}/down.bin"
            key = cli("add", url, "--name", "down.bin", "--segments", "16", "--limit", "102400")["id"]
            until(lambda: saved(key)[1] > 0)
            cli("limit", key, "16")
            until(lambda: saved(key)[1] > 0 and saved(key)[0] == "running")
            time.sleep(1.25)
            state, mid, _, _ = saved(key)
            assert state == "running" and 0 < mid < size*MIB
            until(lambda: saved(key)[1] > mid, 6)
            assert saved(key)[1]-mid <= 128*1024, (mid, saved(key))
            cli("pause", key)
            switch(engine)
            state, done, pos, _ = saved(key)
            assert state == "paused" and done < size*MIB and pos.startswith("v2:"), saved(key)
            cli("limit", key, "0")
            cli("resume", key)
            until(lambda: saved(key)[0] in ("failed", "completed"), 35)
            assert saved(key)[0] == "completed", saved(key)
            with (root/"down.bin").open("rb") as fh:
                for _ in range(size):
                    assert fh.read(MIB) == rate_cost.BLOCK
                assert not fh.read(1)
            print("OK 100 MiB/s -> 16 KiB/s -> pause -> unlimited,", done, "saved, final bytes verified",
                  flush=True)
        finally:
            server.shutdown()


def validators(engine):
    # Both sides of the inline WinHTTP buffer boundary and a larger fallback.
    # A duplicate long or short tag must never be accepted or truncated.
    with fixture(engine) as (root, _, cli, saved, base, hits, response, switch, _):
        response["prefix"] = len(BODY)
        for i, (length, duplicate) in enumerate(((127, False), (128, False), (4096, False),
                                                  (127, True), (128, True))):
            tag = '"' + 'x'*(length-2) + '"'
            response.update(tag=tag, duplicate=duplicate, validators=[])
            output = root/f"tag-{i}.bin"
            key = cli("add", base + f"/tag-{i}", "--segments", "1", "--name", output.name)["id"]
            until(lambda: saved(key)[0] in ("completed", "failed"))
            state, _, _, error = saved(key)
            if duplicate:
                assert state == "failed" and "Duplicate" in error and len(hits) == 1, (error, hits)
                assert not output.exists()
            else:
                assert state == "completed" and output.read_bytes() == BODY, (state, error)
                assert response["validators"] == [None, tag], hits
            print("OK WinHTTP ETag", length, "characters, duplicate", duplicate, state, flush=True)
            switch(engine)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    parser = argparse.ArgumentParser()
    parser.add_argument("--engine", type=Path, default=Path(__file__).resolve().parents[1] / "build/dldm.exe")
    parser.add_argument("--legacy", type=Path, help="V2 with pre-migration redirect and SOCKS5 semantics")
    parser.add_argument("--marked", type=Path, help="V4 with the protected SOCKS5 target")
    args = parser.parse_args()
    print("Engine", args.engine, sha256(args.engine.read_bytes()).hexdigest(), flush=True)
    if args.legacy:
        print("Legacy", args.legacy, sha256(args.legacy.read_bytes()).hexdigest(), flush=True)
        for case in ("exact", "large", "tail", "pinned", "digest", "legacy", "ordinary",
                     "relink", "redirect", "retry", "pause", "cancel"):
            migration(args.legacy, args.engine, case)
        for n in (64, 65):
            migration(args.legacy, args.engine, "fragmented", n)
        for case in ("tail", "relink", "ordinary"):
            migration(args.legacy, args.engine, case, 65)
    if args.marked:
        print("Marked", args.marked, sha256(args.marked.read_bytes()).hexdigest(), flush=True)
        for first, second in ((args.marked, args.engine), (args.engine, args.marked)):
            target(first, second, case="long")
            target(first, second, lanes=4, case="current")
            target(first, second, path="/dir/%2e%2e/test", case="long")
            target(first, second, case="new-tag")
    validators(args.engine)
    high_cap(args.engine)
