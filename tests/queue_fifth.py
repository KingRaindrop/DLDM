"""Queue cleanup and reservation edge cases in disposable Windows profiles.

Run with --candidate pointing to the release engine. To exercise the simulated
free-space branch as well, supply --quota-build with a separate copy of the
engine compiled using -include tests/queue_low_space.hpp for store.cpp only.
"""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import sqlite3
import subprocess
import tempfile
import threading
import time
import uuid

import history as h
from queue_second import add, call


def reserve():
    with h.queue() as (env, db):
        root = Path(env['DLDM_DOWNLOADS'])
        sub = root / 'Other'
        sub.mkdir()
        # Include punctuation that LIKE or GLOB would interpret as wildcard
        # syntax. The stem contains a multibyte character and an embedded dot.
        def leaf(i):
            return '数据_%[v].2' + (f' ({i})' if i else '') + '.zip'

        def occupy(i, path, state='paused'):
            db.execute(h.INSERT, (h.task_id(i), str(path), 'local', state, 0, 0))

        for i in range(400):
            if i != 105:
                occupy(i, (sub if i == 106 else root) / leaf(i), 'completed' if i == 107 else 'paused')
        for i, suffix in enumerate((' (0105)', ' (+105)', ' (105 )', ' (10x)', ' (105).zip.old')):
            occupy(500+i, root / ('数据_%[v].2' + suffix + '.zip'))
        db.commit()
        # Include a missing number, a reservation in a different directory,
        # a retired reservation and a colliding on-disk file.
        (root / leaf(108)).write_bytes(b'keep')
        for i in (105, 106, 107, 400):
            task = add(env, root, leaf(0))[0]['id']
            assert db.execute('SELECT path FROM jobs WHERE id=?', (task,)).fetchone() == (str(root / leaf(i)),)
        db.execute("UPDATE jobs SET state='canceled' WHERE id=?", (h.task_id(77),))
        db.commit()
        task = add(env, root, leaf(0))[0]['id']
        assert db.execute('SELECT path FROM jobs WHERE id=?', (task,)).fetchone() == (str(root / leaf(77)),)
        assert (root / leaf(108)).read_bytes() == b'keep'
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        time.sleep(.6)
        print('PASS dense numbered reservations with gaps, alternate folders, retired jobs and disk collision')


def fixture(db, count):
    rng = random.Random(717)
    def row(i):
        return (str(uuid.UUID(int=rng.getrandbits(128), version=4)), *h.task(i)[1:])
    db.executemany(h.INSERT, map(row, range(count)))
    db.execute('INSERT INTO transfer_stats(id,active,requests,peak) SELECT id,0,5,3 FROM jobs NOT INDEXED')
    db.commit()
    assert db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone() == (0, 0, 0)


def pressure(mode):
    with h.queue() as (env, db):
        count = 80000
        fixture(db, count)
        path = Path(env['DLDM_HOME']) / 'DLDM' / 'queue.db'
        # One byte below the threshold, then exactly at the threshold.
        env['DLDM_TEST_QUOTA_BYTES'] = str((16 << 20) - int(mode != 'boundary'))
        db.execute('BEGIN')
        assert db.execute('SELECT count(*) FROM jobs').fetchone() == (count,)
        with subprocess.Popen([h.EXE, 'clear-all'], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW) as child:
            timer = threading.Timer(60, child.kill)
            timer.daemon = True
            timer.start()
            try:
                line = child.stderr.readline()
                assert line.strip() == b'quota-check', line
                started = time.monotonic()
                if mode == 'release':
                    db.rollback()
                elif mode == 'blocked':
                    # The waiting cleanup must not own the writer lock.
                    with closing(sqlite3.connect(path, timeout=.2)) as writer:
                        writer.execute('BEGIN IMMEDIATE')
                        writer.rollback()
                raw, err = child.communicate(timeout=40)
                elapsed = time.monotonic() - started
            finally:
                timer.cancel()
            answer = json.loads(raw)
            assert answer['ok'] == (child.returncode == 0), (answer, err)
        if mode != 'release':
            assert db.execute('SELECT count(*) FROM jobs').fetchone() == (count,)
            db.rollback()
        left = db.execute('SELECT count(*) FROM jobs').fetchone()[0]
        assert db.execute('SELECT count(*) FROM transfer_stats').fetchone() == (left,)
        assert db.execute('SELECT sum(n) FROM queue_counts').fetchone() == (left,)
        assert not db.execute('SELECT 1 FROM jobs LEFT JOIN transfer_stats USING(id) '
                              'WHERE transfer_stats.id IS NULL LIMIT 1').fetchone()
        if mode == 'blocked':
            assert not answer['ok'] and 'free space' in answer['error'], answer
            assert 0 < left < count
            assert db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone() == (0, 0, 0)
            assert call(env, 'clear-all')[0]['changed'] == left
        else:
            assert answer['ok'] and answer['changed'] == count and left == 0, answer
        assert db.execute('SELECT count(*) FROM jobs').fetchone() == (0,)
        assert db.execute('SELECT count(*) FROM transfer_stats').fetchone() == (0,)
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        print(f'PASS simulated quota {mode}, first pass {count-left}/{count}, {elapsed:.3f}s after check')


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--candidate', type=Path, default=h.EXE)
    parser.add_argument('--quota-build', type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error('Run with Python assertions enabled')
    with tempfile.TemporaryDirectory(prefix='DLDM-q5-') as tmp:
        h.EXE = Path(tmp) / 'dldm.exe'
        shutil.copyfile(args.candidate, h.EXE)
        print('candidate', hashlib.sha256(h.EXE.read_bytes()).hexdigest())
        reserve()
        if args.quota_build:
            h.EXE = Path(tmp) / 'quota.exe'
            shutil.copyfile(args.quota_build, h.EXE)
            print('quota build', hashlib.sha256(h.EXE.read_bytes()).hexdigest())
            for scenario in ('blocked', 'release', 'boundary'):
                pressure(scenario)
