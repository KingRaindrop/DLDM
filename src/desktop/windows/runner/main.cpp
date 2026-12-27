#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "flutter_window.h"
#include "resource.h"
#include "utils.h"
#include "session_note.h"
#include "tray_identity.h"
#include "../../../portable.h"

namespace {
// The tray starts the next UI in the executable directory. Resolve overrides
// before Dart takes its environment snapshot so every child uses the caller's
// directories, even for a drive-relative path such as D:downloads.
bool PinDirectory(const wchar_t* name) {
  const DWORD capacity = GetEnvironmentVariableW(name, nullptr, 0);
  if (capacity <= 1) return true;
  std::wstring path(capacity, L'\0');
  const DWORD n = GetEnvironmentVariableW(name, path.data(), capacity);
  if (!n || n >= capacity) return false;
  const DWORD size = GetFullPathNameW(path.c_str(), 0, nullptr, nullptr);
  if (!size || size > 32768) return false;
  std::wstring absolute(size, L'\0');
  const DWORD written = GetFullPathNameW(path.c_str(), size, absolute.data(), nullptr);
  return written && written < size && SetEnvironmentVariableW(name, absolute.c_str());
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Reopening the same installation while it is in the tray is a restore.
  // Keep isolated queues (including integration tests) independent.
  dldm::selectPortableHome();
  if (!PinDirectory(L"DLDM_HOME") || !PinDirectory(L"DLDM_DOWNLOADS")) {
    const bool zh = PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_CHINESE;
    MessageBoxW(nullptr, zh ? L"无法确定队列或下载目录。请检查 DLDM_HOME 和 DLDM_DOWNLOADS。"
                            : L"Could not resolve the queue or download folder. Check DLDM_HOME and DLDM_DOWNLOADS.",
                L"DLDM", MB_OK | MB_ICONERROR);
    return EXIT_FAILURE;
  }
  const bool restoring = wcscmp(command_line, L"--from-tray") == 0;
  const bool download_here = wcsncmp(command_line, L"--download-here ", 16) == 0;
  if (!restoring && !download_here) {
    const auto queue = dldm::tray::queueProperty();
    wchar_t exe[MAX_PATH]{};
    if (!queue.empty() && GetModuleFileNameW(nullptr, exe, MAX_PATH) < MAX_PATH) {
      std::wstring expected(exe);
      expected.resize(expected.find_last_of(L'\\') + 1);
      expected += L"DldmTray.exe";
      HWND tray = nullptr;
      while ((tray = FindWindowExW(nullptr, tray, L"DLDM_TRAY_WINDOW", nullptr))) {
        if (GetPropW(tray, queue.c_str()) != tray) continue;
        DWORD pid = 0;
        GetWindowThreadProcessId(tray, &pid);
        HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
        if (!process) continue;
        DWORD size = MAX_PATH;
        bool same = QueryFullProcessImageNameW(process, 0, exe, &size) &&
                    _wcsicmp(expected.c_str(), exe) == 0;
        CloseHandle(process);
        DWORD_PTR accepted = 0;
        if (same && SendMessageTimeoutW(tray, dldm::tray::kRequestRestore, 0, 0,
                SMTO_BLOCK | SMTO_ABORTIFHUNG | SMTO_ERRORONEXIT, 1500, &accepted) &&
            accepted == TRUE) return EXIT_SUCCESS;
      }
    }
  }

  dldm::session_note::start(false);
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  struct Apartment {
    HRESULT result = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    ~Apartment() {
      if (SUCCEEDED(result)) ::CoUninitialize();
    }
  } apartment;

  flutter::DartProject project(L"data");
  project.set_impeller_switch(flutter::ImpellerSwitch::Disabled);

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  if (download_here && command_line_arguments.size() == 2) {
    // Explorer may expand a drive root with its trailing backslash before
    // the closing quote. CommandLineToArgvW decodes that pair as a quote.
    auto& folder = command_line_arguments.back();
    if (folder.size() == 3 && folder[1] == ':' && folder[2] == '"')
      folder[2] = '\\';
  }
  if (restoring) {
    // Keep transient search text out of argv, files and the download worker.
    std::wstring state(16384, L'\0');
    const DWORD n = GetEnvironmentVariableW(L"DLDM_TRAY_STATE", state.data(),
                                             static_cast<DWORD>(state.size()));
    SetEnvironmentVariableW(L"DLDM_TRAY_STATE", nullptr);
    if (n && n < state.size()) command_line_arguments.push_back(Utf8FromUtf16(state.c_str()));
  }
  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1160, 760);
  if (!window.Create(L"DLDM - " DLDM_PRODUCT_NAME, origin, size)) {
    const bool zh = PRIMARYLANGID(GetUserDefaultUILanguage()) == LANG_CHINESE;
    MessageBoxW(nullptr, zh ? L"无法创建主窗口。请检查程序目录中的 flutter_windows.dll 和 data 文件夹是否完整，然后重启。\nDLDM-START-01"
                            : L"Could not create the desktop window. Check flutter_windows.dll and the data folder, then restart.\nDLDM-START-01",
                L"DLDM", MB_OK | MB_ICONERROR);
    dldm::session_note::finish();
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg{};
  BOOL status;
  while ((status = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  window.Destroy();
  dldm::session_note::finish();
  return status < 0 ? EXIT_FAILURE : EXIT_SUCCESS;
}
