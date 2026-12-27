"""Reproduce the third queue review in disposable Windows profiles.

python -B tests/queue_third.py
python -B tests/queue_third.py --baseline build/review17/baseline/dldm.exe --out build/review17/queue-third.json
"""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
from statistics import median
import subprocess
import tempfile
import time
import uuid

import history as h
from queue_second import add, call


def incarnations():
    with h.queue() as (env, db):
        # Simulate a writer between snapshot and last batch deterministically.
        # Leave the same rowid, ID and even the original state for one job.
        db.executemany(h.INSERT, (h.task(i) for i in range(8000)))
        db.executemany(h.INSERT, (h.task(i, 'failed') for i in range(8000, 8003)))
        db.execute("INSERT INTO transfer_stats(id,requests) SELECT id,3 FROM jobs")
        db.executescript("""
            CREATE TRIGGER simulate_attempt AFTER DELETE ON jobs WHEN OLD.rowid=1 BEGIN
                UPDATE jobs SET state='queued' WHERE rowid IN (8001,8002);
                UPDATE jobs SET state='completed' WHERE rowid=8001;
                UPDATE jobs SET state='failed' WHERE rowid=8002;
            END;
        """)
        assert call(env, 'clear-all')[0]['changed'] == 8001
        assert db.execute('SELECT rowid,state,attempt FROM jobs ORDER BY rowid').fetchall() == [
            (8001, 'completed', 1), (8002, 'failed', 1)]
        assert db.execute("SELECT id,requests FROM transfer_stats ORDER BY id").fetchall() == [
            (h.task_id(8000), 3), (h.task_id(8001), 3)]
        assert call(env, 'clear-all')[0]['changed'] == 2
        assert not db.execute("SELECT * FROM transfer_stats").fetchall()
        assert db.execute("SELECT sum(n) FROM queue_counts").fetchone() == (0,)
        assert db.execute("PRAGMA integrity_check").fetchone() == ('ok',)
        print("PASS same ID completed and failed retries, stats, later clear")


def alias_after_many():
    with h.queue() as (env, db):
        root = Path(env['DLDM_DOWNLOADS'])
        target = root / 'Long download target'
        target.mkdir()
        for i in range(96):
            path = root / str(i)
            path.mkdir()
            db.execute(h.INSERT, (h.task_id(i), str(path / 'shared.zip'), 'localhost', 'paused', 0, 0))
        short = ctypes.create_unicode_buffer(512)
        n = ctypes.windll.kernel32.GetShortPathNameW(str(target), short, len(short))
        alias = Path(short.value) if 0 < n < len(short) else target
        # Force the alternate name to have the same parent spelling as the other rows.
        alias = root / alias.name
        assert alias.samefile(target)
        # Reserve a name under an unrelated parent before the dense group.
        first = root / '0' / 'extra'
        first.mkdir()
        db.execute('UPDATE jobs SET path=? WHERE id=?', (str(first / 'shared.zip'), h.task_id(1)))
        last = h.task_id(150)
        db.execute(h.INSERT, (last, str(alias / 'shared.zip'), 'localhost', 'paused', 0, 0))
        db.commit()

        def expect(name):
            task = add(env, target, 'shared.zip')[0]['id']
            assert db.execute('SELECT path FROM jobs WHERE id=?', (task,)).fetchone() == (str(target / name),)
            db.execute('DELETE FROM jobs WHERE id=?', (task,))
            db.commit()

        expect('shared (1).zip')
        (target / 'shared (1).zip').write_bytes(b'occupied')
        expect('shared (2).zip')
        for suffix in ('::$INDEX_ALLOCATION', ':$I30:$INDEX_ALLOCATION'):
            stream = Path(str(target) + suffix)
            if stream.is_dir() and stream.samefile(target):
                db.execute("UPDATE jobs SET path=? WHERE id=?", (str(stream / 'shared.zip'), last))
                db.commit()
                expect('shared (2).zip')
        # A junction may change between two reservations.
        link = root / 'alias'
        subprocess.run(['cmd.exe', '/d', '/c', 'mklink', '/J', link, target], check=True,
                       stdout=subprocess.DEVNULL)
        try:
            db.execute("UPDATE jobs SET path=? WHERE id=?", (str(link / 'shared.zip'), last))
            db.commit()
            expect('shared (2).zip')
        finally:
            os.rmdir(link)
        link.mkdir()
        expect('shared.zip')
        assert (target / 'shared (1).zip').read_bytes() == b'occupied'
        assert db.execute("PRAGMA integrity_check").fetchone() == ('ok',)
        print("PASS dense reservations, files, junction replacement and short name:", alias != target)
        time.sleep(.6)


def names(exes, mode, n):
    h.EXE = exes['after']
    with h.queue() as (env, db):
        d = Path(env['DLDM_DOWNLOADS'])
        if mode == 'directories':
            for i in range(n):
                (d / str(i)).mkdir()

        def row(i):
            name = f'archive ({i}).zip' if i else 'archive.zip'
            path = d / name if mode == 'numbered' else d / str(i) / 'archive.zip'
            return h.task_id(i), str(path), 'localhost', 'paused', 0, 0

        db.executemany(h.INSERT, map(row, range(n)))
        db.commit()
        db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchall()
        samples = {k: [] for k in exes}
        for trial in range(10):
            for label in list(exes)[::1 if trial % 2 else -1]:
                h.EXE = exes[label]
                data, ms, peak = add(env, d, 'archive.zip')
                name = f'archive ({n}).zip' if mode == 'numbered' else 'archive.zip'
                assert db.execute('SELECT path FROM jobs WHERE id=?', (data['id'],)).fetchone() == (str(d / name),)
                samples[label].append([ms, peak])
                db.execute('DELETE FROM jobs WHERE id=?', (data['id'],))
                db.commit()
        time.sleep(.6)
        stats = {k: list(map(median, zip(*v[1:]))) for k, v in samples.items()}
        print(mode, n, stats, flush=True)
        return dict(mode=mode, n=n, samples=samples, median_ms_peak_MiB=stats)


def clear_cost(label, random_ids, n=80000):
    import psutil
    with h.queue() as (env, db):
        rng = random.Random(20261226)

        def key(i):
            return str(uuid.UUID(int=rng.getrandbits(128), version=4)) if random_ids else h.task_id(i)

        db.executemany(h.INSERT, ((key(i), *h.task(i)[1:]) for i in range(n)))
        db.execute("INSERT INTO transfer_stats(id,active,requests,peak) SELECT id,0,5,3 FROM jobs NOT INDEXED")
        db.commit()
        db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchall()
        wal = Path(env['DLDM_HOME']) / 'DLDM' / 'queue.db-wal'
        start = time.monotonic()
        written = top = 0
        with subprocess.Popen([h.EXE, 'clear-all'], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as child:
            proc = psutil.Process(child.pid)
            while child.poll() is None:
                if wal.exists():
                    top = max(top, wal.stat().st_size)
                try:
                    written = proc.io_counters().write_bytes
                except psutil.NoSuchProcess:
                    break
                time.sleep(.01)
            raw, err = child.communicate(timeout=60)
            ms = (time.monotonic() - start) * 1000
            cpu, rss = h.usage(child)
        assert child.returncode == 0 and json.loads(raw)['changed'] == n, (raw, err)
        assert not db.execute("SELECT id FROM jobs LIMIT 1").fetchone()
        assert not db.execute("SELECT id FROM transfer_stats LIMIT 1").fetchone()
        stats = dict(label=label, random_ids=random_ids, n=n, ms=ms, cpu_ms=cpu, wal=top,
                     process_write=written, peak_MiB=rss)
        print(stats, flush=True)
        return stats


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--candidate', type=Path, default=h.EXE)
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--out', type=Path)
    args = parser.parse_args()
    if not __debug__ or bool(args.baseline) != bool(args.out):
        parser.error('Use assertions and provide --baseline and --out together')
    with tempfile.TemporaryDirectory(prefix='DLDM-queue3-') as tmp:
        exes = {}
        for label, path in [('before', args.baseline), ('after', args.candidate)]:
            if path:
                target = Path(tmp) / label / 'dldm.exe'
                target.parent.mkdir()
                shutil.copyfile(path, target)
                exes[label] = target
        h.EXE = exes['after']
        incarnations()
        alias_after_many()
        if args.out:
            result = dict(sha256={k: hashlib.sha256(p.read_bytes()).hexdigest() for k, p in exes.items()},
                          names=[], clear=[])
            for mode, n in [('numbered', 1000), ('numbered', 5000), ('directories', 1200), ('missing', 5000)]:
                result['names'].append(names(exes, mode, n))
            for i, random_ids in enumerate([False, True, True]):
                for label in list(exes)[::-1 if i % 2 else 1]:
                    h.EXE = exes[label]
                    result['clear'].append(clear_cost(label, random_ids))
            args.out.write_text(json.dumps(result, indent=2), encoding='utf8')


if __name__ == '__main__':
    main()
