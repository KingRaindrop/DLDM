#pragma once
#include <windows.h>

namespace dldm::crash_note {
inline bool regular(HANDLE file) noexcept {
    BY_HANDLE_FILE_INFORMATION info{};
    return GetFileInformationByHandle(file,&info)&&info.nNumberOfLinks==1&&
           !(info.dwFileAttributes&(FILE_ATTRIBUTE_REPARSE_POINT|FILE_ATTRIBUTE_DIRECTORY));
}

// No allocation, application locks, URL, stack dump or arbitrary message in
// the exception filter. The path is prepared on healthy worker startup.
inline bool report(const wchar_t* path,DWORD code) noexcept {
    FILETIME now{};
    GetSystemTimeAsFileTime(&now);
    ULARGE_INTEGER ticks{};
    ticks.LowPart=now.dwLowDateTime;
    ticks.HighPart=now.dwHighDateTime;
    char line[48];
    auto end=line+sizeof(line);
    auto pos=end;
    *--pos='\n';
    auto digits=[&](ULONGLONG n) {
        do { *--pos=char('0'+n%10); n/=10; } while(n);
    };
    digits(code);
    *--pos='|';
    digits(ticks.QuadPart/10000000ULL-11644473600ULL);
    HANDLE output=CreateFileW(path,GENERIC_WRITE|FILE_READ_ATTRIBUTES,0,nullptr,
                              OPEN_ALWAYS,FILE_FLAG_OPEN_REPARSE_POINT,nullptr);
    if(output==INVALID_HANDLE_VALUE) return false;
    DWORD count=0;
    bool ok=regular(output)&&WriteFile(output,pos,DWORD(end-pos),&count,nullptr)&&
            count==DWORD(end-pos)&&SetEndOfFile(output);
    CloseHandle(output);
    return ok;
}
} // namespace dldm::crash_note
