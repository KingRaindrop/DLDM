#pragma once
#include <windows.h>
#include <string>

// Only wake-up hints cross process boundaries. Commands, URLs and progress
// stay in the queue. Isolate portable/test queues from the normal instance.
namespace dldm {
namespace queue_events {
inline std::wstring name(const wchar_t* role,const std::wstring& root) {
    unsigned long long tag=14695981039346656037ull;
    for(auto c:root) {
        tag=(tag ^ static_cast<unsigned short>(c))*1099511628211ull;
    }
    return std::wstring(L"Local\\DLDM.")+role+L"."+std::to_wstring(tag);
}
inline std::wstring environmentRoot() {
    wchar_t root[MAX_PATH]{};
    DWORD n=GetEnvironmentVariableW(L"DLDM_HOME",root,MAX_PATH);
    if(!n) n=GetEnvironmentVariableW(L"LOCALAPPDATA",root,MAX_PATH);
    return n && n<MAX_PATH ? std::wstring(root,n) : std::wstring();
}
// Workers set this once before creating any event or starting any thread.
inline std::wstring workerKey;
inline std::wstring directoryKey(const std::wstring& path) {
    const auto pos=path.find_last_of(L'\\');
    if(pos==std::wstring::npos || _wcsicmp(path.c_str()+pos+1,L"DLDM"))
        return L"queue|"+path;
    return path.substr(0,pos==2 ? 3 : pos);
}
inline bool relative(const std::wstring& path) {
    return !path.empty() && !(path.size()>=3 && path[1]==L':' && (path[2]==L'\\'||path[2]==L'/'));
}
inline std::wstring resolve(const std::wstring& base) {
    // Resolve the directory the same way as home(), including aliases. Keep
    // the old DOS root spelling for normal absolute-path queues, so older
    // workers and desktops can still signal them. The queue may not yet exist.
    auto queue=base+(base.back()==L'\\'?L"DLDM":L"\\DLDM");
    auto open=[](const std::wstring& path) {
        return CreateFileW(path.c_str(),FILE_READ_ATTRIBUTES,
            FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,nullptr,OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS,nullptr);
    };
    auto h=open(queue);
    const bool child=h!=INVALID_HANDLE_VALUE;
    if(!child) h=open(base);
    if(h==INVALID_HANDLE_VALUE) return base;
    wchar_t path[MAX_PATH+8]{};
    const DWORD n=GetFinalPathNameByHandleW(h,path,MAX_PATH+8,FILE_NAME_NORMALIZED|VOLUME_NAME_DOS);
    CloseHandle(h);
    if(!n||n>=MAX_PATH+8) return base;
    std::wstring key(path,n);
    if(key.compare(0,4,L"\\\\?\\")==0) key.erase(0,4);
    return child ? directoryKey(key) : key;
}
inline std::wstring canonical(const std::wstring& root) {
    if(!workerKey.empty()) return workerKey;
    if(root.empty()) return root;
    wchar_t full[MAX_PATH]{};
    const DWORD n=GetFullPathNameW(root.c_str(),MAX_PATH,full,nullptr);
    if(!n||n>=MAX_PATH) return root;
    std::wstring base(full,n);
    while(base.size()>3&&base.back()==L'\\') base.pop_back();
    // Repeated progress and view polling must not reopen the directory.
    // Key by the expanded path so relative overrides follow the caller's cwd.
    // Avoid per-thread C++ destructors during Windows DLL/TLS teardown.
    static const auto first=base;
    static const auto key=resolve(first);
    return base==first ? key : resolve(base);
}
inline void signal(const std::wstring& key) noexcept {
    auto event=OpenEventW(EVENT_MODIFY_STATE,FALSE,key.c_str());
    if(event) {
        SetEvent(event);
        CloseHandle(event);
    }
}
} // namespace queue_events
inline std::wstring queueEventName(const wchar_t* role) {
    return queue_events::name(role,queue_events::canonical(queue_events::environmentRoot()));
}
inline void signalQueue(const wchar_t* role) noexcept {
    try {
        const auto raw=queue_events::environmentRoot();
        const auto root=queue_events::canonical(raw);
        queue_events::signal(queue_events::name(role,root));
        // Never broadcast an ambiguous relative key into another queue.
        if(queue_events::workerKey.empty()&&raw!=root&&!queue_events::relative(raw))
            queue_events::signal(queue_events::name(role,raw));
    } catch(...) { /* A missed wake-up is covered by the fallback checks. */ }
}
inline void notifyViews() noexcept { signalQueue(L"view"); }
} // namespace dldm
