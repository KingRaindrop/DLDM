"""Disposable Windows profiles for the Round 7 queue regressions.

Pass --legacy to initialize the migration fixture with a real V5 executable.
Without it, remove the newer schema additions from a private empty database.
"""
import argparse
from contextlib import closing
import ctypes
import hashlib
import json
import msvcrt
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time

import psutil

import history as h
from queue_events import event
from queue_second import add, call
from queue_sixth import nested, path_units, short_path, verify


def migration(legacy):
    candidate = h.EXE
    if legacy:
        h.EXE = legacy
    with h.queue() as (env, db):
        h.EXE = candidate
        if not legacy:
            db.executescript("""
                DROP TRIGGER job_birth;
                DROP TRIGGER import_leaf;
                DROP TRIGGER dirty_leaf;
                DROP INDEX jobs_dirty_leaf;
                ALTER TABLE jobs DROP COLUMN birth;
                ALTER TABLE jobs DROP COLUMN leaf_dirty;
                ALTER TABLE queue_catalog DROP COLUMN clearing;
                ALTER TABLE queue_catalog DROP COLUMN cleared;
                DROP TRIGGER repair_leaf_insert;
                DROP TRIGGER repair_leaf_update;
                DROP TRIGGER retire_verification;
                DROP TABLE verification;
            """)
        assert not db.execute("SELECT 1 FROM sqlite_master WHERE name='verification'").fetchone()
        root = Path(env['DLDM_DOWNLOADS']) / 'Café'
        root.mkdir()
        db.execute(h.INSERT, h.task(1))
        db.commit()
        db.execute('BEGIN IMMEDIATE')
        db.execute("UPDATE jobs SET state='failed'")
        listing, ms, _ = call(env, 'list')
        assert ms < 2000 and listing['migrationPending'], (ms, listing)
        assert len(listing['tasks']) == 1 and listing['tasks'][0]['state'] == 'completed'
        db.rollback()
        db.execute(h.INSERT, h.task(2, 'probing'))
        db.commit()
        db.execute('BEGIN IMMEDIATE')
        with h.view(env) as view:
            start = time.monotonic()
            page = h.request(view, focus=h.task_id(2))[0]
            view_ms = 1000 * (time.monotonic() - start)
            assert view_ms < 2000 and page['migrationPending'], (view_ms, page)
            assert page['counts'] == [2, 1, 0, 1, 0]
            assert page['focus']['state'] == 'probing' and 'checked' not in page['focus']
            assert not db.execute("SELECT 1 FROM sqlite_master WHERE name='job_birth'").fetchone()
            db.rollback()

            def insert(idx, name, key):
                db.execute("INSERT INTO jobs(id,secret,path,state,leafkey) VALUES (?,'',?,'paused',?)",
                           (h.task_id(idx), (root / name).as_posix(), key))

            def reserve(name):
                job = add(env, root, name)[0]['id']
                path, = db.execute("SELECT path FROM jobs WHERE id=?", (job,)).fetchone()
                assert Path(path).name == name[:-4] + ' (1).zip', path
                db.execute('DELETE FROM jobs WHERE id=?', (job,))
                db.commit()

            names = ['École.zip', 'Mixed.zip', 'Other.zip']
            for i, key in enumerate(('', 'mixed.zip', 'WRONG.ZIP')):
                insert(10 + i, names[i], key)
            db.commit()
            # The first write upgrades the old queue and repairs all active keys.
            reserve(names[0])
            db.execute("INSERT INTO verification VALUES(?,0,123,456)", (h.task_id(2),))
            db.commit()
            page = h.request(view, focus=h.task_id(2), force=True)[0]
            assert not page.get('migrationPending') and page['focus']['checked'] == 123
            assert not call(env, 'list')[0].get('migrationPending')
            for name in names[1:]:
                reserve(name)
            print(f'PASS locked initial list {ms:.1f} ms and view {view_ms:.1f} ms, '
                  'then write migration and verification on the same view')

        # New imports, stale cache writes and path changes after the upgrade.
        for i, key in enumerate(('', 'new1.zip', 'OTHER.ZIP', None, '/', 'C:/DIR/NEW5.ZIP')):
            name = f'New{i}.zip'
            insert(20 + i, name, key)
            db.commit()
            reserve(name)
            db.execute("UPDATE jobs SET leafkey=? WHERE id=?", (key, h.task_id(20 + i)))
            db.commit()
            reserve(name)
        db.execute("UPDATE jobs SET path=?, leafkey='FALSE.ZIP' WHERE id=?",
                   (str(root) + '/Rename.zip', h.task_id(20)))
        db.commit()
        reserve('Rename.zip')
        assert db.execute("PRAGMA integrity_check").fetchone() == ('ok',)
        time.sleep(.6)  # let any fixture workers observe the held lock
        print('PASS stale, empty, lowercase, missing and slashed keys before and after migration')


def reinsert(base, spool):
    root = nested(base, 236) if spool else base
    blocked = base / 'blocked.tmp'
    blocked.write_bytes(b'private')
    env = dict(os.environ, DLDM_HOME=str(root), DLDM_DOWNLOADS=str(base))
    if spool:
        env.update(TEMP=str(blocked), TMP=str(blocked))
    assert not h.cli(env, 'list')['tasks']
    home = root / 'DLDM'
    if spool:
        assert path_units(short_path(home)) >= 228
    with closing(sqlite3.connect(home / 'queue.db')) as db:
        db.executemany(h.INSERT, (h.task(i) for i in range(1, 5001)))
        db.execute('INSERT INTO transfer_stats(id) SELECT id FROM jobs')
        db.execute('CREATE TEMP TABLE saved AS SELECT * FROM jobs WHERE rowid>=4998 ORDER BY rowid')
        db.commit()
        before = set(home.iterdir())
        # The control hint gives this second real writer a deterministic
        # chance to take the lock between the first and second commits.
        with event(root, 'history-writer'), subprocess.Popen(
                [h.EXE, 'clear-all'], env=env, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW) as child:
            until = time.monotonic() + 6
            while db.execute('SELECT 1 FROM jobs WHERE rowid=1').fetchone():
                assert child.poll() is None and time.monotonic() < until
                time.sleep(.001)
            db.execute('BEGIN IMMEDIATE')
            assert db.execute('SELECT count(*) FROM jobs').fetchone() == (904,)
            db.execute("DELETE FROM jobs WHERE rowid>=4998")
            db.execute("UPDATE saved SET path='reimported.zip' WHERE rowid=1")
            db.execute("UPDATE saved SET attempt=attempt+1 WHERE rowid=2")
            # The third row is an exact restore, including its old birth.
            db.execute("INSERT INTO jobs SELECT * FROM saved ORDER BY rowid")
            db.execute("UPDATE transfer_stats SET requests=77 WHERE id IN (SELECT id FROM saved)")
            sql = 'SELECT rowid,id,path,attempt,birth FROM jobs WHERE rowid>=4998 ORDER BY rowid'
            expected = db.execute(sql).fetchall()
            assert [r[0] for r in expected] == [4998, 4999, 5000]
            assert all(r[4] == 1 for r in expected)
            db.commit()
            out, err = child.communicate(timeout=12)
            assert child.returncode == 0 and json.loads(out)['changed'] == 4997, (out, err)
        verify(db, 3)
        assert db.execute(sql).fetchall() == expected
        assert db.execute('SELECT count(*) FROM transfer_stats WHERE requests=77').fetchone() == (3,)
        assert call(env, 'clear-all')[0]['changed'] == 3
        verify(db, 0)
        assert set(home.iterdir()) <= before and blocked.read_bytes() == b'private'
        print('PASS concurrent identical IDs and rowids, copied birth, changed attempt, stats and retry',
              'private spool' if spool else 'SQLite snapshot')


def overlapping(kill):
    with h.queue() as (env, db):
        db.executemany(h.INSERT, (h.task(i) for i in range(1, 5001)))
        db.commit()
        with event(Path(env['DLDM_HOME']), 'history-writer'), subprocess.Popen(
                [h.EXE, 'clear-all'], env=env, stdout=subprocess.PIPE,
                stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW) as child:
            until = time.monotonic() + 6
            while db.execute('SELECT 1 FROM jobs WHERE rowid=1').fetchone():
                assert child.poll() is None and time.monotonic() < until
                time.sleep(.001)
            db.execute('BEGIN IMMEDIATE')
            assert db.execute('SELECT clearing,cleared FROM queue_catalog').fetchone() == (1, 0)
            assert db.execute('SELECT count(*) FROM jobs').fetchone() == (904,)
            # The fixture holds the writer lock. Only suspend or terminate
            # our own isolated clear-all child, outside its transaction.
            if kill:
                child.kill()
                child.wait(timeout=5)
            else:
                older = psutil.Process(child.pid)
                older.suspend()
            try:
                db.commit()
                assert call(env, 'clear-all')[0]['changed'] == 904
                assert db.execute('SELECT clearing,cleared FROM queue_catalog').fetchone() == (2, 2)
                db.execute("INSERT INTO jobs(rowid,id,secret,path,state) VALUES(5000,?,'','new','completed')",
                           (h.task_id(5000),))
                db.commit()
                assert db.execute('SELECT birth FROM jobs').fetchall() == [(0,)]
            finally:
                if not kill:
                    older.resume()
            if not kill:
                out, err = child.communicate(timeout=10)
                assert child.returncode == 0 and json.loads(out)['changed'] == 4096, (out, err)
        assert db.execute('SELECT path FROM jobs').fetchall() == [('new',)]
        assert call(env, 'clear-all')[0]['changed'] == 1
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        print('PASS clear interrupted by', 'forced exit' if kill else 'newer clear', 'and rowid reuse')


def identity(file):
    with file.open('rb') as fh:
        handle = ctypes.c_void_p(msvcrt.get_osfhandle(fh.fileno()))
        data = (ctypes.c_ulong * 13)()
        assert ctypes.windll.kernel32.GetFileInformationByHandle(handle, ctypes.byref(data))
        assert data[10] == 1
        return '-'.join(str(data[i]) for i in (7, 11, 12))


def cleanup(base):
    dest = base / 'parent' / 'folder'
    dest.mkdir(parents=True)
    env = dict(os.environ, DLDM_HOME=str(base), DLDM_DOWNLOADS=str(dest))
    assert not h.cli(env, 'list')['tasks']
    with closing(sqlite3.connect(base / 'DLDM' / 'queue.db')) as db:
        removed, unrelated, missing = [], [], []
        for i, location in enumerate(('normal', 'slash', 'mixed', 'legacy', 'old_mixed', 'replaced', 'unknown')):
            task = h.task_id(i)
            leaf = f'.dldm-{task}.part'
            current = dest / leaf
            legacy = base / leaf
            target = (dest / f'{i}.zip').as_posix()
            if location == 'normal':
                target = str(Path(target))
            if location in ('mixed', 'old_mixed'):
                target = str(dest) + f'/{i}.zip'
                legacy = dest.parent / leaf
            old = location in ('legacy', 'old_mixed')
            owner = legacy if old else current
            owner.write_bytes(b'a' * 4096)
            key = identity(owner)
            if location in ('replaced', 'unknown'):
                saved = owner.with_suffix('.saved')
                owner.rename(saved)
                missing.append((task, key, saved, owner))
                if location == 'replaced':
                    owner.write_bytes(b'keep')
                    unrelated.append(owner)
            else:
                removed.append(owner)
                if location != 'normal':
                    other = current if old else legacy
                    other.write_bytes(b'keep')
                    unrelated.append(other)
            db.execute("INSERT INTO jobs(id,secret,path,state,filekey,done,size) "
                       "VALUES(?,'',?,'canceled',?,4096,8192)", (task, target, key))
        db.commit()

        def worker():
            subprocess.run([h.EXE, 'worker'], env=env, cwd=base, timeout=12,
                           check=True, creationflags=subprocess.CREATE_NO_WINDOW)

        worker()
        assert not any(f.exists() for f in removed)
        assert all(f.read_bytes() == b'keep' for f in unrelated)
        assert call(env, 'clear-all')[0]['changed'] == len(removed)
        assert db.execute("SELECT id,filekey FROM jobs ORDER BY id").fetchall() == [
            (task, key) for task, key, _, _ in missing]
        for _, _, saved, owner in missing:
            if owner.exists():
                owner.rename(owner.with_suffix('.other'))
            saved.rename(owner)
        worker()
        assert all(not owner.exists() for _, _, _, owner in missing)
        assert call(env, 'clear-all')[0]['changed'] == len(missing)
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        print('PASS slash and mixed partials, legacy locations, unrelated files and unknown identity retry')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--candidate', type=Path, default=os.getenv('DLDM_TEST_EXE', h.EXE))
    parser.add_argument('--legacy', type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error('Run with Python assertions enabled')
    with tempfile.TemporaryDirectory(prefix='q7') as tmp:
        base = Path(tmp)
        h.EXE = base / 'dldm.exe'
        shutil.copyfile(args.candidate, h.EXE)
        print('candidate', hashlib.sha256(h.EXE.read_bytes()).hexdigest())
        if args.legacy:
            shutil.copyfile(args.legacy, base / 'legacy.exe')
            args.legacy = base / 'legacy.exe'
            print('legacy', hashlib.sha256(args.legacy.read_bytes()).hexdigest())
        migration(args.legacy)
        for folder in ('normal', 'fallback', 'cancel'):
            (base / folder).mkdir()
        reinsert(base / 'normal', False)
        reinsert(base / 'fallback', True)
        overlapping(False)
        overlapping(True)
        cleanup(base / 'cancel')
