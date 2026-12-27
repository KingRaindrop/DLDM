"""Isolated Windows regressions for history storage, notifications and imported names.

Pass --quota-build for an extra check with the free-space-only test hook
described in queue_fifth.py. No download worker processes any live jobs.
"""
import argparse
from contextlib import closing, contextmanager
import ctypes
import hashlib
import json
import msvcrt
import os
from pathlib import Path
import shutil
import sqlite3
import tempfile
import time

import history as h
from queue_second import add, call


@contextmanager
def listener(env):
    # Open the ordinary absolute-path event used by older desktop builds.
    # Use UTF-16 units to match wchar_t even for non-BMP temp paths.
    kernel = ctypes.windll.kernel32
    kernel.CreateEventW.restype = ctypes.c_void_p
    key = 14695981039346656037
    for unit in memoryview(env['DLDM_HOME'].encode('utf-16le')).cast('H'):
        key = ((key ^ unit) * 1099511628211) & ((1 << 64) - 1)
    event = ctypes.c_void_p(kernel.CreateEventW(None, False, False, f'Local\\DLDM.view.{key}'))
    assert event and kernel.WaitForSingleObject(event, 0) == 258
    try:
        yield lambda: kernel.WaitForSingleObject(event, 0) == 0
    finally:
        kernel.CloseHandle(event)


def records(db, n):
    db.executemany(h.INSERT, (h.task(i) for i in range(n)))
    db.execute('INSERT INTO transfer_stats(id) SELECT id FROM jobs')
    db.commit()


def verify(db, left):
    assert db.execute('SELECT count(*) FROM jobs').fetchone() == (left,)
    assert db.execute('SELECT count(*) FROM transfer_stats').fetchone() == (left,)
    assert not db.execute('SELECT id FROM jobs EXCEPT SELECT id FROM transfer_stats').fetchall()
    assert db.execute('SELECT sum(n) FROM queue_counts').fetchone() == (left,)
    assert db.execute('PRAGMA quick_check').fetchone() == ('ok',)


def partial_clear():
    with h.queue() as (env, db), listener(env) as signaled:
        records(db, 4099)
        for row, committed in [(2, 0), (4098, 4096)]:
            db.executescript(f"""CREATE TRIGGER stop_delete BEFORE DELETE ON jobs
                         WHEN OLD.rowid={row} BEGIN SELECT RAISE(ABORT,'test stop'); END;""")
            answer = call(env, 'clear-all', ok=False)[0]
            assert answer['error'] == 'test stop' and answer.get('changed', 0) == committed, answer
            assert signaled() == bool(committed)
            verify(db, 4099-committed)
            db.execute('DROP TRIGGER stop_delete')
            db.commit()
        assert call(env, 'clear-all')[0]['changed'] == 3 and signaled()
        assert call(env, 'clear-all')[0]['changed'] == 0 and not signaled()
        verify(db, 0)
        print('PASS first and second batch rollback, committed count and view event, empty retry')


def imported():
    with h.queue() as (env, db):
        root = Path(env['DLDM_DOWNLOADS']) / 'Mixed paths'
        root.mkdir()
        other = root / 'other'
        other.mkdir()
        name = 'file.zip'

        def reserve():
            job = add(env, root, name)[0]['id']
            result = db.execute('SELECT path FROM jobs WHERE id=?', (job,)).fetchone()[0]
            db.execute('DELETE FROM jobs WHERE id=?', (job,))
            db.commit()
            return Path(result).name

        # Simulate a V5 queue with an old cached key containing a directory.
        db.executescript('DROP TRIGGER IF EXISTS repair_leaf_update; DROP TRIGGER IF EXISTS repair_leaf_insert;')
        old = (root / name).as_posix()
        db.execute(h.INSERT, (h.task_id(0), old, 'h', 'paused', 0, 0))
        db.execute('UPDATE jobs SET leafkey=?', (old.upper(),))
        db.commit()
        assert reserve() == 'file (1).zip'
        assert db.execute('SELECT leafkey FROM jobs').fetchone() == ('FILE.ZIP',)
        # A subsequent old writer and an import without a cached key.
        db.execute('UPDATE jobs SET leafkey=?', (old.upper(),))
        db.execute(h.INSERT, (h.task_id(1), str(root) + '/file (1).zip', 'h', 'paused', 0, 0))
        db.execute(h.INSERT, (h.task_id(2), (other / 'file (2).zip').as_posix(), 'h', 'paused', 0, 0))
        db.execute(h.INSERT, (h.task_id(3), (root / 'file (2).zip').as_posix(), 'h', 'completed', 0, 0))
        db.commit()
        assert reserve() == 'file (2).zip'
        # Cross the lazy indexing batch size with explicitly supplied stale keys.
        db.execute('DELETE FROM jobs')
        db.executemany("INSERT INTO jobs(id,secret,path,state,leafkey) VALUES (?,'',?,'paused',?)",
                       ((h.task_id(i), old, old.upper()) for i in range(257)))
        db.commit()
        assert reserve() == 'file (1).zip'
        assert db.execute("SELECT count(*) FROM jobs WHERE leafkey='FILE.ZIP'").fetchone() == (257,)
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        time.sleep(.6)
        print('PASS mixed separators, previous cached keys, 257 imported keys, distinct folders and states')


def short_path(base):
    buf = ctypes.create_unicode_buffer(512)
    n = ctypes.windll.kernel32.GetShortPathNameW(str(base), buf, len(buf))
    return Path(buf.value) if 0 < n < len(buf) else base


def path_units(p):
    return len(str(p).encode('utf-16le')) // 2


def nested(base, length):
    p = short_path(base)
    # Components are already 8.3-compatible, so aliasing cannot shorten them.
    while path_units(p) < length:
        amount = min(length-path_units(p), 9)
        if path_units(p)+amount == length-1:
            amount -= 1
        assert amount > 1, p
        p = p / ('X'*(amount-1))
        p.mkdir(exist_ok=True)
    assert path_units(p) == length
    return p


def long_cleanup(base):
    blocked = base / 'not-a-directory'
    blocked.write_bytes(b'keep')
    for length in (244, 250):
        root = nested(base, length-14)
        home = root / 'DLDM'
        path = home / 'queue.db'
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root),
                   TEMP=str(blocked), TMP=str(blocked))
        assert not h.cli(env, 'list')['tasks'] and path.is_file()
        assert path_units(short_path(home)) >= 228
        with closing(sqlite3.connect(path)) as db:
            records(db, 12500)
            before = set(home.iterdir())
            assert call(env, 'clear-all')[0]['changed'] == 12500
            verify(db, 0)
            records(db, 12500)
            db.executescript("""CREATE TRIGGER during_clear AFTER DELETE ON jobs
                    WHEN OLD.id='00000000-0000-4000-8000-000000000000' BEGIN
                    UPDATE jobs SET state='queued' WHERE rowid=12500;
                    UPDATE jobs SET state='completed' WHERE rowid=12500;
                    UPDATE jobs SET state='failed',filekey='held' WHERE rowid=12499;
                    END;""")
            assert call(env, 'clear-all')[0]['changed'] == 12498
            verify(db, 2)
            assert db.execute('SELECT rowid FROM jobs ORDER BY rowid').fetchall() == [(12499,), (12500,)]
            db.executescript("DROP TRIGGER during_clear; UPDATE jobs SET filekey='';")
            assert call(env, 'clear-all')[0]['changed'] == 2
            # The ordinary temporary directory must remain usable too.
            records(db, 12500)
            assert call(dict(env, TMP=str(base), TEMP=str(base)), 'clear-all')[0]['changed'] == 12500
            verify(db, 0)
            assert set(home.iterdir()) <= before and blocked.read_bytes() == b'keep'
        print(f'PASS nested {length} character database, 12,500 jobs, blocked and valid TEMP, retry identity')


def busy_checkpoint():
    # Hold the checkpoint byte (120 + WAL_CKPT_LOCK) on a disposable
    # Windows SQLite WAL. Verify with PRAGMA instead of assuming contention.
    with h.queue() as (env, db), listener(env) as signaled:
        home = Path(env['DLDM_HOME']) / 'DLDM'
        env['DLDM_TEST_QUOTA_BYTES'] = str((16 << 20)-1)
        db.execute('PRAGMA wal_autocheckpoint=0')
        records(db, 4097)
        assert db.execute('PRAGMA wal_checkpoint(truncate)').fetchone() == (0, 0, 0)
        with closing(sqlite3.connect(home / 'queue.db')) as reader:
            reader.execute('BEGIN')
            assert reader.execute('SELECT count(*) FROM jobs').fetchone() == (4097,)
            db.execute('CREATE TABLE pad(b blob)')
            db.execute('INSERT INTO pad VALUES(zeroblob(25165824))')
            db.commit()
            assert (home / 'queue.db-wal').stat().st_size >= 24 << 20
            with (home / 'queue.db-shm').open('r+b') as lock:
                lock.seek(121)
                msvcrt.locking(lock.fileno(), msvcrt.LK_NBLCK, 1)
                try:
                    assert db.execute('PRAGMA wal_checkpoint(passive)').fetchone() == (1, -1, -1)
                    answer = call(env, 'clear-all', ok=False)[0]
                    assert 'free space' in answer['error'] and answer.get('changed') == 4096, answer
                    assert signaled()
                finally:
                    lock.seek(121)
                    msvcrt.locking(lock.fileno(), msvcrt.LK_UNLCK, 1)
            _, frames, copied = db.execute('PRAGMA wal_checkpoint(passive)').fetchone()
            assert frames > copied
        verify(db, 1)
        assert call(env, 'clear-all')[0]['changed'] == 1
        verify(db, 0)
        print('PASS busy checkpoint, simulated low space, preserved last row, event and retry')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--candidate', type=Path, default=h.EXE)
    parser.add_argument('--quota-build', type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error('Run with Python assertions enabled')
    with tempfile.TemporaryDirectory(prefix='q6') as tmp:
        base = Path(tmp)
        h.EXE = base / 'dldm.exe'
        shutil.copyfile(args.candidate, h.EXE)
        print('candidate', hashlib.sha256(h.EXE.read_bytes()).hexdigest())
        partial_clear()
        imported()
        long_cleanup(base)
        if args.quota_build:
            h.EXE = base / 'quota.exe'
            shutil.copyfile(args.quota_build, h.EXE)
            print('quota build', hashlib.sha256(h.EXE.read_bytes()).hexdigest())
            busy_checkpoint()
