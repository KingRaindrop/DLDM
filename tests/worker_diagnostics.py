r"""Isolated worker crash regressions. Requires build/dldm.exe and MinGW.

python -B tests/worker_diagnostics.py [--mingw <toolchain-root>]
The only processes interrupted are this test's own empty worker and its
temporary helper. No network, user queue, or external crash dumps are needed.
"""
from contextlib import closing
import argparse
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
EXE = ROOT / "build" / "dldm.exe"
PROBE = r"""
#include "worker_diagnostics.hpp"
#include <cstdio>

using namespace dldm;

int wmain(int argc,wchar_t** args) {
    SetErrorMode(SEM_NOGPFAULTERRORBOX|SEM_FAILCRITICALERRORS);
    if(argc!=2||!GetEnvironmentVariableW(L"DLDM_HOME",nullptr,0)) return 12;
    const wstring action=args[1];
    if(action==L"identity") {
        Handle file(CreateFileW(join(home(),L"published").c_str(),FILE_READ_ATTRIBUTES,
                               FILE_SHARE_READ,nullptr,OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
        std::puts(fileId(file).c_str());
    } else if(action==L"crash") {
        worker_diagnostics::Owner owner;
        if(!owner) return 11;
        RaiseException(0xE1223344,EXCEPTION_NONCONTINUABLE,0,nullptr);
    } else return 10;
    return 0;
}
"""


def exercise(tmp, mingw, include):
    env = dict(os.environ, DLDM_HOME=tmp, DLDM_DOWNLOADS=tmp)
    home = Path(tmp) / "DLDM"
    lock = home / "worker.lock"
    note = home / "worker-crash.txt"
    helper = Path(tmp) / "probe.exe"
    compiler = mingw / "bin" / "g++.exe"
    compile_env = dict(env, PATH=str(compiler.parent) + os.pathsep + env["PATH"])
    subprocess.run([compiler, "-std=c++17", "-O2", "-static", "-municode", "-DUNICODE",
                    "-D_UNICODE", "-D_WIN32_WINNT=0x0A00", "-DNOMINMAX", "-I", "src/core",
                    "-idirafter", include, "src/core/platform.cpp",
                    "-x", "c++", "-", "-x", "none", "-lwinhttp", "-lbcrypt", "-ladvapi32",
                    "-lcrypt32", "-o", helper], cwd=ROOT, env=compile_env, input=PROBE.encode(),
                   check=True, timeout=90)

    def run(exe, command, data=None):
        return subprocess.check_output([exe, command], input=data, env=env, timeout=10).strip()

    def inspect():
        return json.loads(run(EXE, "view", b'{"group":"all","page":0,"search":"","focus":"","force":true}\n'))

    def terminate_worker():
        with subprocess.Popen([EXE, "worker"], env=env) as worker:
            try:
                deadline = time.monotonic() + 3
                while not lock.exists() and time.monotonic() < deadline:
                    time.sleep(.005)
                assert lock.exists() and inspect()["ok"] and not note.exists()
                assert worker.poll() is None
            finally:
                if worker.poll() is None:
                    worker.kill()
                worker.wait(timeout=5)
        assert lock.exists()

    def read_note(code):
        line = note.read_text("ascii")
        when, why = line.strip().split("|")
        assert line.count("\n") == 1 and abs(time.time() - int(when)) < 30 and int(why) == code, line
        return line

    assert not json.loads(run(EXE, "list"))["tasks"] and home.exists()
    run(EXE, "worker")
    assert not note.exists() and not lock.exists()
    print("OK clean exit leaves no marker")
    terminate_worker()
    target = home / "published"
    target.write_bytes(b"published")
    identity = run(helper, "identity").decode()
    with closing(sqlite3.connect(home / "queue.db")) as db:
        records = [
            ("probing", "empty", 0, ""),
            ("running", "empty", 0, "held"),
            ("running", "published", 1, identity),
            ("running", "published", 1, "different"),
            ("paused", "empty", 0, ""),
        ]
        for i, (state, path, publishing, key) in enumerate(records):
            db.execute("""INSERT INTO jobs(id,path,state,secret,positions,publishing,filekey,speed)
                          VALUES(?,?,?,'unused','v2:0-9',?,?,7)""",
                       (f"00000000-0000-4000-8000-{i:012d}", str(home/path), state, publishing, key))
        db.commit()
        page = inspect()
        assert page["counts"] == [5, 0, 4, 1, 0], page
        states = list(db.execute("SELECT state,publishing,speed,positions FROM jobs ORDER BY id"))
        paused = ("paused", 0, 0, "v2:0-9")
        assert states[:4] == [paused, paused, ("completed", 0, 0, ""), paused], states
        assert not lock.exists() and target.read_bytes() == b"published"
        read_note(0)
        note.unlink()
        assert inspect()["ok"] and not note.exists()
    print("OK interrupted transfer recovery, checkpoints and publication identity")

    terminate_worker()
    run(EXE, "worker")
    assert not lock.exists()
    read_note(0)
    note.unlink()
    print("OK worker startup recognized a forced termination before the UI opened")

    crashed = subprocess.run([helper, "crash"], env=env, capture_output=True, timeout=10)
    assert crashed.returncode != 0 and lock.exists(), crashed
    before = read_note(0xE1223344)
    assert inspect()["ok"] and not lock.exists() and read_note(0xE1223344) == before
    print("OK native exception recorded once without losing its Windows code")

    # A pre-upgrade user file sharing this name is not a stale worker.
    note.unlink()
    for data in (b'?', b'!not a lock', b'unrelated download'):
        lock.write_bytes(data)
        assert inspect()['ok'] and lock.read_bytes() == data and not note.exists()
        result = subprocess.run([EXE, 'worker'], env=env, capture_output=True, timeout=10)
        assert result.returncode and lock.read_bytes() == data and not note.exists(), result
    print("OK unrecognized queue lock retained without false diagnostics")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mingw", type=Path)
    parser.add_argument("--sqlite-include", type=Path)
    args = parser.parse_args()
    if not args.mingw:
        compiler = shutil.which("g++.exe")
        if not compiler:
            parser.error("Add MinGW-w64 to PATH or pass --mingw")
        args.mingw = Path(compiler).resolve().parents[1]
    candidates = [args.sqlite_include] if args.sqlite_include else [
        args.mingw / "opt" / "include", args.mingw / "include"]
    include = next((p for p in candidates if (p / "sqlite3.h").is_file()), None)
    if not include:
        parser.error("Pass --sqlite-include with the directory containing sqlite3.h")
    with tempfile.TemporaryDirectory(dir=EXE.parent, prefix="worker-exit-") as tmp:
        exercise(tmp, args.mingw.resolve(), include.resolve())
