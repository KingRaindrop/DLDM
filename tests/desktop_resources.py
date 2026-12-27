"""Windows release benchmark using a temporary queue.

Run from the repo root. These commands do not modify user downloads.
  python -B tests/desktop_resources.py --idle-check
  python -B tests/desktop_resources.py --tray-check
  python -B tests/desktop_resources.py --tray-check --cycles 5
  python -B tests/desktop_resources.py --steady
  python -B tests/desktop_resources.py --front-only
  python -B tests/desktop_resources.py --tray-only
  python -B tests/desktop_resources.py
The tray checks require a real notification icon and a fresh UI on restore.
Each measured transfer writes 6 GiB by default, then test files are cleaned up.
Requires psutil, pywin32 and an unlocked interactive desktop. Does not target
other DLDM instances. The two uncapped HTTP fixtures are local to 127.0.0.1.
"""
import argparse
from contextlib import closing, nullcontext
import ctypes
from ctypes import wintypes as wt
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import sqlite3
from statistics import mean
import subprocess
import tempfile
import threading
import time
import uuid

import psutil
import win32api
import win32con as wc
import win32event
import win32gui as gui
import win32job as job
import win32process as wp

import history

BUILD = Path(__file__).resolve().parents[1] / 'build'
BIN = BUILD / 'flutter'
MIB = 1024 ** 2
CORES = psutil.cpu_count()
CLOCK = time.perf_counter
PAYLOAD = os.urandom(256 * 1024)
USER = ctypes.windll.user32
USER.SetProcessDPIAware()
MAIN_CLASS = 'FLUTTER_RUNNER_WIN32_WINDOW'
TRAY_CLASS = 'DLDM_TRAY_WINDOW'
TRAY_MESSAGE = wc.WM_APP + 93
TRAY_ID = 1


class IconIdentifier(ctypes.Structure):
    _fields_ = [('cbSize', wt.DWORD), ('hWnd', wt.HWND), ('uID', wt.UINT),
                ('guidItem', wt.DWORD * 4)]


get_icon_rect = ctypes.windll.shell32.Shell_NotifyIconGetRect
get_icon_rect.argtypes = [ctypes.POINTER(IconIdentifier), ctypes.POINTER(wt.RECT)]
get_icon_rect.restype = ctypes.c_long


def tray_icon(hwnd):
    """Check Explorer independently of DLDM. An overflow icon may return S_FALSE."""
    identifier = IconIdentifier(ctypes.sizeof(IconIdentifier), hwnd, TRAY_ID)
    rect = wt.RECT()
    hr = get_icon_rect(ctypes.byref(identifier), ctypes.byref(rect))
    if hr >= 0:
        return dict(hr=hr, rect=[rect.left, rect.top, rect.right, rect.bottom])


def pump_for(seconds):
    """Dispatch callbacks on the simulated notification area's window thread."""
    end = CLOCK() + seconds
    while True:
        gui.PumpWaitingMessages()
        remaining = end - CLOCK()
        if remaining <= 0:
            return
        win32event.MsgWaitForMultipleObjects([], False, max(1, int(remaining * 1000)), wc.QS_ALLINPUT)


def until(predicate, timeout, what, *, pump=False):
    end = CLOCK() + timeout
    while CLOCK() < end:
        value = predicate()
        if value:
            return value
        if pump:
            pump_for(.08)
        else:
            gui.PumpWaitingMessages()
            time.sleep(.08)
    raise RuntimeError('Timed out waiting for ' + what)


class Source(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    timeout = 15

    def handle(self):
        try:
            super().handle()
        except (ConnectionError, TimeoutError):
            pass

    def log_message(self, *args):
        pass

    def do_GET(self):
        m = re.fullmatch(r'/(\d+)/(?:front|tray|control)\.bin', self.path)
        span = re.fullmatch(r'bytes=(\d+)-(\d+)', self.headers.get('Range', ''))
        if not m or not span:
            return self.send_error(400)
        size = int(m[1])
        start, end = map(int, span.groups())
        if not 0 <= start <= end < size:
            return self.send_error(416)
        try:
            self.send_response(206)
            self.send_header('Content-Length', str(end - start + 1))
            self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
            self.send_header('ETag', '"desktop-bench"')
            self.end_headers()
            # No delay, compression or token bucket. The same bytes at each
            # offset are returned on every Range request.
            block = memoryview(PAYLOAD)
            while start <= end:
                offset = start % len(block)
                chunk = block[offset:offset + end - start + 1]
                self.wfile.write(chunk)
                start += len(chunk)
        except (ConnectionError, TimeoutError):
            pass


class Group:
    """Assign prior to resume, so even detached CLI grandchildren are in scope."""
    def __init__(self, root, folder):
        self.env = dict(os.environ, DLDM_HOME=root, DLDM_DOWNLOADS=root)
        self.folder = folder
        self.cwd = folder
        self.handle = job.CreateJobObject(None, 'DLDM-test-' + str(uuid.uuid4()))
        cls = job.JobObjectExtendedLimitInformation
        info = job.QueryInformationJobObject(self.handle, cls)
        info['BasicLimitInformation']['LimitFlags'] |= job.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        job.SetInformationJobObject(self.handle, cls, info)
        self.cache = {}
        self.hwnd = None
        self.tray_hwnd = None

    def launch(self, *args):
        gui_app = not args
        exe = str(self.folder / ('DldmDesktop.exe' if gui_app else 'dldm.exe'))
        flags = wp.CREATE_UNICODE_ENVIRONMENT | wp.CREATE_SUSPENDED
        if not gui_app:
            flags |= wp.CREATE_NO_WINDOW
        startup = wp.STARTUPINFO()
        if 'DLDM_QA_DESKTOP' in self.env:
            startup.lpDesktop = self.env['DLDM_QA_DESKTOP']
        hp, ht, pid, _ = wp.CreateProcess(
            exe, subprocess.list2cmdline([exe, *args]), None, None, False,
            flags, self.env, str(self.cwd), startup)
        try:
            try:
                job.AssignProcessToJobObject(self.handle, hp)
                wp.ResumeThread(ht)
            except BaseException:
                wp.TerminateProcess(hp, 1)
                raise
            if gui_app:
                self.pid = pid
                return
            if win32event.WaitForSingleObject(hp, 12000) != wc.WAIT_OBJECT_0:
                raise RuntimeError('command timed out')
            if wp.GetExitCodeProcess(hp):
                raise RuntimeError('command failed: ' + args[0])
        finally:
            ht.Close()
            hp.Close()

    def cpu(self):
        data = job.QueryInformationJobObject(self.handle, job.JobObjectBasicAccountingInformation)
        return (data['TotalUserTime'] + data['TotalKernelTime']) / 10_000_000

    def processes(self):
        alive = job.QueryInformationJobObject(self.handle, job.JobObjectBasicProcessIdList)
        self.cache = {p: self.cache[p] for p in alive if p in self.cache}
        for pid in alive:
            try:
                if pid not in self.cache:
                    proc = psutil.Process(pid)
                    exe = proc.name().lower()
                    if exe == 'dldm.exe':
                        role = proc.cmdline()[1]
                    else:
                        role = {'dldmdesktop.exe': 'flutter', 'dldmtray.exe': 'tray'}.get(exe, exe)
                    self.cache[pid] = (role, proc)
                yield self.cache[pid]
            except (psutil.NoSuchProcess, IndexError):
                pass

    def roles(self):
        return sorted(r for r, _ in self.processes())

    def role_window(self, role, window_class, visible):
        pids = {proc.pid for name, proc in self.processes() if name == role}
        if not pids:
            return None
        handles = []

        def visit(hwnd, _):
            try:
                pid = wp.GetWindowThreadProcessId(hwnd)[1]
                if (pid in pids and gui.GetClassName(hwnd) == window_class and
                        bool(gui.IsWindowVisible(hwnd)) == visible):
                    handles.append((pid, hwnd))
            except gui.error:
                # A top-level window can disappear during enumeration.
                pass
            return True
        # A fresh desktop can have zero windows before Flutter's first frame.
        # EnumWindows returns false then, leaving the previous last-error value.
        win32api.SetLastError(0)
        try:
            gui.EnumWindows(visit, None)
        except gui.error as exc:
            if exc.winerror or 'DLDM_QA_DESKTOP' not in self.env:
                raise
            return None
        if len(handles) > 1:
            raise RuntimeError(f'Duplicate {role} windows in test job')
        return handles[0] if handles else None

    def window(self):
        result = self.role_window('flutter', MAIN_CLASS, True)
        if result:
            self.pid, self.hwnd = result
            return self.hwnd

    def visible(self):
        if not gui.IsWindow(self.hwnd) or wp.GetWindowThreadProcessId(self.hwnd)[1] != self.pid:
            raise RuntimeError('test UI exited unexpectedly')
        return bool(gui.IsWindowVisible(self.hwnd))

    def registered_icon(self):
        match = self.role_window('tray', TRAY_CLASS, False)
        if not match:
            return None
        self.tray_pid, self.tray_hwnd = match
        return tray_icon(self.tray_hwnd)

    def tray_resident(self):
        roles = self.roles()
        return roles.count('tray') == 1 and 'flutter' not in roles and 'view' not in roles

    def tray(self):
        assert self.visible()
        child = gui.GetWindow(self.hwnd, wc.GW_CHILD)
        assert wp.GetWindowThreadProcessId(child)[1] == self.pid
        # Send messages only to the test-owned HWND. No global key or mouse input.
        gui.PostMessage(self.hwnd, wc.WM_CLOSE, 0, 0)
        pump_for(.85)
        assert self.visible(), 'close prompt missing'
        _, _, width, height = gui.GetClientRect(child)
        scale = USER.GetDpiForWindow(child) / 96
        print('Close dialog', width, height, scale, gui.GetClassName(child), flush=True)
        # Cycle through the three controls in the close prompt.
        for vkey in (wc.VK_TAB, wc.VK_TAB, wc.VK_TAB):
            scan = 1 | (win32api.MapVirtualKey(vkey, 0) << 16)
            gui.PostMessage(child, wc.WM_KEYDOWN, vkey, scan)
            pump_for(.08)
            gui.PostMessage(child, wc.WM_KEYUP, vkey, scan | 0xC0000000)
            pump_for(.14)
        pump_for(.3)
        scan = 1 | (win32api.MapVirtualKey(wc.VK_RETURN, 0) << 16)
        started = CLOCK()
        gui.PostMessage(child, wc.WM_KEYDOWN, wc.VK_RETURN, scan)
        pump_for(.09)
        # The UI may already have exited on key-down.
        if gui.IsWindow(child) and wp.GetWindowThreadProcessId(child)[1] == self.pid:
            gui.PostMessage(child, wc.WM_KEYUP, wc.VK_RETURN, scan | 0xC0000000)
        icon = until(self.registered_icon, 10, 'tray registration for the test instance', pump=True)
        added = CLOCK() - started
        until(self.tray_resident, 10, 'Flutter and view exit after entering the tray')
        result = dict(icon=icon, tray_pid=self.tray_pid, ui_pid=self.pid,
                      registration_seconds=added, release_seconds=CLOCK() - started,
                      roles=self.roles())
        print('Native tray verified', result, flush=True)
        return result

    def restore(self):
        """Send the v4 left-click notification to the test-owned tray window."""
        assert self.tray_resident() and self.registered_icon()
        previous_pid = self.pid
        old_tray = self.tray_hwnd
        started = CLOCK()
        gui.PostMessage(old_tray, TRAY_MESSAGE, 0, win32api.MAKELONG(wc.WM_LBUTTONUP, TRAY_ID))
        until(self.window, 12, 'restored DLDM window')
        # Restored windows also stay behind the user's work. A minimized
        # window deliberately closes its view and cannot be a foreground sample.
        gui.SetWindowPos(self.hwnd, wc.HWND_BOTTOM, 0, 0, 0, 0,
                         wc.SWP_NOSIZE | wc.SWP_NOMOVE | wc.SWP_NOACTIVATE)
        first_frame = CLOCK() - started
        assert previous_pid != self.pid, 'Flutter was not relaunched'
        until(lambda: 'view' in self.roles() and 'tray' not in self.roles(),
              10, 'restored queue and tray exit')
        until(lambda: not tray_icon(old_tray), 5, 'tray icon removal')
        self.tray_hwnd = None
        result = dict(ui_pid=self.pid, window_seconds=first_frame,
                      restore_seconds=CLOCK() - started, roles=self.roles())
        print('Tray restore verified', result, flush=True)
        return result

    def finish(self):
        try:
            if self.tray_hwnd and self.tray_resident() and self.registered_icon():
                self.restore()
                time.sleep(1.5)
            if self.window() and self.visible():
                gui.PostMessage(self.hwnd, wc.WM_CLOSE, 0, 0)
                until(lambda: not self.roles(), 3, 'test exit')
        except Exception as err:
            print('Test cleanup:', err, flush=True)
        finally:
            # Only this test job. Never use names to kill processes.
            self.handle.Close()
            time.sleep(.4)


def submit(group, port, name, size, limit=0):
    url = f'http://127.0.0.1:{port}/{size}/{name}.bin'
    group.launch('add', url, '--name', name + '.bin', '--segments', '16', '--limit', str(limit))


def status(db):
    return db.execute("""SELECT jobs.id, state, done, size, rate, s.active, s.peak, s.requests,
        s.backoffs, error FROM jobs LEFT JOIN transfer_stats s USING(id)
        ORDER BY jobs.rowid DESC LIMIT 1""").fetchone()


def enter_tray(group, db, port, cycles=1):
    # Verify that the same worker makes progress across the handoff. This
    # short, rate-limited transfer ends before either tray measurement.
    submit(group, port, 'control', 8 * cycles * MIB, 512)
    until(lambda: status(db)['state'] == 'running', 8, 'control transfer')
    # The private notification-area receiver lives on the test thread.
    # Sleeping for five seconds can make Windows consider it unresponsive,
    # so keep dispatching native messages as we wait for the UI to stabilize.
    pump_for(5)
    print('Before hide', group.roles(), flush=True)
    worker, = [p.pid for role, p in group.processes() if role == 'worker']
    task = status(db)
    assert task['state'] == 'running'
    event = group.tray()
    snapshot = status(db)
    assert snapshot['id'] == task['id'] and snapshot['state'] == 'running'
    until(lambda: status(db)['done'] > snapshot['done'], 4, 'continued tray download')
    now = status(db)
    assert now['id'] == task['id']
    assert worker in [p.pid for role, p in group.processes() if role == 'worker']
    event.update(worker=worker, task_id=task['id'], before=task['done'], at_release=snapshot['done'],
                 after_release=now['done'])
    return event


def check_cycles(group, db, port, count):
    # Send the system minimize command to this process only. The HWND stays
    # alive and a fresh reader must replace the previous one on restore.
    old = {p.pid for role, p in group.processes() if role == 'view'}
    gui.PostMessage(group.hwnd, wc.WM_SYSCOMMAND, wc.SC_MINIMIZE, 0)
    until(lambda: gui.IsIconic(group.hwnd) and 'view' not in group.roles(),
          5, 'reader exit on taskbar minimize')
    gui.PostMessage(group.hwnd, wc.WM_SYSCOMMAND, wc.SC_RESTORE, 0)
    until(lambda: not gui.IsIconic(group.hwnd) and 'view' in group.roles(),
          5, 'reader restart after taskbar restore')
    assert old.isdisjoint(p.pid for _, p in group.processes())
    print('Taskbar minimize released the reader and restore recreated it', flush=True)
    event = enter_tray(group, db, port, count)
    samples = []
    for i in range(count):
        if i:
            group.tray()
        snapshot = status(db)
        until(lambda: status(db)['done'] > snapshot['done'], 4, 'tray progress')
        row = observe(group, db, True, True)
        assert row['task']['id'] == event['task_id']
        assert str(event['worker']) in row['processes']
        samples.append(row)
        group.restore()
        resumed = status(db)
        assert resumed['id'] == event['task_id'] and resumed['state'] == 'running'
        until(lambda: status(db)['done'] > resumed['done'], 4, 'restore progress')
        time.sleep(.55)
        row = observe(group, db, True, False)
        assert str(event['worker']) in row['processes']
        samples.append(row)
        print('Worker survived cycle', i + 1, event['worker'], row['task']['done'], flush=True)
    (BUILD / 'desktop-tray-cycles.json').write_text(json.dumps(samples, indent=2), encoding='utf8')


def observe(group, db, active, tray, minimized=False, allow_starting_view=False):
    start = CLOCK()
    cpu = group.cpu()
    parts = {}
    for role, proc in group.processes():
        with proc.oneshot():
            io = proc.io_counters()
            info = proc.memory_full_info()
            usage = proc.cpu_times()
            parts[str(proc.pid)] = dict(
                role=role, cpu=usage.system + usage.user, uss=info.uss / MIB,
                rss=info.rss / MIB, private=info.private / MIB,
                threads=proc.num_threads(), handles=proc.num_handles(),
                writes=io.write_bytes, reads=io.read_bytes,
                write_ops=io.write_count, read_ops=io.read_count)
    roles = [p['role'] for p in parts.values()]
    assert roles.count('worker') == int(active), roles
    assert roles.count('flutter') == int(not tray)
    readers = (0,) if tray or minimized else (1,) if active and not allow_starting_view else (0, 1)
    assert roles.count('view') in readers, (
        roles, 'tray' if tray else ('minimized' if gui.IsIconic(group.hwnd) else 'foreground'))
    assert roles.count('tray') == int(tray), roles
    if tray:
        assert str(group.tray_pid) in parts
        assert wp.GetWindowThreadProcessId(group.tray_hwnd)[1] == group.tray_pid
        assert not gui.IsWindowVisible(group.tray_hwnd)
    else:
        assert str(group.pid) in parts and group.visible() and bool(gui.IsIconic(group.hwnd)) == minimized
    row = status(db) if active else None
    result = dict(time=start, cpu=cpu, processes=parts,
                  visible=not tray and not minimized, minimized=minimized, native_tray=tray)
    if row:
        result['task'] = dict(row)
    return result


def summary(rows, rate=0):
    elapsed = rows[-1]['time'] - rows[0]['time']
    def pct(a, b):
        return (b['cpu'] - a['cpu']) * 100 / (b['time'] - a['time']) / CORES
    cpus = [pct(a,b) for a,b in zip(rows, rows[4:])]
    results = dict(seconds=elapsed, samples=len(rows), cpu=pct(rows[0], rows[-1]),
                   peak_cpu_1s=max(cpus), process={})
    for name in ('uss', 'rss', 'private', 'threads', 'handles'):
        values = [sum(data[name] for data in r['processes'].values()) for r in rows]
        results[name] = mean(values)
        results['peak_'+name] = max(values)
    for pid, part in rows[0]['processes'].items():
        assert all(pid in r['processes'] for r in rows)
        results['process'][pid] = dict(role=part['role'],
            cpu=(rows[-1]['processes'][pid]['cpu']-part['cpu'])*100/elapsed/CORES,
            uss=mean(r['processes'][pid]['uss'] for r in rows),
            rss=mean(r['processes'][pid]['rss'] for r in rows))
    # Includes handles for network, input/output pipes and SQLite.
    # These counters are not physical SSD sector counts.
    for key in ('reads','writes','read_ops','write_ops'):
        results[key] = sum(rows[-1]['processes'][pid][key] - data[key]
                           for pid, data in rows[0]['processes'].items())
    if 'task' in rows[0]:
        t = [r['task'] for r in rows]
        assert all(r['state']=='running' and r['rate']==rate and r['id']==t[0]['id'] for r in t)
        results.update(done_mib=(t[-1]['done']-t[0]['done'])/MIB,
                       mean_lanes=mean(v['active'] for v in t),
                       peak_lanes=t[-1]['peak'], requests=t[-1]['requests']-t[0]['requests'],
                       backoffs=t[-1]['backoffs'])
        results['mib_s'] = results['done_mib']/elapsed
    return results


def benchmark(args, group, db, port):
    report = dict(cpu_logical=CORES, ram_gib=psutil.virtual_memory().total / 1024**3,
                  file_mib=args.mib, queue_history=50000, measurements={})
    suffix = ('front-' if args.front_only else 'tray-' if args.tray_only else
              'soak-' if args.soak else 'idle-' if args.idle_check else 'steady-' if args.steady else '')
    output = BUILD / f'desktop-optimized-{suffix}resources.json'

    def save():
        output.write_text(json.dumps(report, indent=2), encoding='utf8')

    def measure(key, seconds=12, active=False):
        rows = []
        tray = key.startswith('tray')
        # Keep Explorer calls out of the measured interval.
        if tray:
            assert group.registered_icon(), 'Missing icon before ' + key
        start = CLOCK()
        for i in range(seconds * 4 + 1):
            time.sleep(max(0, start + i * .25 - CLOCK()))
            if active and status(db)['state'] != 'running':
                break
            gui.PumpWaitingMessages()
            row = observe(group, db, active, tray, minimized=args.soak)
            if active and row['task']['state'] != 'running':
                break
            rows.append(row)
        if tray:
            assert group.registered_icon(), 'Missing icon after ' + key
        if len(rows) < 5:
            raise RuntimeError(f'Insufficient samples for {key}: {len(rows)}')
        stats = summary(rows, 100 * MIB if args.steady else MIB if args.soak else 0)
        report['measurements'][key] = dict(summary=stats, samples=rows)
        print(key, json.dumps(stats), flush=True)
        save()
        return stats

    def full(name):
        # Keep the workload small during the idle UI's initial poll. Both
        # DLDM's limit and all server pacing are absent in the timed window.
        size = args.mib * MIB
        submit(group, port, name, size, 1024)
        until(lambda: status(db)['state'] == 'running', 8, name + ' worker')
        time.sleep(4.2)
        row = status(db)
        assert row['rate'] == MIB and row['state'] == 'running'
        group.launch('limit', row['id'], '0')
        until(lambda: status(db)['rate'] == 0 and status(db)['done'] > 64 * MIB,
              8, 'unthrottled progress')
        time.sleep(.25)
        stats = measure(name + '_download', seconds=15, active=True)
        until(lambda: status(db)['state'] != 'running', 65, 'completion')
        task = status(db)
        assert task['state'] == 'completed' and task['done'] == task['size'] == size, dict(task)
        assert (Path(group.env['DLDM_DOWNLOADS']) / (name + '.bin')).stat().st_size == size
        assert stats['peak_lanes'] > 1 and stats['mean_lanes'] > 1
        stats['complete_bytes'] = size
        stats['total_requests'] = task['requests']
        save()
        until(lambda: 'worker' not in group.roles(), 5, 'worker exit')
        time.sleep(2.7)

    if not args.tray_only and not args.steady and not args.soak:
        measure('front_empty', seconds=4 if args.idle_check else 12)
    db.execute('BEGIN')
    db.executemany(history.INSERT, (history.task(i) for i in range(50000)))
    db.commit()
    # This fixture bypasses the native command that normally signals the UI.
    gui.PostMessage(group.hwnd, gui.RegisterWindowMessage("DLDM.QueueChanged.v1"), 0, 0)
    time.sleep(5)
    if args.soak:
        size = 136 * MIB
        report.update(file_mib=136, limit_mib_s=1)
        submit(group, port, 'control', size, 1024)
        until(lambda: status(db)['state'] == 'running', 10, 'slow transfer')
        time.sleep(5)
        gui.PostMessage(group.hwnd, wc.WM_SYSCOMMAND, wc.SC_MINIMIZE, 0)
        until(lambda: gui.IsIconic(group.hwnd) and 'view' not in group.roles(), 6, 'taskbar minimized')
        time.sleep(1)
        stats = measure('minimized_download', seconds=120, active=True)
        assert stats['seconds'] > 119 and .95 <= stats['mib_s'] <= 1.05
        rows = report['measurements']['minimized_download']['samples']
        for key in ('uss', 'private', 'threads'):
            values = [sum(p[key] for p in row['processes'].values()) for row in rows]
            stats[key+'_first30'] = mean(values[:120])
            stats[key+'_last30'] = mean(values[-120:])
        group.launch('limit', status(db)['id'], '0')
        until(lambda: status(db)['state'] == 'completed', 30, 'slow completion')
        assert status(db)['done'] == size
        until(lambda: 'worker' not in group.roles(), 8, 'slow worker exit')
        save()
        gui.PostMessage(group.hwnd, wc.WM_SYSCOMMAND, wc.SC_RESTORE, 0)
        until(lambda: 'view' in group.roles(), 8, 'restored after soak')
        time.sleep(1)
        return
    if args.steady:
        # A single rate-capped job controls for the throughput difference of
        # the two uncapped runs. All phases must share one task and worker.
        size = args.mib * MIB
        report['limit_mib_s'] = 100
        submit(group, port, 'control', size, 100 * 1024)
        until(lambda: status(db)['state'] == 'running', 10, 'steady transfer')
        task = status(db)['id']
        time.sleep(5)
        worker, = [p.pid for role, p in group.processes() if role == 'worker']
        for phase in ('front_download', 'tray_download', 'restored_download'):
            if phase == 'tray_download':
                report['tray_entry'] = group.tray()
                time.sleep(1)
            elif phase == 'restored_download':
                report['restore'] = group.restore()
                time.sleep(2)
            stats = measure(phase, seconds=12, active=True)
            assert stats['seconds'] > 11 and str(worker) in stats['process']
            # The adaptive scheduler may drop to one lane once it can
            # sustain the cap. Compare throughput at the specified limit.
            assert 90 <= stats['mib_s'] <= 110 and status(db)['id'] == task
        until(lambda: status(db)['state'] != 'running', 90, 'steady completion')
        done = status(db)
        assert done['state'] == 'completed' and done['done'] == done['size'] == size
        assert (Path(group.env['DLDM_DOWNLOADS']) / 'control.bin').stat().st_size == size
        report['complete_bytes'] = size
        save()
        until(lambda: 'worker' not in group.roles(), 8, 'steady worker exit')
        time.sleep(2)
        measure('restored_idle', seconds=10)
        print('Steady transfer passed', output, flush=True)
        return
    if not args.tray_only:
        measure('front_idle', seconds=4 if args.idle_check else 12)
        if args.idle_check:
            print('Results written to', output)
            return
        full('front')
    if args.front_only:
        print('Results written to', output)
        return
    report['tray_entry'] = enter_tray(group, db, port)
    report['tray_mode'] = 'native'
    hidden = CLOCK()
    save()
    until(lambda: status(db)['state'] == 'completed', 25, 'tray helper complete')
    until(lambda: 'worker' not in group.roles(), 5, 'tray helper exit')
    # As in the baseline run, observe after the 30-second idle timer.
    time.sleep(max(0, 32 - (CLOCK() - hidden)))
    report['after_hide_seconds'] = CLOCK() - hidden
    report['after_hide_roles'] = group.roles()
    print('After hide:', report['after_hide_seconds'], report['after_hide_roles'], flush=True)
    measure('tray_before_download', seconds=8)
    full('tray')
    measure('tray_idle', seconds=15)
    report['restore'] = group.restore()
    until(lambda: 'worker' not in group.roles(), 6, 'restored worker exit')
    time.sleep(2.7)
    measure('restored_idle', seconds=8)
    print('Results written to', output, flush=True)


def run(args):
    files = 0 if args.tray_check or args.idle_check else 1 if args.tray_only or args.front_only or args.steady else 2
    required = ((136 if args.soak else files * args.mib) + 1024) * MIB
    if psutil.disk_usage(str(BUILD)).free < required:
        raise RuntimeError('Insufficient test disk space')
    fixture = nullcontext() if args.idle_check else ThreadingHTTPServer(('127.0.0.1', 0), Source)
    with tempfile.TemporaryDirectory(prefix='dldm-perf-', dir=BUILD) as root, fixture as server:
        port = None
        if server:
            port = server.server_port
            threading.Thread(target=server.serve_forever, daemon=True).start()
        group = Group(root, args.bin_dir.resolve())
        try:
            group.launch()
            until(group.window, 10, 'DLDM window')
            # Keep the test window open without covering the user's work.
            gui.SetWindowPos(group.hwnd, wc.HWND_BOTTOM, 0, 0, 0, 0,
                             wc.SWP_NOSIZE | wc.SWP_NOMOVE | wc.SWP_NOACTIVATE)
            until(lambda: (Path(root) / 'DLDM' / 'queue.db').is_file() and 'worker' not in group.roles(), 12, 'query database')
            time.sleep(4.7)
            print('Ready', group.roles(), group.cpu(), 'visible', group.visible(),
                  'iconic', bool(gui.IsIconic(group.hwnd)), flush=True)
            dbfile = Path(root) / 'DLDM' / 'queue.db'
            assert dbfile.is_file()
            with closing(sqlite3.connect(dbfile, isolation_level=None)) as db:
                db.row_factory = sqlite3.Row
                if args.tray_check:
                    try:
                        check_cycles(group, db, port, args.cycles)
                    finally:
                        group.launch('pause-all')
                        time.sleep(2.2)
                    return
                benchmark(args, group, db, port)
        except Exception:
            print("Test roles at interruption", group.roles(), flush=True)
            records = Path(root) / "DLDM"
            for name in ("desktop.session", "tray.session", "diagnostics.txt",
                         "desktop-crash.txt", "worker-crash.txt", "tray-crash.txt"):
                if (records/name).exists():
                    try:
                        print("Test diagnostic", name, (records/name).read_bytes()[:192], flush=True)
                    except OSError as error:
                        print("Test marker is locked", name, error.winerror, flush=True)
            raise
        finally:
            group.finish()
            if server:
                server.shutdown()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument('--front-only', action='store_true')
    modes.add_argument('--idle-check', action='store_true', help='short idle runs without downloads')
    modes.add_argument('--tray-check', action='store_true', help='verify native tray handoff and restore on an 8 MiB job')
    modes.add_argument('--tray-only', action='store_true')
    modes.add_argument('--soak', action='store_true', help='2-minute 1 MiB/s memory stability check')
    modes.add_argument('--steady', action='store_true', help='single 100 MiB/s job across UI transitions')
    parser.add_argument('--cycles', type=int, default=1, help='tray handoffs on the same 8 MiB per cycle test job')
    parser.add_argument('--bin-dir', type=Path, default=BIN, help='DLDM release folder (default: build/flutter)')
    parser.add_argument('--mib', type=int, default=6144)
    parser.add_argument('--out-dir', type=Path, help='directory for isolated results and temporary queue')
    args = parser.parse_args()
    if args.out_dir:
        BUILD = args.out_dir.resolve()
        BUILD.mkdir(exist_ok=True, parents=True)
    if args.steady and args.mib < 6144:
        parser.error('--steady needs a file of at least 6144 MiB')
    if not 1 <= args.cycles <= 20 or (args.cycles != 1 and not args.tray_check):
        parser.error('--cycles requires --tray-check and accepts 1 to 20')
    if args.mib < 256:
        parser.error('--mib must be at least 256 to allow for warmup')
    if not __debug__:
        parser.error('Enable assertions when running this test')
    run(args)
