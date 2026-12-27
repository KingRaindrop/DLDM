#pragma once
#include "../../../crash_note.h"
#include <atomic>
#include <climits>
#include <cwchar>
#include <string>

// Each live owner takes one token. A forced termination closes the owner's
// handles but never returns its token, so even a surviving window's normal
// exit leaves the marker intact. After all handles are gone, a fresh semaphore
// plus a pre-existing marker means that a previous session was interrupted.
namespace dldm::session_note {
inline HANDLE marker=INVALID_HANDLE_VALUE;
inline std::atomic<HANDLE> owners{nullptr};
static_assert(std::atomic<HANDLE>::is_always_lock_free);
inline bool joinedDesktop=false;
inline HANDLE pendingProbe=nullptr;
inline HANDLE established=nullptr;
inline wchar_t liveName[96]{};
inline wchar_t groupName[96]{};
inline bool deferredJoin=false;
inline bool createdNote=false;
inline bool existingNote=false;
inline wchar_t reportPath[MAX_PATH]{};
inline LPTOP_LEVEL_EXCEPTION_FILTER previous=nullptr;

// Serialize only startup and final retirement. No polling or data-file writes.
struct Transition {
  HANDLE gate=CreateMutexW(nullptr,FALSE,L"Local\\DLDM.SessionTransition.v1");
  DWORD wait;
  explicit Transition(DWORD timeout=1500) noexcept
      : wait(gate?WaitForSingleObject(gate,timeout):WAIT_FAILED) {}
  bool acquired() const noexcept { return wait==WAIT_OBJECT_0 || wait==WAIT_ABANDONED; }
  ~Transition() {
    if(acquired()) ReleaseMutex(gate);
    if(gate) CloseHandle(gate);
  }
};

inline bool validMarker(HANDLE file) noexcept {
  LARGE_INTEGER bytes{};
  return crash_note::regular(file) && GetFileSizeEx(file,&bytes) && bytes.QuadPart==0;
}

inline void retire(HANDLE handle) noexcept {
  if(!validMarker(handle)) return;
  FILE_DISPOSITION_INFO remove{TRUE};
  SetFileInformationByHandle(handle,FileDispositionInfo,&remove,sizeof(remove));
}

inline HANDLE participants(HANDLE file) noexcept {
  BY_HANDLE_FILE_INFORMATION info{};
  if(!GetFileInformationByHandle(file,&info)) return nullptr;
  // Key by file identity, even when callers spell their profile paths differently.
  if(swprintf_s(groupName,L"Local\\DLDM.Session.v1.%08lX.%08lX.%08lX",
      info.dwVolumeSerialNumber,info.nFileIndexHigh,info.nFileIndexLow)<0) return nullptr;
  return CreateSemaphoreW(nullptr,LONG_MAX,LONG_MAX,groupName);
}

// Under Transition, a probe with only its own token outstanding has no
// previous owner to distinguish from a second replacement. An earlier
// established window may already have closed normally. Borrow a token to
// read the count without ever returning another window's token.
inline bool loneProbe() noexcept {
  auto group=OpenSemaphoreW(SYNCHRONIZE|SEMAPHORE_MODIFY_STATE,FALSE,groupName);
  if(!group) return false;
  LONG prior=0;
  const bool alone=WaitForSingleObject(group,0)==WAIT_OBJECT_0 &&
      ReleaseSemaphore(group,1,&prior) && prior==LONG_MAX-2;
  CloseHandle(group);
  return alone;
}

inline LONG WINAPI onException(EXCEPTION_POINTERS* exception) noexcept {
  DWORD code=exception && exception->ExceptionRecord
      ? exception->ExceptionRecord->ExceptionCode : 0;
  // A recorded failure already has a specific cause. Avoid leaving a missing
  // token in peers. Never acquire a transition lock in an exception filter.
  if(crash_note::report(reportPath,code)) {
    if(auto group=owners.exchange(nullptr)) {
      ReleaseSemaphore(group,1,nullptr);
      CloseHandle(group);
    }
  }
  // Do not mask the fault or suppress the operating system's diagnostics.
  return previous ? previous(exception) : EXCEPTION_CONTINUE_SEARCH;
}

// A fresh group has no predecessor to investigate. Publish its owner
// immediately, even if engine startup is slow. For overlapping groups,
// prove a live peer or complete the overlap check before publishing.
inline void establish() noexcept {
  if(!established && liveName[0] && owners.load())
    established=CreateEventW(nullptr,TRUE,TRUE,liveName);
}

inline void start(bool tray, bool allowDeferral=true) noexcept {
  try {
    wchar_t root[MAX_PATH]{};
    DWORD n=GetEnvironmentVariableW(L"DLDM_HOME",root,MAX_PATH);
    if(!n) n=GetEnvironmentVariableW(L"LOCALAPPDATA",root,MAX_PATH);
    if(!n||n>=MAX_PATH-32) return;
    const auto home=std::wstring(root)+L"\\DLDM";
    if(!CreateDirectoryW(home.c_str(),nullptr)&&GetLastError()!=ERROR_ALREADY_EXISTS) return;
    const Transition transition;
    if(!transition.acquired()) return;
    // On desktop start also look for an interrupted tray. An active tray
    // keeps its own marker locked for the whole handoff.
    for(int i=1;i>=static_cast<int>(tray);--i) {
      const bool owner=(i==static_cast<int>(tray));
      auto base=home+(i?L"\\tray":L"\\desktop");
      auto note=base+L"-crash.txt";
      if(owner && !reportPath[0]) {
        wcscpy_s(reportPath,note.c_str());
        previous=SetUnhandledExceptionFilter(onException);
      }
      auto handle=CreateFileW((base+L".session").c_str(),
          DELETE|FILE_READ_ATTRIBUTES,owner?FILE_SHARE_DELETE:0,nullptr,owner?OPEN_ALWAYS:OPEN_EXISTING,
          FILE_FLAG_OPEN_REPARSE_POINT,nullptr);
      const DWORD state=GetLastError();
      if(handle==INVALID_HANDLE_VALUE) continue;
      if(!validMarker(handle)) { CloseHandle(handle); continue; }
      if(!owner) {
        if(GetFileAttributesW(note.c_str())!=INVALID_FILE_ATTRIBUTES ||
           crash_note::report(note.c_str(),0)) retire(handle);
        CloseHandle(handle);
        continue;
      }
      auto group=participants(handle);
      const bool joined=GetLastError()==ERROR_ALREADY_EXISTS;
      BY_HANDLE_FILE_INFORMATION info{};
      if(!tray && group && GetFileInformationByHandle(handle,&info)) {
        swprintf_s(liveName,L"Local\\DLDM.SessionLive.v1.%08lX.%08lX.%08lX",
              info.dwVolumeSerialNumber,info.nFileIndexHigh,info.nFileIndexLow);
      }
      if(!tray && group && joined && allowDeferral && liveName[0]) {
        // Two replacements racing a single teardown must not keep one
        // another's old semaphore alive. Only the first probes. A follower
        // can show its window immediately and enroll after the probe.
        wchar_t key[96]{};
        if(swprintf_s(key,L"Local\\DLDM.SessionProbe.v1.%08lX.%08lX.%08lX",
              info.dwVolumeSerialNumber,info.nFileIndexHigh,info.nFileIndexLow)>0) {
          pendingProbe=CreateEventW(nullptr,TRUE,FALSE,key);
          if(pendingProbe && GetLastError()==ERROR_ALREADY_EXISTS) {
            deferredJoin=true;
            CloseHandle(group);
            CloseHandle(handle);
            continue;
          }
        }
      }
      if(!group || WaitForSingleObject(group,0)!=WAIT_OBJECT_0) {
        if(group) CloseHandle(group);
        if(state!=ERROR_ALREADY_EXISTS) retire(handle);
        CloseHandle(handle);
        continue;
      }
      marker=handle;
      owners=group;
      joinedDesktop=!tray && joined;
      if(!tray && !joined && state!=ERROR_ALREADY_EXISTS) establish();
      // Dart can import and delete a specific crash note before the deferred
      // recheck. Do not subsequently replace it with a generic interruption.
      existingNote=state==ERROR_ALREADY_EXISTS &&
          GetFileAttributesW(note.c_str())!=INVALID_FILE_ATTRIBUTES;
      if(!joined && state==ERROR_ALREADY_EXISTS && !existingNote)
        createdNote=crash_note::report(note.c_str(),0);
    }
  } catch(...) { /* Diagnostic recording cannot block application startup. */ }
}

inline void completeProbe() noexcept {
  if(pendingProbe) {
    if(!deferredJoin) SetEvent(pendingProbe);
    CloseHandle(pendingProbe);
    pendingProbe=nullptr;
  }
}

inline void enroll() noexcept {
  if(!deferredJoin) return;
  completeProbe();
  deferredJoin=false;
  start(false,false);
  // The follower has already initialized its engine. Publish its live
  // reference under the same transition that admitted it. Even when the
  // original window has closed, the next follower can now distinguish
  // multiple healthy owners from a probe overlapping a dying process.
  // Do not publish the probe itself until it has finished the recheck.
  establish();
}

inline void joinEstablished() noexcept {
  if(!deferredJoin || !liveName[0]) return;
  const Transition transition;
  if(!transition.acquired()) return;
  if(auto live=OpenEventW(SYNCHRONIZE,FALSE,liveName)) {
    CloseHandle(live);
    enroll();
  } else if(loneProbe()) enroll();
}

// TerminateProcess is asynchronous. An immediately restarted UI may have
// borrowed a token from a dying process whose handles are still being torn
// down. Rejoin once the window exists, then once more after startup if needed.
// Keep the marker open throughout. The transition gate prevents a healthy
// participant (including an older build) from joining or leaving in the gap.
inline bool checkOverlap() noexcept {
  if(!joinedDesktop) return false;
  const Transition transition(10);
  if(!transition.acquired()) return false;
  // An exception on another thread must never return a token on a closed
  // (possibly recycled) HANDLE. Only the thread claiming it may touch it.
  auto group=owners.exchange(nullptr);
  if(!group) return false;
  LONG prior=0;
  if(!ReleaseSemaphore(group,1,&prior)) {
    owners=group;
    return false;
  }
  const bool outstanding=prior!=LONG_MAX-1;
  if(outstanding) {
    CloseHandle(group);
    group=participants(marker);
  }
  joinedDesktop=outstanding && GetLastError()==ERROR_ALREADY_EXISTS;
  if(!group) return false;
  if(WaitForSingleObject(group,0)!=WAIT_OBJECT_0) {
    CloseHandle(group);
    return false;
  }
  owners=group;
  // A fresh object proves there are no live peers. The missing token above
  // then belongs to an interrupted owner, not a second active window.
  return outstanding && !joinedDesktop && !existingNote &&
      GetFileAttributesW(reportPath)==INVALID_FILE_ATTRIBUTES
      && crash_note::report(reportPath,0);
}

inline void finish() noexcept {
  completeProbe();
  if(reportPath[0]) SetUnhandledExceptionFilter(previous);
  if(marker!=INVALID_HANDLE_VALUE) {
    const Transition transition;
    if(established) {
      CloseHandle(established);
      established=nullptr;
    }
    LONG prior=0;
    auto group=owners.exchange(nullptr);
    if(transition.acquired() && group && ReleaseSemaphore(group,1,&prior) && prior==LONG_MAX-1)
      retire(marker);
    if(group) CloseHandle(group);
    CloseHandle(marker);
    marker=INVALID_HANDLE_VALUE;
  }
}
} // namespace dldm::session_note
