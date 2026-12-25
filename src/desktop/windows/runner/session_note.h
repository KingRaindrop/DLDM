#pragma once
#include "../../../crash_note.h"
#include <climits>
#include <cwchar>
#include <string>

// Each live owner takes one token. A forced termination closes the owner's
// handles but never returns its token, so even a surviving window's normal
// exit leaves the marker intact. After all handles are gone, a fresh semaphore
// plus a pre-existing marker means that a previous session was interrupted.
namespace dldm::session_note {
inline HANDLE marker=INVALID_HANDLE_VALUE;
inline HANDLE owners=nullptr;
inline wchar_t reportPath[MAX_PATH]{};
inline LPTOP_LEVEL_EXCEPTION_FILTER previous=nullptr;

// Serialize only startup and final retirement. No polling or data-file writes.
struct Transition {
  HANDLE gate=CreateMutexW(nullptr,FALSE,L"Local\\DLDM.SessionTransition.v1");
  DWORD wait=gate?WaitForSingleObject(gate,1500):WAIT_FAILED;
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
  wchar_t name[96]{};
  if(swprintf_s(name,L"Local\\DLDM.Session.v1.%08lX.%08lX.%08lX",
      info.dwVolumeSerialNumber,info.nFileIndexHigh,info.nFileIndexLow)<0) return nullptr;
  return CreateSemaphoreW(nullptr,LONG_MAX,LONG_MAX,name);
}

inline LONG WINAPI onException(EXCEPTION_POINTERS* exception) noexcept {
  DWORD code=exception && exception->ExceptionRecord
      ? exception->ExceptionRecord->ExceptionCode : 0;
  // A recorded failure already has a specific cause. Avoid leaving a missing
  // token in peers. Never acquire a transition lock in an exception filter.
  if(crash_note::report(reportPath,code) && owners)
    ReleaseSemaphore(owners,1,nullptr);
  // Do not mask the fault or suppress the operating system's diagnostics.
  return previous ? previous(exception) : EXCEPTION_CONTINUE_SEARCH;
}

inline void start(bool tray) noexcept {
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
      if(owner) {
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
      if(!group || WaitForSingleObject(group,0)!=WAIT_OBJECT_0) {
        if(group) CloseHandle(group);
        if(state!=ERROR_ALREADY_EXISTS) retire(handle);
        CloseHandle(handle);
        continue;
      }
      marker=handle;
      owners=group;
      if(!joined && state==ERROR_ALREADY_EXISTS &&
         GetFileAttributesW(note.c_str())==INVALID_FILE_ATTRIBUTES)
        crash_note::report(note.c_str(),0);
    }
  } catch(...) { /* Diagnostic recording cannot block application startup. */ }
}

inline void finish() noexcept {
  if(reportPath[0]) SetUnhandledExceptionFilter(previous);
  if(marker!=INVALID_HANDLE_VALUE) {
    const Transition transition;
    LONG prior=0;
    if(transition.acquired() && ReleaseSemaphore(owners,1,&prior) && prior==LONG_MAX-1)
      retire(marker);
    CloseHandle(owners);
    owners=nullptr;
    CloseHandle(marker);
    marker=INVALID_HANDLE_VALUE;
  }
}
} // namespace dldm::session_note
