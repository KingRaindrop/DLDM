#include "../src/desktop/windows/runner/defender_scan.h"

#include <shellapi.h>

#include <cassert>
#include <cstdio>
#include <string>
#include <vector>

// Check the actual Win32 argument parser and filesystem guards without
// triggering antivirus scans or asking for elevation on a developer's PC.
int main() {
    using namespace defender;
    using namespace std::string_literals;
    wchar_t directory[MAX_PATH]{};
    DWORD length = GetCurrentDirectoryW(MAX_PATH, directory);
    assert(length && length < MAX_PATH);
    const auto path = directory + L"\\测试 & 资料 (100%) "s +
                        std::to_wstring(GetCurrentProcessId()) + L".txt";
    HANDLE file = CreateFileW(path.c_str(), GENERIC_WRITE,
                             FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                             nullptr, CREATE_NEW, FILE_FLAG_DELETE_ON_CLOSE, nullptr);
    assert(file != INVALID_HANDLE_VALUE);
    const auto command = L"MpCmdRun.exe " + ScanParameters(path);
    int count = 0;
    auto argv = CommandLineToArgvW(command.c_str(), &count);
    assert(argv && count == 6);
    const std::vector<std::wstring> expected{
        L"MpCmdRun.exe", L"-Scan", L"-ScanType", L"3", L"-File", path};
    assert(std::vector<std::wstring>(argv, argv + count) == expected);
    LocalFree(argv);
    for (const auto& invalid : std::vector<std::wstring>{
          L"", L"relative.txt", directory, path + L":Zone.Identifier",
          path + L"\\", path + L"\" -ScanType 2", path + L"\0bad"s,
          L"\\\\server\\share\\file.txt", L"\\\\?\\C:\\file.txt", L"C:\\*.txt"}) {
        assert(ScanParameters(invalid).empty());
    }
    CloseHandle(file);
    assert(ScanParameters(path).empty());
    assert(FromExitCode(0) == Result::completed);
    assert(FromExitCode(2) == Result::attention);
    assert(FromExitCode(0x800106BAu) == Result::unavailable);
    assert(FromExitCode(0x80070005u) == Result::denied);
    assert(FromExitCode(111) == Result::failed);
    std::puts("OK  Defender single-file arguments, missing/invalid paths and status codes");
}
