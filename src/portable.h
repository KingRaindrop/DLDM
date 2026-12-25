#pragma once
#include <windows.h>
#include <string>

namespace dldm {
// ZIP launches (including native messaging) must resolve one queue, regardless
// of Explorer's working directory. Explicit queue overrides take precedence.
inline bool selectPortableHome() {
    if (GetEnvironmentVariableW(L"DLDM_HOME", nullptr, 0)) return false;
    wchar_t path[32768];
    const DWORD n = GetModuleFileNameW(nullptr,path,32768);
    if (!n || n >= 32768) return false;
    std::wstring root(path,n);
    const auto slash = root.find_last_of(L'\\');
    if (slash==std::wstring::npos) return false;
    root.resize(slash+1);
    const DWORD attr = GetFileAttributesW((root+L"DLDM.portable").c_str());
    if (attr==INVALID_FILE_ATTRIBUTES || (attr & (FILE_ATTRIBUTE_DIRECTORY|FILE_ATTRIBUTE_REPARSE_POINT))) return false;
    if (root.size()>3) root.pop_back();
    return SetEnvironmentVariableW(L"DLDM_HOME",root.c_str()) != FALSE;
}
}
