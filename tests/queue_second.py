"""Queue correctness and optional repeatable before/after benchmarks.

python -B tests/queue_second.py
python -B tests/queue_second.py --baseline build/review18/baseline/dldm.exe --out build/review18/queue-second.json
"""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
from statistics import median
import subprocess
import tempfile
import time

import history as h


def call(env, *args, ok=True):
    start = time.perf_counter()
    with subprocess.Popen([h.EXE, *args], env=env, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW) as child:
        data, _ = child.communicate(timeout=30)
        ms = 1000 * (time.perf_counter() - start)
        _, peak = h.usage(child)
        response = json.loads(data)
        assert response['ok'] == (child.returncode == 0), response
        if ok is not None:
            assert response['ok'] == ok, response
        return response, ms, peak


def add(env, folder, name):
    return call(env, 'add', 'http://127.0.0.1:1/synthetic', '--dir', folder, '--name', name)


def reservations():
    with h.queue() as (env, db):
        folder = Path(env['DLDM_DOWNLOADS']) / 'Long directory name with spaces'
        folder.mkdir()
        other = folder / 'other'
        other.mkdir()
        # Emulate an older writer which does not know about the new key.
        db.execute(h.INSERT, (h.task_id(1), str(folder / 'École.zip'), 'localhost', 'paused', 0, 0))
        db.commit()
        short = ctypes.create_unicode_buffer(512)
        size = ctypes.windll.kernel32.GetShortPathNameW(str(folder), short, len(short))
        alias = Path(short.value) if 0 < size < len(short) else folder
        assert folder.samefile(alias)
        marker = folder / 'Case'
        marker.write_bytes(b'case')
        sensitive = not (folder / 'case').exists()

        def expect(directory, wanted, actual):
            job = add(env, directory, wanted)[0]['id']
            name, = db.execute("SELECT path FROM jobs WHERE id=?", (job,)).fetchone()
            assert Path(name).name == actual, (name, actual)
            return job

        key = expect(alias, 'École.zip', 'École (1).zip')
        expect(other, 'École.zip', 'École.zip')
        expect(folder, 'école.zip', 'école.zip' if sensitive else 'école (2).zip')
        db.execute('UPDATE jobs SET path=? WHERE id=?', (str(folder / 'rename.bin'), key))
        db.commit()
        expect(alias, 'rename.bin', 'rename (1).bin')
        db.execute("UPDATE jobs SET state='canceled' WHERE id=?", (key,))
        db.commit()
        expect(folder, 'rename.bin', 'rename.bin')
        assert db.execute('PRAGMA integrity_check').fetchone() == ('ok',)
        print('PASS active Unicode reservations, renames and distinct folders. Short alias tested:', alias != folder)
        time.sleep(.6)


def limit_guard():
    with h.queue() as (env, db):
        key = h.task_id(1)
        db.execute(h.INSERT, h.task(1, 'paused'))
        db.commit()
        call(env, 'limit', key, '10', '--if-rate', '0')
        call(env, 'limit', key, '20')
        out = call(env, 'limit', key, '15', '--if-rate', '10', ok=False)[0]
        assert out['error'] == 'Rate changed. Refresh and try again.'
        assert db.execute("SELECT rate FROM jobs").fetchone() == (20480,)
        call(env, 'limit', key, '0', '--if-rate', '20')
        assert db.execute("SELECT rate FROM jobs").fetchone() == (0,)
        print('PASS stale rate refused, explicit CLI override and guarded unlimited')


def sparse(n=5000, first=0):
    with h.queue() as (env, db), h.view(env) as child:
        db.executemany(h.INSERT, (h.task(i, name=f"{i}." + ('zip' if first <= i < first+20 else 'bin'))
                                  for i in range(n)))
        db.execute('UPDATE jobs SET secret=zeroblob(512),effective=zeroblob(512)')
        db.commit()
        data = h.request(child, search='.zip')[0]
        ids = list(range(first+19, first-1, -1))
        assert data['matched'] == len(ids)
        samples = {'miss_ms': [], 'hit_ms': []}
        for i in range(22):
            if i % 2:
                ids.insert(0, n+i)
            db.execute(h.INSERT, h.task(n+i, name=f"{i}." + ('zip' if i % 2 else 'bin')))
            db.commit()
            start = time.perf_counter()
            data = h.request(child, search='.zip')[0]
            samples['hit_ms' if i % 2 else 'miss_ms'].append(1000 * (time.perf_counter()-start))
            assert data['matched'] == len(ids)
            if 'tasks' in data:
                assert [t['id'] for t in data['tasks']] == list(map(h.task_id, ids))
            else:
                assert i % 2 == 0 and data['updates'] == []
        begin = n+22
        for count in (18, 1, 1, 125):
            db.executemany(h.INSERT, (h.task(i) for i in range(begin, begin+count)))
            ids[:0] = range(begin+count-1, begin-1, -1)
            db.commit()
            begin += count
            for page in [0, 1, 4, 0]:
                data = h.request(child, search='.zip', page=page)[0]
                before = min(page, (len(ids)-1)//50) * 50
                assert [t['id'] for t in data['tasks']] == list(map(h.task_id, ids[before:before+50]))
        return {key: values[1:] for key, values in samples.items()}


def clear(n, baseline=False):
    with h.queue() as (env, db):
        db.executemany(h.INSERT, (h.task(i) for i in range(n)))
        db.execute("INSERT INTO transfer_stats(id) SELECT id FROM jobs")
        db.executemany(h.INSERT, (h.task(i, 'paused') for i in (n, n+1)))
        db.commit()
        db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchall()
        start = time.perf_counter()
        with subprocess.Popen([h.EXE, 'clear-all'], env=env, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as p:
            # First batch is visible before control in the new implementation.
            # Test data must not depend on which CLI happens to start faster.
            until = start + (0.12 if baseline else 5)
            while time.perf_counter() < until and p.poll() is None:
                if not db.execute('SELECT 1 FROM jobs WHERE rowid=1').fetchone():
                    break
                time.sleep(.005)
            during = p.poll() is None
            response, ms, _ = call(env, 'limit', h.task_id(n), '42', ok=None)
            if baseline:
                # Old versions may keep the only writer locked after the
                # timed-out control. Let them finish before issuing writes.
                p.wait(timeout=100)
            else:
                assert response['ok'], response
                # Reuse a high rowid that the snapshot remembers. Neither
                # this new record nor a resumed job is eligible for deletion.
                if p.poll() is None and db.execute("SELECT 1 FROM jobs WHERE rowid=?", (n,)).fetchone():
                    db.execute("BEGIN IMMEDIATE")
                    if db.execute("DELETE FROM jobs WHERE rowid=?", (n,)).rowcount:
                        db.execute("DELETE FROM transfer_stats WHERE id=?", (h.task_id(n-1),))
                        db.execute(h.INSERT.replace("jobs(id,", "jobs(rowid,id,").replace("VALUES (?", "VALUES (?,?"),
                                   (n, *h.task(n+3)))
                        db.execute("UPDATE jobs SET state='queued' WHERE rowid=?", (n-1,))
                    db.commit()
            db.execute("UPDATE jobs SET state='completed' WHERE id=?", (h.task_id(n+1),))
            db.execute(h.INSERT, h.task(n+2))
            db.commit()
            data, err = p.communicate(timeout=100)
            elapsed = time.perf_counter()-start
            extra = db.execute("SELECT id,state FROM jobs WHERE rowid<=? ORDER BY rowid", (n,)).fetchall()
            if extra:
                assert extra == [(h.task_id(n-2), 'queued'), (h.task_id(n+3), 'completed')]
            assert p.returncode == 0 and json.loads(data)['changed'] == n-len(extra), (data, err)
        assert db.execute("SELECT count(*) FROM transfer_stats").fetchone() == (int(bool(extra)),)
        assert db.execute("SELECT id,state FROM jobs ORDER BY rowid").fetchall() == extra + [
            (h.task_id(n), 'paused'), (h.task_id(n+1), 'completed'), (h.task_id(n+2), 'completed')]
        assert db.execute("SELECT sum(n) FROM queue_counts").fetchone() == (3+len(extra),)
        assert db.execute('SELECT rate FROM jobs WHERE id=?', (h.task_id(n),)).fetchone()[0] == (
            43008 if response['ok'] else None)
        return dict(n=n, seconds=elapsed, control_ms=ms, concurrent=during,
                    protected_reused_row=bool(extra), status=response.get('error', 'ok'))


def enqueue_cost(n, state, same, exes):
    h.EXE = exes['before']
    with h.queue() as (env, db):
        d = Path(env['DLDM_DOWNLOADS'])
        other = d / 'other'
        other.mkdir()
        folder = d if same else other
        db.executemany(h.INSERT, ((h.task_id(i), str(folder / f'Archive-{i:06d}.zip'), 'example.invalid',
                                  state, 0, 0) for i in range(n)))
        db.commit()
        db.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchall()
        samples = {k: [] for k in exes}
        for i in range(8):
            for label in list(exes)[::(-1 if i%2 else 1)]:
                h.EXE = exes[label]
                result, ms, peak = add(env, d, f'new-{label}-{i}.bin')
                samples[label].append((ms, peak))
                db.execute("DELETE FROM jobs WHERE id=?", (result['id'],))
                db.commit()
        time.sleep(.6)
        return dict(count=n, state=state, same=same, samples=samples,
                    median_ms_peak_MiB={k: list(map(median, zip(*v[1:]))) for k,v in samples.items()})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--candidate', type=Path, default=h.EXE)
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--out', type=Path)
    args = parser.parse_args()
    assert __debug__ and bool(args.baseline) == bool(args.out)
    with tempfile.TemporaryDirectory(prefix='DLDM-queue-') as tmp:
        exes = {}
        for label, path in [('before', args.baseline), ('after', args.candidate)]:
            if path:
                target = Path(tmp) / label / 'dldm.exe'
                target.parent.mkdir()
                shutil.copyfile(path, target)
                exes[label] = target
        h.EXE = exes['after']
        reservations()
        limit_guard()
        print('PASS sparse append and page boundaries', median(sparse()['hit_ms']), flush=True)
        if not args.out:
            print('PASS snapshot clear, concurrent controls, finishing and new jobs', clear(50000))
            return
        report = dict(sha256={k: hashlib.sha256(v.read_bytes()).hexdigest() for k, v in exes.items()},
                      add=[], sparse={}, clear={})
        for n, state, same in [(50000, 'completed', True), (10000, 'paused', True),
                               (50000, 'paused', True), (50000, 'paused', False)]:
            row = enqueue_cost(n, state, same, exes)
            print('add', n, state, same, row['median_ms_peak_MiB'], flush=True)
            report['add'].append(row)
        for label, exe in exes.items():
            h.EXE = exe
            hits = {k: sparse(50000, first) for k, first in [('oldest', 0), ('newest', 49980)]}
            report['sparse'][label] = hits
            print(label, {k: median(row['hit_ms']) for k,row in hits.items()}, flush=True)
            report['clear'][label] = [clear(n, label=='before') for n in (50000, 150000, 400000)]
            print(label, report['clear'][label], flush=True)
            args.out.write_text(json.dumps(report, indent=2), encoding='utf8')


if __name__ == '__main__':
    main()
