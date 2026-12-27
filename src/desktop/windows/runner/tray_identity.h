#pragma once

#include <windows.h>
#include <cwchar>
#include <string>

namespace dldm::tray {
// Only an acknowledged launch may consume the new process. The property
// describes the directory at handoff time, a junction can change afterwards.
inline constexpr UINT kRequestRestore = WM_APP + 96;

// The same binary can run with an explicit, portable or installed queue.
// Match the opened directory, including short paths and directory junctions.
// If the queue doesn't exist yet, launching a new UI is always safe.
inline std::wstring queueProperty() {
  wchar_t root[32768]{};
  DWORD n = GetEnvironmentVariableW(L"DLDM_HOME", root, 32768);
  if (!n) n = GetEnvironmentVariableW(L"LOCALAPPDATA", root, 32768);
  if (!n || n >= 32768) return {};
  std::wstring path(root, n);
  if (path.back() != L'\\' && path.back() != L'/') path += L'\\';
  path += L"DLDM";
  HANDLE directory = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, nullptr);
  if (directory == INVALID_HANDLE_VALUE) return {};
  BY_HANDLE_FILE_INFORMATION info{};
  const bool valid = GetFileInformationByHandle(directory, &info) &&
                     (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) &&
                     (info.nFileIndexHigh || info.nFileIndexLow);
  CloseHandle(directory);
  wchar_t key[80]{};
  if (!valid || swprintf_s(key, L"DLDM.Queue.v1.%08lX.%08lX.%08lX",
      info.dwVolumeSerialNumber, info.nFileIndexHigh, info.nFileIndexLow) < 0)
    return {};
  return key;
}
}  // namespace dldm::tray
