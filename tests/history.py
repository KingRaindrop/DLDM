"""Offline history tests. Run without arguments for regression tests.

--baseline works on old builds. --benchmark compares both paths on the same
synthetic queue. Wall times include stdout and Python JSON decoding, exclude
fixture writes and rendering. First view includes process launch, excludes EOF.
"""
import argparse
from contextlib import closing, contextmanager
import ctypes
import json
import os
from pathlib import Path
import sqlite3
from statistics import mean, median
import subprocess
import tempfile
import threading
import time


EXE = Path(__file__).resolve().parents[1] / "build" / "dldm.exe"
INSERT = """INSERT INTO jobs(id, secret, path, host, state, done, speed, size, requested)
            VALUES (?, '', ?, ?, ?, ?, ?, 10485760, 8)"""


def task_id(i):
    return f"00000000-0000-4000-8000-{i:012d}"


def task(i, state="completed", speed=0, name=None, host="cdn.example.invalid"):
    # No actual files or URLs. The fixed prefix also permits checking
    # that a directory name does not match a filename search.
    path = "C:\\History\\" + (name or f"档案-{i:05d}.zip")
    done = 10485760 if state == "completed" else 1048576
    return task_id(i), path, host, state, done, speed


def decode(raw):
    result = json.loads(raw)
    assert result["ok"], result
    return result, len(raw)


def cli(env, cmd):
    with subprocess.Popen([EXE, cmd], env=env, stdout=subprocess.PIPE) as child:
        raw = child.communicate(timeout=30)[0]
        assert child.returncode == 0
        if cmd == "resume-all":
            # Hold the fixture lock until the detached worker has observed it.
            # Otherwise the worker can create a fresh DB during temp cleanup.
            try:
                import psutil
            except ImportError:
                time.sleep(1)
            else:
                workers = [p for p in psutil.process_iter(["ppid", "name"])
                           if p.info["ppid"] == child.pid and
                           (p.info["name"] or "").lower() == "dldm.exe"]
                _, alive = psutil.wait_procs(workers, timeout=5)
                assert not alive, "worker failed to honor the fixture lock"
        return decode(raw)[0]


@contextmanager
def queue():
    with tempfile.TemporaryDirectory(prefix="history-", dir=EXE.parent) as tmp:
        env = dict(os.environ, DLDM_HOME=tmp, DLDM_DOWNLOADS=tmp)
        initial = cli(env, "list")
        assert initial["tasks"] == []
        home = Path(tmp) / "DLDM"
        assert (home / "queue.db").is_file()
        # Prevent a worker spawned by resume-all from processing test data.
        with (home / "worker.lock").open("wb"), closing(sqlite3.connect(home / "queue.db")) as db:
            yield env, db


@contextmanager
def view(env):
    with subprocess.Popen([EXE, "view"], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as child:
        # A buffering regression must fail instead of blocking readline forever.
        watchdog = threading.Timer(120, child.kill)
        watchdog.daemon = True
        watchdog.start()
        try:
            yield child
            child.stdin.close()
            status = child.wait(timeout=5)
            assert status == 0, status
        finally:
            watchdog.cancel()
            if child.poll() is None:
                child.kill()


def request(child, group="all", page=0, search="", focus="", force=False):
    params = dict(group=group, page=page, search=search, focus=focus, force=force)
    child.stdin.write(json.dumps(params, ensure_ascii=False).encode() + b"\n")
    child.stdin.flush()
    raw = child.stdout.readline()
    assert raw, f"view stopped unexpectedly (status {child.poll()})"
    return decode(raw)


def check_history():
    with queue() as (env, db), view(env) as child:
        def read(**params):
            return request(child, **params)[0]

        def update(sql, *values):
            db.execute(sql, values)
            db.commit()

        empty = read()
        assert empty["tasks"] == [] and empty["counts"] == [0] * 5
        assert empty["matched"] == empty["page"] == empty["speed"] == 0
        assert read() == {"ok": True, "same": True}

        # Two running jobs on opposite ends of the queue. One hidden job is
        # newest, so even a single leaking ready row would displace the page.
        db.executemany(INSERT, [
            task(0, "running", 512), task(1, name="云端100%_测试.ZIP", host="mirror.example.invalid"),
            task(2, name="云端100%X测试.zip"), *(task(i) for i in range(3, 102)),
            task(102, "failed"), task(103, "canceled"), task(104, "paused"),
            task(105, "queued"), task(106, "probing"), task(107, "running", 1024),
            task(108, "ready"),
        ])
        db.commit()
        full = cli(env, "list")
        rows = full["tasks"]
        assert [r["id"] for r in rows] == [task_id(i) for i in reversed(range(108))]
        first = read()
        assert first["tasks"] == rows[:50] and first["focus"] is None
        for field in ("chrome", "edge", "directory"):
            assert first[field] == full[field]
        assert read() == {"ok": True, "same": True}
        assert read(force=True)["tasks"] == rows[:50]
        assert read(page=1)["tasks"] == rows[50:100]
        end = read(page=99)
        assert end["tasks"] == rows[100:] and end["page"] == 2
        for page in (0, 2, 1, 0):
            data = read(search=".zip", page=page)
            assert data["tasks"] == rows[page * 50:(page + 1) * 50]

        for group, count, states in [
            ("active", 4, ("running", "probing", "queued")),
            ("paused", 1, ("paused",)), ("done", 101, ("completed",)),
            ("issues", 2, ("failed", "canceled")),
        ]:
            data = read(group=group)
            assert data["counts"] == [108, 4, 1, 101, 2] and data["speed"] == 1536
            assert data["matched"] == count
            assert data["tasks"] == [r for r in rows if r["state"] in states][:50]

        for query, indices in [("云端", [2, 1]), ("%_", [1]), ("MiRRoR", [1]),
                               ("测试.zip", [2, 1]), ("History", [])]:
            data = read(search=query)
            assert data["matched"] == len(indices), query
            assert [r["id"] for r in data["tasks"]] == [task_id(i) for i in indices], query
        assert read(group="active", search="云端")["matched"] == 0
        assert read(focus=task_id(108))["focus"] is None
        assert read(focus=task_id(0))["focus"] == rows[-1]

        update("UPDATE jobs SET done=done+1 WHERE id=?", task_id(0))
        data = read(focus=task_id(0))
        assert data["updates"] == [] and "tasks" not in data
        assert data["focus"]["done"] == rows[-1]["done"] + 1
        assert read(focus=task_id(0))["same"]
        read()
        update("UPDATE jobs SET speed=256 WHERE id=?", task_id(0))
        data = read()
        assert data["speed"] == 1280 and data["updates"] == []
        update("UPDATE jobs SET done=done+1 WHERE id=?", task_id(107))
        data = read()
        assert data["updates"] == [dict(rows[0], done=rows[0]["done"] + 1)]
        assert "tasks" not in data and read()["same"]
        update("INSERT INTO transfer_stats(id,target,active) VALUES (?,4,3)", task_id(107))
        changed, = read()["updates"]
        assert changed["id"] == task_id(107) and changed["active"] == 3
        assert changed["target"] == 4

        # The same query must refresh its membership and totals after a
        # different connection changes a state or inserts another download.
        assert read(group="active")["matched"] == 4
        update("UPDATE jobs SET state='paused',speed=0 WHERE id=?", task_id(107))
        data = read(group="active")
        assert data["counts"] == [108, 3, 2, 101, 2] and data["matched"] == 3
        assert [r["id"] for r in data["tasks"]] == [task_id(i) for i in (106, 105, 0)]
        update(INSERT, *task(109, "queued"))
        data = read(group="active")
        assert data["tasks"][0]["id"] == task_id(109) and data["matched"] == 4
        paused = cli(env, "pause-all")
        assert paused["changed"] == 4
        data = read(group="active")
        assert data["counts"] == [109, 0, 6, 101, 2] and data["speed"] == 0
        assert data["tasks"] == []
        resumed = cli(env, "resume-all")
        assert resumed["changed"] == 6
        data = read(group="active")
        assert data["counts"] == [109, 6, 0, 101, 2]
        assert len(data["tasks"]) == 6 and all(r["state"] == "queued" for r in data["tasks"])
        assert read(group="active")["same"]
    print("History view and bulk actions passed")


def check_search_fields():
    # Exercise both sides of the UTF-8 scratch-buffer boundary. Directory
    # names are not searchable and matching must not cross into a host.
    with queue() as (env, db), view(env) as child:
        names = ["A" * n + "É.ZIP" for n in (249, 250, 251)]
        assert [len(s.encode()) for s in names] == [255, 256, 257]
        db.executemany(INSERT, [
            *(task(i, name=name) for i, name in enumerate(names)),
            task(3, name="MiXeD.TXT", host="CDN.Example.COM"),
            task(4, name="资料😀Ω.TxT", host="MÜNCHEN.example"),
            task(5, name="subFolder/nested.DAT"),
            task(6, name="ABC" * 90 + "tail"),
        ])
        db.commit()
        for search, indices in [
            ("aÉ.zip", [2, 1, 0]), ("é.ZIP", [2, 1, 0]), ("😀ω.txt", [4]),
            ("mixed.txt", [3]), ("münchen", [4]), ("CDN.example.COM", [3]),
            ("subfolder", []), ("nested.dat", [5]), ("txtcdn", []),
            ("abctail", [6]), ("a" * 251 + "é.zip", [2]),
        ]:
            data, _ = request(child, search=search)
            assert [r["id"] for r in data["tasks"]] == [task_id(i) for i in indices], search
            assert data["matched"] == len(indices)
        print("OK  filename and host search across ASCII, Unicode and long fields")


def check_seek():
    with queue() as (env, db), view(env) as child:
        # Interleaved states and sparse matches exercise every UNION branch.
        states = ("running", "paused", "failed", "queued", "canceled", "probing", "completed")
        db.executemany(INSERT, (task(i, states[i % 7], name=f"{i}.{'pdf' if i % 3 else 'zip'}")
                                for i in range(1234)))
        db.commit()
        for group, allowed in (("active", {"running", "queued", "probing"}),
                               ("issues", {"failed", "canceled"}), ("done", {"completed"})):
            for search in ("", ".zip"):
                ids = [task_id(i) for i in reversed(range(1234))
                       if states[i % 7] in allowed and (not search or not i % 3)]
                last = (len(ids) - 1) // 50
                for index in dict.fromkeys([0, last, 1, 999, 2]):
                    data, _ = request(child, group=group, page=index, search=search)
                    start = min(index, last) * 50
                    assert data["matched"] == len(ids)
                    assert [row["id"] for row in data["tasks"]] == ids[start:start + 50]
    print("Reverse page order and sparse search navigation passed")


def check_migration():
    # Recreate a pre-index queue by copying only the old jobs table definition.
    # Its first view must count existing rows and track changes thereafter.
    with queue() as (env, db):
        schema = db.execute("SELECT sql FROM sqlite_master WHERE name='jobs'").fetchone()[0]
        root = Path(env["DLDM_HOME"]) / "legacy"
        home = root / "DLDM"
        home.mkdir(parents=True)
        legacy_env = dict(env, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
        with closing(sqlite3.connect(home / "queue.db")) as old:
            old.execute(schema)
            old.executemany(INSERT, (task(i) for i in range(51)))
            old.execute(INSERT, task(51, "ready"))
            old.commit()
            with view(legacy_env) as child:
                params = dict(group="done", page=1, search=".ZIP")
                page, _ = request(child, **params)
                assert page["counts"] == [51, 0, 0, 51, 0] and page["matched"] == 51
                assert page["page"] == 1 and [r["id"] for r in page["tasks"]] == [task_id(0)]
                # Keeping the same state and total but changing a filename
                # invalidates the search and removes the entire final page.
                old.execute("UPDATE jobs SET path=? WHERE id=?", (r"C:\History\name.iso", task_id(0)))
                old.commit()
                page, _ = request(child, **params)
                assert page["counts"][0] == 51 and page["matched"] == 50
                assert page["page"] == 0 and len(page["tasks"]) == 50
                old.execute("DELETE FROM jobs WHERE id=?", (task_id(0),))
                old.commit()
                data, _ = request(child, **params)
                assert data["counts"] == [50, 0, 0, 50, 0] and data["updates"] == []
    print("Existing queue migration and last-page fallback passed")


def measure(label, count, operation):
    durations, sizes = zip(*(operation() for _ in range(count)))
    print(f"{label:16s} {count:3d} samples  median {median(durations):9.3f} ms"
          f"  {median(sizes):10.0f} bytes/reply  {sum(sizes):11d} bytes total", flush=True)


def usage(child):
    """Win32 child CPU (kernel + user ms) and peak working set (MiB).

    CPython keeps the process handle open after wait(), so this also covers
    short-lived list processes without polling. No Python memory is included.
    """
    class Counters(ctypes.Structure):
        _fields_ = [("size", ctypes.c_ulong), ("faults", ctypes.c_ulong),
                    ("peak", ctypes.c_size_t), ("remaining", ctypes.c_size_t * 7)]

    mem = Counters()
    mem.size = ctypes.sizeof(mem)
    times = (ctypes.c_ulonglong * 4)()
    handle = ctypes.c_void_p(int(child._handle))
    api = ctypes.windll.kernel32
    if not api.K32GetProcessMemoryInfo(handle, ctypes.byref(mem), mem.size):
        raise ctypes.WinError()
    if not api.GetProcessTimes(handle, *(ctypes.byref(times, 8 * i) for i in range(4))):
        raise ctypes.WinError()
    return (times[2] + times[3]) / 10000, mem.peak / 1048576


def check_streaming_list():
    with queue() as (env, db):
        with subprocess.Popen([EXE, "list"], env=env, stdout=subprocess.DEVNULL) as empty:
            assert empty.wait(timeout=30) == 0
            baseline = usage(empty)[1]

        # Escaping controls makes a >15 MiB JSON result from a small fixture.
        count = 4096
        error = "\t" * 640 + ' "路径"'
        db.executemany(INSERT, (task(i, "failed" if i % 17 else "ready") for i in range(count)))
        db.execute("UPDATE jobs SET error=?", (error,))
        db.commit()
        with subprocess.Popen([EXE, "list"], env=env, stdout=subprocess.PIPE) as child:
            watchdog = threading.Timer(30, child.kill)
            watchdog.daemon = True
            watchdog.start()
            try:
                prefix = child.stdout.read(1)
                assert prefix == b"{"
                # Stop draining stdout. The blocked writer must have released
                # its SQLite reader, and a newer insert cannot shift its cursor.
                db.execute(INSERT, task(count))
                db.commit()
                db.execute("PRAGMA busy_timeout=1000")
                busy, _, _ = db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
                assert not busy, "slow list consumer pinned a WAL snapshot"
                raw = prefix + child.communicate(timeout=30)[0]
                assert child.returncode == 0
                peak = usage(child)[1]
            finally:
                watchdog.cancel()
        assert raw.count(b"\n") == 1 and raw.endswith(b"\n")
        data, size = decode(raw)
        rows = data["tasks"]
        assert [r["id"] for r in rows] == [task_id(i) for i in reversed(range(count)) if i % 17]
        assert all(r["error"] == error for r in rows)
        # Allow SQLite's page cache and process startup variation, but not
        # another complete copy of the output in the child process.
        assert peak - baseline < size / 1048576, (baseline, peak, size)
    print(f"Streaming list and concurrent WAL checkpoint passed (peak {peak:.2f} MiB)")


def benchmark(size, count, list_only):
    with queue() as (env, db):
        db.executemany(INSERT, (task(i) for i in range(size)))
        db.executemany(INSERT, (task(i, "running", 102400) for i in range(size, size + 3)))
        db.commit()
        print(f"{size} completed, 3 running", flush=True)
        resources = []

        def full():
            start = time.perf_counter_ns()
            with subprocess.Popen([EXE, "list"], env=env, stdout=subprocess.PIPE) as child:
                result, length = decode(child.communicate(timeout=30)[0])
                elapsed = (time.perf_counter_ns() - start) / 1e6
                assert child.returncode == 0 and len(result["tasks"]) == size + 3
                resources.append(usage(child))
                return elapsed, length

        measure("list + launch", count, full)
        cpu, peaks = zip(*resources)
        print(f"  list mean CPU {mean(cpu):.3f} ms, median peak working set {median(peaks):.2f} MiB")
        if list_only:
            return

        def first():
            start = time.perf_counter_ns()
            with view(env) as child:
                data, length = request(child)
                elapsed = (time.perf_counter_ns() - start) / 1e6
                assert len(data["tasks"]) == 50 and data["matched"] == size + 3
                return elapsed, length

        measure("view + launch", count, first)
        with view(env) as child:
            request(child)
            latest = task_id(size + 2)

            def poll(change):
                if change:
                    db.execute("UPDATE jobs SET done=done+1 WHERE id=?", (latest,))
                    db.commit()
                start = time.perf_counter_ns()
                data, length = request(child)
                elapsed = (time.perf_counter_ns() - start) / 1e6
                if change:
                    assert "tasks" not in data and [r["id"] for r in data["updates"]] == [latest]
                else:
                    assert data == {"ok": True, "same": True}
                return elapsed, length

            # Aggregate CPU across many requests given Windows' coarse CPU clock.
            for label, change in [("view idle", False), ("view one row", True)]:
                n = max(1000, count)
                cpu, _ = usage(child)
                measure(label, n, lambda: poll(change))
                end, peak = usage(child)
                print(f"  mean child CPU ~{(end - cpu) / n:.4f} ms/request,"
                      f" peak working set so far {peak:.2f} MiB")

            def navigate(page, search="", force=False):
                start = time.perf_counter_ns()
                data, length = request(child, page=page, search=search, force=force)
                elapsed = (time.perf_counter_ns() - start) / 1e6
                assert data["matched"] == size + 3 and data["page"] == page
                assert data["tasks"][0]["id"] == task_id(size + 2 - 50 * page)
                return elapsed, length

            turns = iter(range(1, min(101, size // 50)))
            measure("page turn", 100, lambda: navigate(next(turns)))
            measure("fresh search", count, lambda: navigate(0, ".ZIP", force=True))
            turns = iter(range(1, min(101, size // 50)))
            measure("search page", 100, lambda: navigate(next(turns), ".ZIP"))
            print(f"  peak working set after browsing and search {usage(child)[1]:.2f} MiB")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--baseline", action="store_true", help="benchmark list only")
    mode.add_argument("--benchmark", action="store_true", help="compare list and view")
    parser.add_argument("--samples", type=int, default=5)
    args = parser.parse_args()
    if args.samples < 1:
        parser.error("--samples must be positive")
    if args.baseline or args.benchmark:
        for size in (10000, 50000):
            benchmark(size, args.samples, args.baseline)
    else:
        check_history()
        check_search_fields()
        check_streaming_list()
        check_seek()
        check_migration()
