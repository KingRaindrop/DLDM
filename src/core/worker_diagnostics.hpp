#pragma once

#include "core.hpp"
#include "../crash_note.h"

namespace dldm {
namespace worker_diagnostics {

// Serialize a stale-lock inspection with the next worker's startup. Otherwise
// the checker's temporary handle could make the only new worker exit early.
class Entry {
    Handle gate{CreateMutexW(nullptr,FALSE,queueEventName(L"worker-entry").c_str())};
    bool owned=false;
public:
    explicit Entry(DWORD timeout) {
        if(!gate) return;
        DWORD result=WaitForSingleObject(gate,timeout);
        owned=result==WAIT_OBJECT_0||result==WAIT_ABANDONED;
    }
    ~Entry() { if(owned) ReleaseMutex(gate); }
    explicit operator bool() const { return owned; }
};

using crash_note::regular;
using crash_note::report;

inline HANDLE activeLock=nullptr;
inline const wchar_t* activePath=nullptr;
inline LONG WINAPI onCrash(EXCEPTION_POINTERS* error) noexcept {
    const auto code=error&&error->ExceptionRecord?error->ExceptionRecord->ExceptionCode:0;
    if(activePath&&activeLock&&report(activePath,code)) {
        // The next reader still repairs the queue, but must not replace the
        // captured exception code with an unknown termination.
        DWORD written=0;
        WriteFile(activeLock,"!",1,&written,nullptr);
    }
    return EXCEPTION_EXECUTE_HANDLER;
}

// A worker owns an empty lock, or a single '!' if a native crash was
// already recorded. Never truncate or retire an unrelated old download.
inline bool reportStale(HANDLE lock,const wchar_t* path) {
    char marker[2]{};
    DWORD bytes=0;
    if(!ReadFile(lock,marker,sizeof(marker),&bytes,nullptr)) return false;
    if(bytes) return bytes==1&&marker[0]=='!';
    report(path,0);
    return true;
}

inline bool retire(HANDLE lock) noexcept {
    FILE_DISPOSITION_INFO remove{TRUE};
    return SetFileInformationByHandle(lock,FileDispositionInfo,&remove,sizeof(remove));
}

constexpr DWORD rights=DELETE|GENERIC_READ|GENERIC_WRITE;

class Owner {
    Handle guard;
    const wstring path=join(home(),L"worker-crash.txt");
    LPTOP_LEVEL_EXCEPTION_FILTER previous=nullptr;
    void detach() noexcept {
        SetUnhandledExceptionFilter(previous);
        activeLock=nullptr;
        activePath=nullptr;
    }
public:
    bool interrupted=false;
    Owner() {
        Entry gate(10000);
        if(!gate) throw Error("Cannot synchronize queue startup");
        const auto lockPath=join(home(),L"worker.lock");
        guard.value=CreateFileW(lockPath.c_str(),rights,0,nullptr,OPEN_ALWAYS,
                                FILE_FLAG_OPEN_REPARSE_POINT,nullptr);
        const DWORD result=GetLastError();
        if(!guard) {
            if(result==ERROR_SHARING_VIOLATION||result==ERROR_ACCESS_DENIED) return;
            osError("Lock queue",result);
        }
        if(!regular(guard)) throw Error("Invalid queue lock");
        if(result==ERROR_ALREADY_EXISTS) {
            interrupted=true;
            if(!reportStale(guard,path.c_str())) throw Error("Invalid queue lock");
            if(!SetFilePointerEx(guard,LARGE_INTEGER{},nullptr,FILE_BEGIN)||!SetEndOfFile(guard))
                osError("Reset queue lock");
        }
        activePath=path.c_str();
        activeLock=guard;
        previous=SetUnhandledExceptionFilter(onCrash);
    }
    ~Owner() { if(guard) detach(); }
    explicit operator bool() const { return bool(guard); }
    void finish() {
        if(!retire(guard)) osError("Release queue lock");
        detach();
        guard.close();
    }
};

// Called inside a write transaction. A process can disappear after its final
// rename but before SQLite commits. Only trust the original file identity.
inline void recoverJobs(DB& db,bool pause) {
    Query q(db.raw(),"SELECT id,path,filekey FROM jobs WHERE publishing=1 AND state='running'");
    while(q.row()) {
        Handle target(CreateFileW(wide(q.text(1)).c_str(),FILE_READ_ATTRIBUTES,FILE_SHARE_READ,nullptr,
                                  OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
        if(target&&regular(target)&&fileId(target)==q.text(2))
            db.exec("UPDATE jobs SET state='completed',positions='',publishing=0,speed=0 WHERE id=?",q.text(0));
    }
    db.exec("UPDATE jobs SET state=?,speed=0,publishing=0,"
            "error=CASE WHEN error='Waiting for a download slot' THEN '' ELSE error END "
            "WHERE state IN ('running','probing')",
            string(pause?"paused":"queued"));
}

} // namespace worker_diagnostics

// Call before the view's read transaction. No file access on the normal live
// path. The kernel releases the exclusive file handle on forced termination,
// but only a graceful exit deletes its marker.
inline bool checkWorkerExit(DB& db) noexcept {
    using namespace worker_diagnostics;
    try {
        Handle running(OpenEventW(SYNCHRONIZE,FALSE,queueEventName(L"control").c_str()));
        if(running) return false;
        Entry gate(0);
        if(!gate) return false;
        Handle lock(CreateFileW(join(home(),L"worker.lock").c_str(),rights,0,nullptr,
                                OPEN_EXISTING,FILE_FLAG_OPEN_REPARSE_POINT,nullptr));
        if(!lock||!regular(lock)||!reportStale(lock,join(home(),L"worker-crash.txt").c_str())) return false;
        Tx tx(db);
        recoverJobs(db,true);
        tx.commit();
        retire(lock);
        lock.close();
        notifyViews();
        return true;
    } catch(...) {
        return false; // Diagnostics must never prevent displaying the queue.
    }
}
} // namespace dldm
