"""Exercise the private desktop test runner without launching DLDM or causing a fault."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


LAUNCHER = Path(__file__).with_name('qa_desktop.py').resolve()


@unittest.skipUnless(sys.platform == 'win32', 'Private desktop tests require Windows')
class DesktopLauncher(unittest.TestCase):
    def test_redirect_rebinds_startup_faulthandler(self):
        with tempfile.TemporaryDirectory(prefix='DLDM-QA-redirect-') as tmp:
            log = Path(tmp) / 'new.log'
            script = """
import faulthandler, sys
from unittest.mock import patch
from qa_desktop import redirect_log
assert faulthandler.is_enabled()
original = sys.stderr
with patch.object(faulthandler, 'enable', wraps=faulthandler.enable) as enable:
    stream = redirect_log(sys.argv[1])
    enable.assert_called_once_with(file=stream, all_threads=True)
assert sys.stderr is sys.stdout is stream and original.fileno() != stream.fileno()
assert faulthandler.is_enabled()
faulthandler.dump_traceback(file=sys.stderr, all_threads=True)
"""
            run = subprocess.run([sys.executable, '-B', '-X', 'faulthandler', '-c', script, str(log)],
                                 cwd=LAUNCHER.parent, capture_output=True, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertFalse(run.stderr)
            self.assertIn('File "<string>"', log.read_text(encoding='utf-8'))

    def test_isolated_child_returns_the_full_exit_code(self):
        # An ordinary SystemExit can exercise the high bit of a Windows
        # status code. No crash, debugger, or native exception is involved.
        with tempfile.TemporaryDirectory(prefix='DLDM-QA-exit-') as tmp:
            launcher = Path(tmp) / LAUNCHER.name
            shutil.copyfile(LAUNCHER, launcher)
            target = launcher.with_name('release_window_qa.py')
            target.write_text("""
import faulthandler, sys
assert faulthandler.is_enabled() and sys.stderr is sys.stdout
print('Simulated case', flush=True)
raise SystemExit(int(sys.argv[1]))
""", encoding='utf-8')
            for code in (0, 13, 0xC0000005):
                with self.subTest(code=code):
                    run = subprocess.run([sys.executable, '-B', launcher, target.name, str(code)],
                                         env=dict(os.environ, PYTHONFAULTHANDLER='1'),
                                         capture_output=True, timeout=20)
                    self.assertEqual(run.returncode & 0xffffffff, code, run.stdout + run.stderr)
                    self.assertIn(f'0x{code:08X}'.encode(), run.stdout)
                    self.assertIn(b'win32process.pyd', run.stdout)
                    self.assertIn(b'Simulated case', run.stdout)


if __name__ == '__main__':
    unittest.main()
