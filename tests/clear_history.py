"""Run 'python -B tests/clear_history.py' against build/dldm.exe, offline."""
from contextlib import closing
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile

from history import EXE, queue, request, task_id, view


INSERT = """INSERT INTO jobs(id,secret,path,host,state,filekey,done,size,speed)
            VALUES(?,'',?,'example.invalid',?,?,?,4096,?)"""


def command(env, *args, ok=True):
    result = subprocess.run([EXE, *args], capture_output=True, env=env, timeout=30)
    response = json.loads(result.stdout)
    assert response["ok"] is ok and (result.returncode == 0) == ok, (args, response)
    return response


def job(root, i, state="completed", filekey=""):
    return (task_id(i), str(root / f"history-{i}.zip"), state, filekey,
            4096 if state == "completed" else 0, 1234 if state == "running" else 0)


def read(child, **kwargs):
    return request(child, **kwargs)[0]


def test_selected():
    with queue() as (env, db), view(env) as child:
        root = Path(env["DLDM_DOWNLOADS"])
        # A completed job may still have its original file identity. A failed
        # or canceled job must keep its record until no partial needs handling.
        states = [
            ("completed", "published"), ("failed", ""), ("canceled", ""),
            ("running", "live"), ("queued", ""), ("probing", ""),
            ("paused", ""), ("failed", "partial"), ("canceled", "partial"),
            ("ready", ""), ("completed", ""),
        ]
        db.executemany(INSERT, (job(root, i, *state) for i, state in enumerate(states)))
        db.execute("INSERT INTO transfer_stats(id,requests) SELECT id,7 FROM jobs")
        db.commit()

        files = [root / "history-0.zip", root / "history-10.zip",
                 root / "history-2.zip", root / "history-1.zip",
                 *(root / f".dldm-{task_id(i)}.part" for i in (3, 7, 8))]
        for file in files:
            file.write_bytes(file.name.encode())

        page = read(child, focus=task_id(0))
        assert page["counts"] == [10, 3, 1, 2, 4] and page["speed"] == 1234
        assert page["focus"]["canClear"] is True
        assert page["tasks"] == command(env, "list")["tasks"]
        assert len(page["tasks"]) == 10
        allowed = {task_id(i) for i in (0, 1, 2, 10)}
        for row in page["tasks"]:
            assert row["canClear"] is (row["id"] in allowed), row

        def snapshot():
            return [db.execute(f"SELECT * FROM {table} ORDER BY id").fetchall()
                    for table in ("jobs", "transfer_stats")]

        original = snapshot()
        command(env, "clear", ok=False)
        command(env, "clear-all", task_id(0), ok=False)
        for bad in ["not-an-id", task_id(100), task_id(0), *(task_id(i) for i in range(3, 10))]:
            command(env, "clear", task_id(0), bad, ok=False)
            assert snapshot() == original, f"partial mutation for {bad}"
        assert command(env, "clear", task_id(0))["changed"] == 1
        page = read(child, focus=task_id(0))
        assert page["focus"] is None and page["counts"] == [9, 3, 1, 1, 4]
        assert command(env, "clear", task_id(1), task_id(2))["changed"] == 2
        assert command(env, "clear-all")["changed"] == 1
        assert command(env, "clear-all")["changed"] == 0
        assert snapshot() == [[row for row in rows if row[0] not in allowed] for rows in original]
        assert read(child, force=True)["counts"] == [6, 3, 1, 0, 2]
        for file in files:
            assert file.read_bytes() == file.name.encode(), file.name
    print("OK selected history, eligibility, atomic rejection, protected jobs and files")


def test_many():
    with queue() as (env, db), view(env) as child:
        root = Path(env["DLDM_DOWNLOADS"])
        db.executemany(INSERT, (job(root, i) for i in range(50_001)))
        db.execute("INSERT INTO transfer_stats(id,requests) SELECT id,1 FROM jobs")
        db.commit()
        query = dict(group="done", page=1000, search="history-")
        page = read(child, **query)
        assert page["matched"] == 50_001 and page["page"] == 1000
        assert [row["id"] for row in page["tasks"]] == [task_id(0)]
        selected = [task_id(i) for i in range(51)]
        command(env, "clear", *selected, ok=False)
        assert db.execute("SELECT count(*) FROM transfer_stats").fetchone() == (50_001,)
        assert command(env, "clear", *selected[:50])["changed"] == 50
        page = read(child, **query)
        assert page["matched"] == 49_951 and page["page"] == 999
        assert [row["id"] for row in page["tasks"]] == [selected[50]]
        # The snapshot exceeds SQLite's temp cache. A restricted launch
        # may have a writable queue but no usable account temp directory.
        blocked = root / "not-a-temp-folder"
        blocked.write_bytes(b"sentinel")
        profile = root / "DLDM"
        before = set(profile.iterdir())
        assert command(dict(env, TEMP=str(blocked), TMP=str(blocked)), "clear-all")["changed"] == 49_951
        assert blocked.read_bytes() == b"sentinel" and set(profile.iterdir()) <= before
        page = read(child, **query)
        assert page["counts"] == [0] * 5 and page["matched"] == page["page"] == 0
        assert page["tasks"] == [] and read(child, **query)["same"]
        assert db.execute("SELECT count(*) FROM transfer_stats").fetchone() == (0,)
        assert not command(env, "list")["tasks"]
    print("OK 50-item limit, 50,001 records, filtered page fallback and empty totals")


def test_cleanup():
    # This fixture runs an actual worker on an isolated, already canceled job
    # with a missing partial. Its filekey changes without a state transition.
    with tempfile.TemporaryDirectory(prefix="history-cleanup-", dir=EXE.parent) as folder:
        root = Path(folder)
        env = dict(os.environ, DLDM_HOME=folder, DLDM_DOWNLOADS=folder)
        assert command(env, "list")["tasks"] == []
        with closing(sqlite3.connect(root / "DLDM" / "queue.db")) as db, view(env) as child:
            db.execute(INSERT, job(root, 0, "canceled", "retiring"))
            db.commit()
            assert read(child)["tasks"][0]["canClear"] is False
            subprocess.run([EXE, "worker"], env=env, timeout=10, check=True)
            page = read(child)
            rows = page.get("tasks", page.get("updates"))
            assert rows and rows[0]["canClear"] is True, page
            assert command(env, "clear", task_id(0))["changed"] == 1
    print("OK canceled job becomes clearable after worker cleanup, including cached view")


if __name__ == "__main__":
    test_selected()
    test_many()
    test_cleanup()
