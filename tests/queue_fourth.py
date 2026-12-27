"""Regression cases for batched clear, numbered files and interleaved reservations."""
import argparse
from contextlib import closing
import os
from pathlib import Path
import random
import shutil
import sqlite3
import subprocess
import tempfile
import time
import uuid

import history as h
from queue_second import add, call


def long_profile(base):
    for length in (234, 236):
        root = base / ('p' * (length - len(str(base)) - 1))
        assert len(str(root)) == length
        root.mkdir()
        env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(root))
        assert not h.cli(env, 'list')['tasks']
        path = root / 'DLDM' / 'queue.db'
        for n in (1, 1000, 15000):
            with closing(sqlite3.connect(path)) as db:
                db.executemany(h.INSERT, (h.task(i) for i in range(n)))
                db.commit()
            assert call(env, 'clear-all')[0]['changed'] == n
            with closing(sqlite3.connect(path)) as db:
                assert db.execute('select count(*) from jobs').fetchone() == (0,)
                assert db.execute('pragma integrity_check').fetchone() == ('ok',)
            assert not list(path.parent.glob('etilqs_*'))
        print('PASS clear at database path length', len(str(path)))


def snapshot():
    with h.queue() as (env, db):
        rng = random.Random(721)
        # Non-monotonic IDs exercise the high-water mark after sorting a
        # batch. A writer can retry the exact same task before its batch.
        n = 40001
        def row(i):
            key = str(uuid.UUID(int=rng.getrandbits(128), version=4))
            return (key, *h.task(i)[1:])
        db.executemany(h.INSERT, map(row, range(n)))
        db.execute('INSERT INTO transfer_stats(id,requests) SELECT id,2 FROM jobs NOT INDEXED')
        db.executescript("""
          CREATE TRIGGER reattempt AFTER DELETE ON jobs WHEN OLD.rowid=1 BEGIN
            UPDATE jobs SET state='queued' WHERE rowid=40001;
            UPDATE jobs SET state='completed' WHERE rowid=40001;
          END;
        """)
        db.commit()
        db.execute('pragma wal_checkpoint(truncate)').fetchall()
        db.execute('begin')
        assert db.execute('select count(*) from jobs').fetchone() == (n,)
        assert call(env, 'clear-all')[0]['changed'] == n-1
        assert db.execute('select count(*) from jobs').fetchone() == (n,)
        db.rollback()
        assert db.execute('select rowid,attempt from jobs').fetchall() == [(n, 1)]
        assert db.execute('select id from jobs').fetchall() == db.execute('select id from transfer_stats').fetchall()
        assert db.execute('pragma wal_checkpoint(truncate)').fetchone() == (0, 0, 0)
        assert call(env, 'clear-all')[0]['changed'] == 1
        assert db.execute('pragma integrity_check').fetchone() == ('ok',)
        print('PASS reader snapshot, retry protection, sorted cursor, checkpoint after reader exits')


def expect(env, db, folder, name, wanted):
    result, _, _ = add(env, folder, name)
    key = (result['id'],)
    assert db.execute('select path from jobs where id=?', key).fetchone() == (str(folder / wanted),)
    db.execute('delete from jobs where id=?', key)
    db.commit()


def numbered():
    with h.queue() as (env, db):
        root = Path(env['DLDM_DOWNLOADS'])
        for stem, ext in [('archive', '.zip'), ('pack.v2', '.tar'), ('.hidden', ''), ('\u6848\u4f8b', '')]:
            def leaf(i):
                return stem + (f' ({i})' if i else '') + ext
            for i in range(150):
                if i != 104:
                    (root / leaf(i)).write_bytes(b'keep')
            for invalid in [' (0104)', ' (10x)', ' (104 )', ' (104)extra', ' (+104)', ' (0)', ' (1104)']:
                (root / (stem + invalid + ext)).touch()
            expect(env, db, root, leaf(0), leaf(104))
            db.execute(h.INSERT, (h.task_id(0), str(root / leaf(104)), 'local', 'paused', 0, 0))
            db.commit()
            expect(env, db, root, leaf(0), leaf(150))
            # A later reservation must observe a disk gap that just opened.
            (root / leaf(82)).unlink()
            expect(env, db, root, leaf(0), leaf(82))
            assert all((root / leaf(i)).read_bytes() == b'keep' for i in range(150) if i not in (82, 104))
            db.execute('delete from jobs')
            db.commit()
        time.sleep(.6)
        print('PASS exact numbered matches, malformed lookalikes, mixed gaps, Unicode and dotfiles')


def siblings():
    with h.queue() as (env, db):
        root = Path(env['DLDM_DOWNLOADS'])
        target = root / 'target'
        target.mkdir()
        groups = [root / str(i) for i in range(5)]
        for g in groups:
            g.mkdir()
        for i in range(400):
            parent = groups[i % len(groups)] / str(i)
            parent.mkdir()
            db.execute(h.INSERT, (h.task_id(i), str(parent / 'a.zip'), 'local', 'paused', 0, 0))
        db.commit()
        expect(env, db, target, 'a.zip', 'a.zip')
        # Exercise both an indexed group and one over the enumeration budget.
        for i in (0, 4):
            alias = groups[i] / 'alias'
            subprocess.run(['cmd.exe', '/d', '/c', 'mklink', '/J', alias, target],
                           check=True, stdout=subprocess.DEVNULL)
            try:
                db.execute(h.INSERT, (h.task_id(500), str(alias / 'a.zip'), 'local', 'paused', 0, 0))
                db.commit()
                expect(env, db, target, 'a.zip', 'a (1).zip')
            finally:
                os.rmdir(alias)
            db.execute('delete from jobs where id=?', (h.task_id(500),))
            db.commit()
        time.sleep(.6)
        print('PASS multiple interleaved groups with a junction and fallback')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--candidate', type=Path, default=h.EXE)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='DLDM-q4-') as tmp:
        base = Path(tmp)
        h.EXE = base / 'dldm.exe'
        shutil.copyfile(args.candidate, h.EXE)
        long_profile(base)
        snapshot()
        numbered()
        siblings()
