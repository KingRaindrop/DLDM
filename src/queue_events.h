#pragma once
#include <windows.h>
#include <string>

// Only wake-up hints cross process boundaries. Commands, URLs and progress
// stay in the queue. Isolate portable/test queues from the normal instance.
namespace dldm {
inline std::wstring queueEventName(const wchar_t* role) {
    wchar_t root[MAX_PATH]{};
    if(!GetEnvironmentVariableW(L"DLDM_HOME", root, MAX_PATH))
        GetEnvironmentVariableW(L"LOCALAPPDATA", root, MAX_PATH);
    root[MAX_PATH-1]=0;
    unsigned long long tag=14695981039346656037ull;
    for(auto c:root) {
        if(!c) break;
        tag=(tag ^ static_cast<unsigned short>(c))*1099511628211ull;
    }
    return std::wstring(L"Local\\DLDM.")+role+L"."+std::to_wstring(tag);
}
inline void signalQueue(const wchar_t* role) noexcept {
    try {
        auto event=OpenEventW(EVENT_MODIFY_STATE,FALSE,queueEventName(role).c_str());
        if(event) {
            SetEvent(event);
            CloseHandle(event);
        }
    } catch(...) { /* A missed wake-up is covered by the fallback checks. */ }
}
inline void notifyViews() noexcept { signalQueue(L"view"); }
} // namespace dldm
