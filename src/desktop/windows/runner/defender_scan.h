#pragma once

#include <windows.h>

#include <string>

namespace defender {
enum class Result {
  completed,
  attention,
  missing,
  unavailable,
  denied,
  canceled,
  failed,
};

// Call only from a background thread after an explicit user action.
Result Scan(HWND owner, const std::wstring& path);
const char* Status(Result result);

// Kept separate so that tests can check the exact, single-file invocation
// and exit-code semantics without elevating or triggering an antivirus scan.
std::wstring ScanParameters(const std::wstring& path);
Result FromExitCode(DWORD code);
}  // namespace defender
