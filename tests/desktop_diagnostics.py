"""Check release-runner abnormal termination reporting with simulated markers.

Only uses a test-owned job, queue, directory and HWND. No induced desktop crash.
"""
import argparse
from pathlib import Path
import shutil
import tempfile
import time

import desktop_resources as bench


def test_release(binary, preview):
    # Like the tray tests, launch a private copy. A low-integrity development
    # directory can prevent the runner from opening on the private desktop.
    # Keep the queue and all of the original lifecycle assertions independent.
    with tempfile.TemporaryDirectory(dir=bench.BUILD, prefix='diagnostics-') as folder, \
            tempfile.TemporaryDirectory(prefix='DLDM-diag-app-') as staging:
        app = Path(staging)/'app'
        shutil.copytree(binary, app, ignore=shutil.ignore_patterns('DLDM', 'com.dldm.bridge.json'))
        home=Path(folder)/'DLDM'
        home.mkdir()
        (home/'language.txt').write_text('zh',encoding='ascii')
        (home/'desktop.session').touch()
        (home/'worker-crash.txt').write_text(f'{int(time.time())}|3221225477\n',encoding='ascii')
        group=bench.Group(folder,app)
        try:
            group.launch()
            bench.until(group.window,12,'diagnostics UI')
            bench.gui.SetWindowPos(group.hwnd,bench.wc.HWND_BOTTOM,0,0,0,0,
                bench.wc.SWP_NOSIZE | bench.wc.SWP_NOMOVE | bench.wc.SWP_NOACTIVATE)
            report=home/'diagnostics.txt'
            bench.until(lambda: report.exists() and not (home/'worker-crash.txt').exists()
                and not (home/'desktop-crash.txt').exists(),10,'one-time import')
            lines=report.read_text(encoding='ascii').splitlines()
            assert len(lines)==2,lines
            result={fields[0]:int(fields[2]) for fields in map(lambda x:x.split('|'),lines)}
            assert result=={'worker':0xc0000005,'desktop':0},result
            time.sleep(1)
            assert group.visible() and group.window()
            child=bench.gui.GetWindow(group.hwnd,bench.wc.GW_CHILD)
            assert bench.wp.GetWindowThreadProcessId(child)[1]==group.pid
            if preview:
                from PIL import ImageGrab
                ImageGrab.grab(window=group.hwnd).save(bench.BUILD/'DLDM-diagnostics.png')
            scan=1 | (bench.win32api.MapVirtualKey(bench.wc.VK_ESCAPE,0)<<16)
            bench.gui.PostMessage(child,bench.wc.WM_KEYDOWN,bench.wc.VK_ESCAPE,scan)
            time.sleep(.08)
            bench.gui.PostMessage(child,bench.wc.WM_KEYUP,bench.wc.VK_ESCAPE,scan|0xc0000000)
            time.sleep(.6)
        finally:
            group.finish()
        assert not (home/'desktop.session').exists(), 'Normal exit must retire the session marker'
        print('OK desktop recovery, native code, safe summary and graceful marker retirement')


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--bin-dir',type=Path,default=bench.BIN)
    parser.add_argument('--preview',action='store_true')
    args=parser.parse_args()
    test_release(args.bin_dir,args.preview)
