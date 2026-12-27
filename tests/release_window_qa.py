"""DLDM Windows release acceptance tests. Defaults to the pinned 0.5.1 archive.

Run from project root with:
  python -B tests/release_window_qa.py
  python -B tests/release_window_qa.py --multi
  python -B tests/release_window_qa.py --overlap
  python -B tests/release_window_qa.py --third
  python -B tests/release_window_qa.py --fourth

Set DLDM_QA_ZIP, DLDM_QA_SHA256, DLDM_QA_OUT together to test a candidate.

Only starts the pinned portable build in temporary extractions, with private
profiles and a loopback source. No global input, no registry changes. All
window commands target test-owned HWNDs. Exit 1 reports a behavioral failure.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager, ExitStack
from functools import partial
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import threading
import time
import zipfile

import desktop_resources as b
from desktop_resources import gui, wc, wp
from qa_desktop import native_context

ROOT = Path(__file__).resolve().parents[1]
ZIP = Path(os.environ.get('DLDM_QA_ZIP', ROOT / 'release' / 'DLDM-0.5.1-Portable-x64.zip'))
PIN = os.environ.get('DLDM_QA_SHA256',
    '5f52ca89ac2e5e4f75a31e11aa20309724edcd5ac24052ae4b1431f78a701214').lower()
OUT = Path(os.environ.get('DLDM_QA_OUT', ROOT / 'build' / 'qa-051')) / 'window'


class Window(b.Group):
    def start(self, on_visible=None):
        path = str(self.folder / 'DldmDesktop.exe')
        si = wp.STARTUPINFO()
        si.dwFlags = wc.STARTF_USESHOWWINDOW
        si.wShowWindow = wc.SW_SHOWNOACTIVATE
        process, thread, self.pid, _ = wp.CreateProcess(
            path, subprocess.list2cmdline([path]), None, None, False,
            wp.CREATE_UNICODE_ENVIRONMENT | wp.CREATE_SUSPENDED,
            self.env, str(self.folder), si)
        self.process = process
        try:
            b.job.AssignProcessToJobObject(self.handle, process)
            wp.ResumeThread(thread)
        except Exception:
            wp.TerminateProcess(process, 1)
            raise
        finally:
            thread.Close()
        b.until(self.window, 15, 'test UI')
        self.own()
        if on_visible:
            on_visible()
        gui.SetWindowText(self.hwnd, 'DLDM QA ' + str(self.pid))
        x = b.win32api.GetSystemMetrics(wc.SM_XVIRTUALSCREEN) + b.win32api.GetSystemMetrics(wc.SM_CXVIRTUALSCREEN)
        gui.SetWindowPos(self.hwnd, wc.HWND_BOTTOM, x + 24, 0, 0, 0, wc.SWP_NOSIZE | wc.SWP_NOACTIVATE)
        b.until(lambda: (Path(self.env['DLDM_HOME'])/'DLDM'/'queue.db').is_file(),
                10, 'private queue initialization')
        time.sleep(2.1)
        b.until(lambda: self.roles()==['flutter'], 10, 'idle UI')
        time.sleep(.4)
        self.own()

    def own(self):
        assert self.window() and self.visible() and wp.GetWindowThreadProcessId(self.hwnd)[1] == self.pid

    def post(self, msg, param):
        self.own()
        gui.PostMessage(self.hwnd, msg, param, 0)

    def minimized(self):
        self.own()
        return bool(gui.IsIconic(self.hwnd))

    def minimize(self):
        self.own()
        gui.ShowWindow(self.hwnd, wc.SW_SHOWMINNOACTIVE)
        b.until(lambda: self.minimized() and 'view' not in self.roles(), 6, 'minimized reader exit')
        time.sleep(.25)

    def restore(self):
        self.own()
        gui.ShowWindow(self.hwnd, wc.SW_SHOWNOACTIVATE)
        b.until(lambda: not self.minimized(), 4, 'restore')

    def dismiss(self):
        self.own()
        child = gui.GetWindow(self.hwnd, wc.GW_CHILD)
        assert wp.GetWindowThreadProcessId(child)[1] == self.pid
        scan = 1 | (b.win32api.MapVirtualKey(wc.VK_ESCAPE, 0) << 16)
        gui.PostMessage(child, wc.WM_KEYDOWN, wc.VK_ESCAPE, scan)
        time.sleep(.1)
        if gui.IsWindow(child) and wp.GetWindowThreadProcessId(child)[1] == self.pid:
            gui.PostMessage(child, wc.WM_KEYUP, wc.VK_ESCAPE, scan | 0xC0000000)
        time.sleep(.55)

    def exit_code(self):
        return wp.GetExitCodeProcess(self.process) if b.win32event.WaitForSingleObject(
            self.process, 0) == wc.WAIT_OBJECT_0 else None

    def close(self):
        if self.exit_code() is None:
            self.post(wc.WM_CLOSE, 0)
        b.until(lambda: self.exit_code() is not None, 6, 'window exit')
        assert self.exit_code() == 0

    def dispose(self):
        try:
            if self.roles():
                b.job.TerminateJobObject(self.handle, 13)
                b.until(lambda: not self.roles(), 10, 'test job exit')
            # Wait for file cleanup here. The overlap test starts replacement
            # windows while the interrupted process is still in this context.
            if hasattr(self, 'process'):
                b.until(lambda: self.exit_code() is not None, 10, 'test UI process exit')
        finally:
            if hasattr(self, 'process'):
                self.process.Close()
            self.handle.Close()
            time.sleep(.4)


@contextmanager
def instance(app, base, on_visible=None):
    profile = base / 'profile'
    profile.mkdir(exist_ok=True)
    g = Window(str(base), app)
    g.env['LOCALAPPDATA'] = str(profile)
    try:
        g.start(on_visible)
        yield g
    finally:
        g.dispose()


def closing_case(app, port, scenario):
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-close-') as tmp:
        root = Path(tmp)
        home = root / 'DLDM'
        with instance(app,root) as g, closing(sqlite3.connect(home / 'queue.db', isolation_level=None)) as db:
            db.row_factory = sqlite3.Row
            assert (home/'desktop.session').exists()
            if scenario in ('hidden_add', 'hidden_add_restore'):
                g.minimize()
            else:
                assert not g.minimized()
            b.submit(g,port,'control',16*b.MIB,512)
            b.until(lambda: b.status(db)['state']=='running' and b.status(db)['done']>0, 8, 'active transfer')
            if scenario == 'hidden_add_restore':
                g.restore()
            if scenario != 'hidden_add':
                b.until(lambda: 'view' in g.roles(), 6, 'active view')
                time.sleep(.7)
                if scenario == 'active_minimize':
                    g.minimize()
            time.sleep(.8)
            expected_hidden = scenario in ('hidden_add','active_minimize')
            assert g.minimized()==expected_hidden
            before = b.status(db)
            assert before['state']=='running'
            result = dict(scenario=scenario, pid=g.pid, before_roles=g.roles(),
                          before_minimized=g.minimized(), before_done=before['done'])
            g.post(wc.WM_SYSCOMMAND,wc.SC_CLOSE)
            time.sleep(1.7)
            after = b.status(db)
            result.update(exit_code=g.exit_code(), after_roles=g.roles(), after_done=after['done'],
                          state=after['state'], marker=(home/'desktop.session').is_file())
            assert after['state']=='running' and after['done']>before['done']
            if g.exit_code() is None:
                result['after_minimized']=g.minimized()
                if g.minimized():
                    g.restore()
                g.dismiss()
            g.launch('cancel',after['id'])
            b.until(lambda: 'worker' not in g.roles(),10,'test worker shutdown')
            b.until(lambda: 'view' not in g.roles(), 10, 'idle reader exit')
            if g.exit_code() is None:
                g.close()
            result['diagnostics']=[p.name for p in home.glob('*.txt')]
            result['passed']=(result['exit_code'] is None and not result['after_minimized']
                              and result['marker'] and not result['diagnostics']
                              and not (home/'desktop.session').exists())
            return result


def concurrent_windows(app):
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-windows-') as tmp:
        base = Path(tmp)
        marker = base/'DLDM'/'desktop.session'
        with instance(app,base) as first, instance(app,base) as second:
            assert marker.exists()
            first.close()
            time.sleep(.8)
            second.own()
            result = dict(scenario='concurrent_windows',first_pid=first.pid,second_pid=second.pid,
                          first_exit=first.exit_code(), second_alive=second.exit_code() is None,
                          second_marker=marker.exists())
            second.close()
            result['last_marker']=marker.exists()
            result['diagnostics']=[p.name for p in marker.parent.glob('*.txt')]
            result['passed']=result['second_marker'] and not result['last_marker'] and not result['diagnostics']
            return result


def interrupted_session(app, two_windows, kill_first=False):
    """Terminate only the test-owned, isolated UI via its Job. No active transfer."""
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-session-') as tmp:
        root = Path(tmp)
        home = root/'DLDM'
        marker = home/'desktop.session'
        report = home/'diagnostics.txt'
        assert not home.exists()
        with instance(app,root) as first:
            assert marker.is_file()
            if two_windows:
                with instance(app,root) as second:
                    stopped, live = (first,second) if kill_first else (second,first)
                    assert stopped.roles() == ['flutter']
                    interrupted = stopped.pid
                    if kill_first:
                        b.job.TerminateJobObject(stopped.handle, 13)
                        b.until(lambda: stopped.exit_code() is not None, 5, 'interrupted peer exit')
                        live.own()
                        live.close()
                    else:
                        live.close()
                        stopped.own()
                        # Leaving the test-owned job closes the second window abruptly.
            else:
                assert first.roles() == ['flutter']
                interrupted = first.pid
        marker_preserved = marker.is_file()
        with instance(app,root) as restored:
            time.sleep(1.2)
            lines = report.read_text(encoding='ascii').splitlines() if report.exists() else []
            expected = len(lines)==1 and lines[0].startswith('desktop|') and lines[0].endswith('|0|')
            if lines:
                restored.dismiss()
            restored.close()
        which='first' if kill_first else ('second' if two_windows else 'only')
        return dict(scenario='interrupted_' + which,pid=interrupted,
                    marker_preserved=marker_preserved,diagnostics=lines,
                    passed=expected and marker_preserved and not marker.exists())


def overlap_session(app, count, hold_handle=False):
    """Reopen immediately after TerminateJobObject, even before process exit."""
    import win32file
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-overlap-') as tmp:
        root = Path(tmp)
        home = root/'DLDM'
        marker = home/'desktop.session'
        report = home/'diagnostics.txt'
        native = home/'desktop-crash.txt'
        result = dict(scenario='overlap', interrupted=count, hold=hold_handle)
        with ExitStack() as stack:
            old = [stack.enter_context(instance(app,root)) for _ in range(count)]
            assert all(g.roles()==['flutter'] for g in old)
            assert marker.is_file() and not report.exists() and not native.exists()
            if hold_handle:
                # Preserve the original kernel object until AFTER the new UI's
                # first frame. This exercises the late check deterministically
                # without sleeping before launching the replacement.
                with closing(win32file.CreateFile(str(marker),0,7,None,wc.OPEN_EXISTING,0,None)) as f:
                    info = win32file.GetFileInformationByHandle(f)
                name = 'Local\\DLDM.Session.v1.%08X.%08X.%08X'%tuple(
                    info[i]&0xffffffff for i in (4,8,9))
                held = b.win32event.OpenSemaphore(wc.SYNCHRONIZE,False,name)
                stack.callback(held.Close)
            start = time.perf_counter()
            for g in old:
                b.job.TerminateJobObject(g.handle,13)
            result['old_exit_codes'] = [g.exit_code() for g in old]
            result['launch_ms'] = round((time.perf_counter()-start)*1000,2)

            def visible():
                result['visible_ms'] = round((time.perf_counter()-start)*1000,2)
                if hold_handle:
                    assert not report.exists() and not native.exists()
                    held.Close()

            with instance(app,root,visible) as restored:
                b.until(lambda: all(g.exit_code() is not None for g in old),10,'old UI exit')
                time.sleep(1.2)
                lines = report.read_text(encoding='ascii').splitlines() if report.exists() else []
                result['diagnostics'] = lines
                if lines:
                    restored.dismiss()
                restored.close()
            result['passed'] = (len(lines)==1 and lines[0].startswith('desktop|')
                                and lines[0].endswith('|0|') and not native.exists()
                                and not marker.exists())
        return result


def successor_session(app, close_first=False, fourth=False, interrupt=True):
    """Run C or D on its first visible frame while B is still starting up."""
    class Interrupted(Exception):
        pass

    last = 'fourth' if fourth else 'third'
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-' + last + '-') as tmp:
        base = Path(tmp)
        marker = base/'DLDM'/'desktop.session'
        report = base/'DLDM'/'diagnostics.txt'
        native = base/'DLDM'/'desktop-crash.txt'
        scenario = ('interrupted_' if interrupt else 'healthy_') + last
        row = dict(scenario=scenario + ('_after_close' if close_first else ''))
        with instance(app,base) as first, ExitStack() as stack:
            peers = [Window(tmp,app) for _ in range(2 if fourth else 1)]
            successor = Window(tmp,app)
            for window in [*peers,successor]:
                window.env['LOCALAPPDATA'] = str(base/'profile')
                stack.callback(window.dispose)
            start = time.perf_counter()

            def visible(label, ready):
                row[label + '_shown_ms'] = round((time.perf_counter()-start)*1000,2)
                ready.set()

            def last_visible():
                row[last + '_shown_ms'] = round((time.perf_counter()-start)*1000,2)
                assert successor.pid not in {g.pid for g in [first,*peers]}
                assert not native.exists() and not report.exists()
                if interrupt:
                    b.job.TerminateJobObject(successor.handle,13)
                    raise Interrupted()

            with ThreadPoolExecutor(len(peers)) as pool:
                opened = []
                for label, peer in zip(('second', 'third'), peers):
                    ready = threading.Event()
                    opened.append(pool.submit(peer.start, partial(visible,label,ready)))
                    assert ready.wait(10)
                    if close_first and label == 'second':
                        first.close()
                        row['first_closed_ms'] = round((time.perf_counter()-start)*1000,2)
                try:
                    successor.start(last_visible)
                except Interrupted:
                    b.until(lambda: successor.exit_code() is not None,10,last + ' UI exit')
                    assert successor.exit_code() == 13
                else:
                    assert not interrupt
                    successor.close()
                row['last_exit'] = successor.exit_code()
                for future in opened:
                    future.result()
            if not close_first:
                first.close()
            for peer in reversed(peers):
                # A surviving window may already have reported the missing
                # participant during its own delayed startup check.
                if report.exists():
                    peer.dismiss()
                peer.close()
            row['marker_preserved'] = marker.exists()
            row['early_report'] = report.exists() or native.exists()
        with instance(app,base) as restored:
            lines = report.read_text(encoding='ascii').splitlines() if report.exists() else []
            if lines:
                restored.dismiss()
            restored.close()
        row['diagnostics'] = lines
        if interrupt:
            expected = ((row['marker_preserved'] or (close_first and row['early_report']))
                        and len(lines)==1 and lines[0].startswith('desktop|')
                        and lines[0].endswith('|0|'))
        else:
            expected = not lines and not row['marker_preserved'] and not row['early_report']
        row['passed'] = expected and not marker.exists() and not native.exists()
        return row


def shared_queue(app, port):
    """Determine whether both views react promptly to one queue notification."""
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-shared-') as tmp:
        root = Path(tmp)
        with instance(app,root) as first, instance(app,root) as second, \
                closing(sqlite3.connect(root/'DLDM'/'queue.db',isolation_level=None)) as db:
            db.row_factory = sqlite3.Row
            windows = [first,second]
            assert all(not w.minimized() for w in windows)
            assert all('view' not in w.roles() for w in windows)
            b.submit(first,port,'control',16*b.MIB,512)
            b.until(lambda: b.status(db)['state']=='running' and b.status(db)['done']>0,8,'active transfer')
            time.sleep(2)
            assert all(not w.minimized() for w in windows)
            result = dict(scenario='shared_queue', roles=[w.roles() for w in windows])
            missing = [w for w in windows if 'view' not in w.roles()]
            if len(missing) == 1:
                skipped = missing[0]
                skipped.post(wc.WM_SYSCOMMAND,wc.SC_CLOSE)
                time.sleep(1.1)
                result.update(skipped_exit=skipped.exit_code(), task_state=b.status(db)['state'])
                if skipped.exit_code() is None:
                    skipped.dismiss()
            first.launch('cancel',b.status(db)['id'])
            b.until(lambda: all('worker' not in w.roles() and 'view' not in w.roles() for w in windows),
                    18,'shared test cleanup')
            for w in windows:
                if w.exit_code() is None:
                    w.close()
            result['passed']=not missing
            return result


def main():
    parser=argparse.ArgumentParser()
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--multi', action='store_true',
                        help='test private UI job interruption and shared-queue notification')
    mode.add_argument('--overlap', action='store_true',
                      help='test immediate recovery without waiting for interrupted UI exit')
    mode.add_argument('--third', action='store_true',
                      help='interrupt a third test UI while its peers are still running')
    mode.add_argument('--fourth', action='store_true',
                      help='test rapid fourth-window handoff, forced and healthy exits')
    args=parser.parse_args()
    native_context()
    OUT.mkdir(parents=True,exist_ok=True)
    with ZIP.open('rb') as f:
        if hashlib.file_digest(f, 'sha256').hexdigest()!=PIN:
            raise RuntimeError('Portable archive hash does not match the supplied pin')
    rows = []
    def run_case(case, *params, **options):
        print('Starting case', len(rows) + 1, case.__name__, params, options, flush=True)
        row = case(app, *params, **options)
        rows.append(row)
        print(row,flush=True)
        suite = ('fourth' if args.fourth else 'third' if args.third else 'overlap' if args.overlap
                 else 'multi' if args.multi else 'windows')
        path = OUT/(suite+'.json')
        path.write_text(json.dumps(dict(sha256=PIN,cases=rows),indent=2))
    with tempfile.TemporaryDirectory(prefix='DLDM-qa-app-') as temp, b.ThreadingHTTPServer(('127.0.0.1',0),b.Source) as http:
        app = Path(temp)/'app'
        with zipfile.ZipFile(ZIP) as bundle:
            assert bundle.testzip() is None
            bundle.extractall(app)
        threading.Thread(target=http.serve_forever,daemon=True).start()
        try:
            if args.fourth:
                run_case(successor_session,close_first=True,fourth=True)
                run_case(successor_session,close_first=True,fourth=True,interrupt=False)
                run_case(successor_session,fourth=True)
            elif args.third:
                run_case(successor_session)
                run_case(successor_session,close_first=True)
            elif args.overlap:
                for count in (1,2):
                    for held in (False,True):
                        run_case(overlap_session,count,held)
            elif args.multi:
                for two_windows in (False,True):
                    run_case(interrupted_session,two_windows)
                run_case(interrupted_session,True,kill_first=True)
                run_case(shared_queue,http.server_port)
            else:
                for scenario in ['hidden_add','visible_add','hidden_add_restore','active_minimize','hidden_add']:
                    run_case(closing_case,http.server_port,scenario)
                run_case(concurrent_windows)
        finally:
            http.shutdown()
    return int(not all(row['passed'] for row in rows))


if __name__=='__main__':
    raise SystemExit(main())
