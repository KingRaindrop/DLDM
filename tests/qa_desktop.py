"""Launch an isolated Windows test on a dedicated, non-interactive desktop.

The desktop is never switched onto the screen. Tray tests here use a private
notification sink and cannot verify Explorer's actual notification area.
"""
import faulthandler
from importlib import metadata
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import uuid
import win32api
import win32event
import win32process as wp
import win32service
import win32con as wc


def native_context():
    try:
        version = metadata.version('pywin32')
    except metadata.PackageNotFoundError:
        version = 'unknown'
    modules = sorted(Path(m.__file__).name for m in list(sys.modules.values())
                     if str(getattr(m, '__file__', '')).lower().endswith('.pyd'))
    print('Python', sys.version.split()[0], 'pywin32', version,
          'native modules', ', '.join(modules), flush=True)


def redirect_log(path):
    stream = open(path, 'x', encoding='utf-8', errors='backslashreplace', buffering=1)
    # PYTHONFAULTHANDLER may have bound the original stderr before this
    # script ran. Keep the new descriptor open through interpreter shutdown.
    sys.stdout = sys.stderr = stream
    faulthandler.enable(file=stream, all_threads=True)
    return stream


def current_desktop():
    desktop = win32service.GetThreadDesktop(win32api.GetCurrentThreadId())
    return win32service.GetUserObjectInformation(desktop, wc.UOI_NAME)


def isolated(script):
    # CPython's subprocess.STARTUPINFO accepts an attribute named lpDesktop,
    # but does not forward it to CreateProcess. Use pywin32's native structure.
    name = 'DLDM-QA-' + uuid.uuid4().hex
    desk = win32service.CreateDesktop(name, 0, wc.GENERIC_ALL, None)
    try:
        startup = wp.STARTUPINFO()
        startup.lpDesktop = name
        with tempfile.TemporaryDirectory(prefix='DLDM-QA-log-') as tmp:
            log = Path(tmp) / 'test.log'
            env = dict(os.environ, DLDM_QA_DESKTOP=name, DLDM_QA_LOG=str(log))
            args = [sys.executable, '-B', '-u', str(Path(__file__).resolve()), '--child', *sys.argv[1:]]
            flags = wp.CREATE_UNICODE_ENVIRONMENT | wp.CREATE_NO_WINDOW
            process, thread, pid, _ = wp.CreateProcess(
                sys.executable, subprocess.list2cmdline(args), None, None, False,
                flags, env, os.getcwd(), startup)
            thread.Close()
            try:
                print('Requested desktop', name, script.name, pid, flush=True)
                win32event.WaitForSingleObject(process, win32event.INFINITE)
                result = wp.GetExitCodeProcess(process)
            finally:
                process.Close()
            print('Child exit', script.name, pid, result, f'(0x{result & 0xffffffff:08X})', flush=True)
            if log.exists():
                print(log.read_text(encoding='utf-8', errors='replace'), end='', flush=True)
            return result
    finally:
        desk.CloseDesktop()


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Assertions required')
    child = sys.argv[1] == '--child'
    if child:
        del sys.argv[1]
    script = Path(__file__).resolve().parent / sys.argv[1]
    assert script.name in ('release_window_qa.py', 'desktop_diagnostics.py', 'probe')
    assert script.parent == Path(__file__).resolve().parent
    if not child:
        raise SystemExit(isolated(script))
    child_log = redirect_log(os.environ.pop('DLDM_QA_LOG'))
    actual = current_desktop()
    if actual != os.environ['DLDM_QA_DESKTOP'] or not actual.startswith('DLDM-QA-'):
        raise RuntimeError('Refusing to launch on ' + actual)
    print('Verified desktop', actual, 'test', script.name, 'pid', os.getpid(),
          'faulthandler', faulthandler.is_enabled(), 'fd', child_log.fileno(), flush=True)
    native_context()
    if script.name != 'probe':
        sys.argv = [str(script), *sys.argv[2:]]
        runpy.run_path(str(script), run_name='__main__')
