#include "defender_scan.h"

#include <shellapi.h>
#include <shlobj.h>
#include <winsvc.h>

#include <memory>

namespace defender {
namespace {
bool ServiceRunning() {
  // Never start, reconfigure, or enable a protection service on the user's behalf.
  SC_HANDLE manager = OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT);
  if (!manager) return false;
  SC_HANDLE service = OpenServiceW(manager, L"WinDefend", SERVICE_QUERY_STATUS);
  CloseServiceHandle(manager);
  if (!service) return false;
  SERVICE_STATUS status{};
  const bool active = QueryServiceStatus(service, &status) &&
                      status.dwCurrentState == SERVICE_RUNNING;
  CloseServiceHandle(service);
  return active;
}

bool IsFile(const std::wstring& path) {
  DWORD attributes = GetFileAttributesW(path.c_str());
  return attributes != INVALID_FILE_ATTRIBUTES &&
         !(attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT |
                         FILE_ATTRIBUTE_DEVICE));
}

Result Run(HWND owner, const std::wstring& parameters) {
  // Use the system-provided installation only. Never look in the download
  // directory, the current directory or PATH for an executable to elevate.
  PWSTR folder = nullptr;
  HRESULT hr = SHGetKnownFolderPath(FOLDERID_ProgramFiles, KF_FLAG_DEFAULT_PATH,
                                    nullptr, &folder);
  std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> cleanup(folder, CoTaskMemFree);
  if (FAILED(hr) || !folder) return Result::unavailable;
  const std::wstring directory = std::wstring(folder) + L"\\Windows Defender";
  const std::wstring program = directory + L"\\MpCmdRun.exe";
  if (!IsFile(program)) return Result::unavailable;

  // Microsoft documents MpCmdRun as requiring elevation. Only the Microsoft
  // tool requests it. DLDM and the download worker stay at their normal level.
  SHELLEXECUTEINFOW info{};
  info.cbSize = sizeof(info);
  info.fMask = SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
  info.hwnd = owner;
  info.lpVerb = L"runas";
  info.lpFile = program.c_str();
  info.lpDirectory = directory.c_str();
  info.lpParameters = parameters.c_str();
  info.nShow = SW_HIDE;
  if (!ShellExecuteExW(&info)) {
    switch (GetLastError()) {
      case ERROR_CANCELLED: return Result::canceled;
      case ERROR_ACCESS_DENIED: return Result::denied;
      default: return Result::failed;
    }
  }
  if (!info.hProcess) return Result::failed;
  DWORD code{};
  const bool finished = WaitForSingleObject(info.hProcess, INFINITE) == WAIT_OBJECT_0 &&
                        GetExitCodeProcess(info.hProcess, &code);
  CloseHandle(info.hProcess);
  return finished ? FromExitCode(code) : Result::failed;
}
}  // namespace

std::wstring ScanParameters(const std::wstring& path) {
  // -File also accepts folders. Do not widen the scan if a file was moved,
  // replaced with a directory/link, or the stored path is malformed.
  if (path.size() < 4 || path.size() >= MAX_PATH ||
      !((path[0] >= L'A' && path[0] <= L'Z') ||
        (path[0] >= L'a' && path[0] <= L'z')) ||
      path[1] != L':' || path[2] != L'\\' ||
      path.find_first_of(L":\"*?<>|/", 2) != std::wstring::npos ||
      path.find_last_of(L"\\ .") == path.size() - 1) {
    return {};
  }
  for (wchar_t c : path) {
    if (c < 32) return {};
  }
  wchar_t full[MAX_PATH]{};
  const DWORD length = GetFullPathNameW(path.c_str(), MAX_PATH, full, nullptr);
  if (!length || length >= MAX_PATH || path != full ||
      GetDriveTypeW(path.substr(0, 3).c_str()) == DRIVE_REMOTE || !IsFile(path)) {
    return {};
  }
  return L"-Scan -ScanType 3 -File \"" + path + L"\"";
}

Result FromExitCode(DWORD code) {
  // 0 includes successful remediation. 2 combines unremediated threats,
  // required user actions and scan errors. Neither is a definitive verdict.
  switch (code) {
    case 0: return Result::completed;
    case 2: return Result::attention;
    case 0x800106BAu: return Result::unavailable;
    case static_cast<DWORD>(E_ACCESSDENIED): return Result::denied;
    default: return Result::failed;
  }
}

const char* Status(Result result) {
  switch (result) {
    case Result::completed: return "completed";
    case Result::attention: return "attention";
    case Result::missing: return "missing";
    case Result::unavailable: return "unavailable";
    case Result::denied: return "denied";
    case Result::canceled: return "canceled";
    default: return "failed";
  }
}

Result Scan(HWND owner, const std::wstring& path) {
  const auto parameters = ScanParameters(path);
  if (parameters.empty()) return Result::missing;
  if (!ServiceRunning()) return Result::unavailable;
  if (FAILED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED))) return Result::failed;
  struct Apartment {
    ~Apartment() { CoUninitialize(); }
  } apartment;
  return Run(owner, parameters);
}
}  // namespace defender
