// One native window and a blocking message loop. No Flutter, database or
// network dependency while the independent worker runs in the background.
#include <windows.h>
#include <shellapi.h>
#include <cstring>
#include <cwchar>
#include <string>
#include "resource.h"
#include "session_note.h"
#include "tray_identity.h"

namespace {
constexpr UINT kCallback = WM_APP + 93;
constexpr UINT kRestore = WM_APP + 95;
constexpr UINT_PTR kTransition = 1;
constexpr UINT_PTR kReRegister = 2;
constexpr unsigned kMaxRetries = 5;
constexpr wchar_t kClass[] = L"DLDM_TRAY_WINDOW";
UINT taskbar_created;
HWND window;
std::wstring queue_property;
NOTIFYICONDATAW icon{};
WINDOWPLACEMENT placement{};
HANDLE original;
PROCESS_INFORMATION restoring{};
ULONGLONG deadline;
bool pending_restore = false;
bool registered = false;
unsigned retries = 0;
wchar_t restore_error[512]{};

// Keep a bounded copy and don't pass these labels to the next UI process.
template <size_t N>
void ReadLabel(const wchar_t* name, wchar_t (&target)[N], const wchar_t* fallback) {
  constexpr DWORD capacity = static_cast<DWORD>(N);
  const DWORD length = GetEnvironmentVariableW(name, target, capacity);
  SetEnvironmentVariableW(name, nullptr);
  if (!length || length >= capacity) wcscpy_s(target, fallback);
}

HWND DesktopWindow(DWORD pid) {
  HWND cursor = nullptr;
  while ((cursor = FindWindowExW(nullptr, cursor, L"FLUTTER_RUNNER_WIN32_WINDOW", nullptr))) {
    DWORD owner = 0;
    GetWindowThreadProcessId(cursor, &owner);
    if (pid == owner && IsWindowVisible(cursor)) return cursor;
  }
  return nullptr;
}

bool AddIcon() {
  SetLastError(ERROR_SUCCESS);
  if (!Shell_NotifyIconW(NIM_ADD, &icon)) return false;
  registered = true;
  icon.uVersion = NOTIFYICON_VERSION_4;
  Shell_NotifyIconW(NIM_SETVERSION, &icon);
  return true;
}

// While Explorer is starting or replacing its notification area, NIM_ADD
// can fail immediately. Retry only that fast failure. A blocked shell call
// can consume most of the UI's six-second handoff budget on its own.
bool RegisterInitialIcon() {
  const ULONGLONG started = GetTickCount64();
  for (DWORD attempt = 0; ; ++attempt) {
    if (AddIcon()) return true;
    const DWORD error = GetLastError();
    const DWORD wait = (attempt + 1) * 100;
    if (error == ERROR_ACCESS_DENIED || attempt >= 2 ||
        GetTickCount64() - started + wait > 400 ||
        WaitForSingleObject(original, wait) != WAIT_TIMEOUT ||
        GetTickCount64() - started > 400) {
      SetLastError(error);
      return false;
    }
  }
}

// A replacement Explorer may broadcast TaskbarCreated before it can accept
// icons. Retry without blocking user actions or starting a new Flutter process.
// After the last failure the host sleeps until the next broadcast or an
// explicit launch of DLDM, which sends kRestore to this same hidden window.
void ReRegisterIcon() {
  if (AddIcon() || GetLastError() == ERROR_ACCESS_DENIED ||
      retries >= kMaxRetries || !SetTimer(window, kReRegister, 150u << retries, nullptr)) {
    retries = 0;
    return;
  }
  ++retries;
}

void FailedRestore() {
  if (restoring.hProcess) CloseHandle(restoring.hProcess);
  restoring = {};
  KillTimer(window, kTransition);
  MessageBoxW(window, restore_error, L"DLDM", MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
  if (!registered && !AddIcon()) DestroyWindow(window);
}

void Restore() {
  if (original) {
    pending_restore = true;
    return;
  }
  if (restoring.hProcess) return;
  // Never launch the old UI's inherited DLDM_HOME after it has started
  // resolving to a different queue. This also covers a direct icon click.
  if (!queue_property.empty() && queue_property != dldm::tray::queueProperty())
    return FailedRestore();
  wchar_t path[MAX_PATH]{};
  auto length = GetModuleFileNameW(nullptr, path, MAX_PATH);
  if (!length || length >= MAX_PATH) return FailedRestore();
  std::wstring directory(path);
  directory.resize(directory.find_last_of(L'\\') + 1);
  const auto exe = directory + L"DldmDesktop.exe";
  auto command = L"\"" + exe + L"\" --from-tray";
  STARTUPINFOW startup{};
  startup.cb = sizeof(startup);
  if (!SetTimer(window, kTransition, 70, nullptr)) return FailedRestore();
  if (!CreateProcessW(exe.c_str(), command.data(), nullptr, nullptr, FALSE, 0,
                      nullptr, directory.c_str(), &startup, &restoring)) {
    return FailedRestore();
  }
  CloseHandle(restoring.hThread);
  restoring.hThread = nullptr;
  deadline = GetTickCount64() + 15000;
}

void CheckTransition() {
  if (original) {
    if (WaitForSingleObject(original, 0) == WAIT_OBJECT_0) {
      CloseHandle(original);
      original = nullptr;
      KillTimer(window, kTransition);
      if (pending_restore) Restore();
    } else if (GetTickCount64() >= deadline) {
      // The old UI did not finish its handoff. Don't retain an orphan icon.
      DestroyWindow(window);
    }
    return;
  }
  if (!restoring.hProcess) return;
  HWND target = DesktopWindow(restoring.dwProcessId);
  if (target) {
    if (placement.length) SetWindowPlacement(target, &placement);
    SetForegroundWindow(target);
    DestroyWindow(window);
  } else if (WaitForSingleObject(restoring.hProcess, 0) == WAIT_OBJECT_0 ||
             GetTickCount64() >= deadline) {
    FailedRestore();
  }
}

LRESULT CALLBACK Procedure(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (taskbar_created && msg == taskbar_created) {
    KillTimer(hwnd, kReRegister);
    retries = 0;
    registered = false;
    ReRegisterIcon();
    return 0;
  }
  switch (msg) {
    case kCallback:
      switch (LOWORD(lp)) {
        case NIN_SELECT:
        case NIN_KEYSELECT:
        case WM_LBUTTONUP:
        case WM_RBUTTONUP:
        case WM_CONTEXTMENU:
          Restore();
          break;
      }
      return 0;
    case dldm::tray::kRequestRestore:
      if (queue_property.empty() || queue_property != dldm::tray::queueProperty()) {
        // The new process has the correct directory. Let it open its own UI
        // and retire this stale icon after returning the negative reply.
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
        return FALSE;
      }
      // Return before process creation or any potentially modal error UI.
      return PostMessageW(hwnd, kRestore, 0, 0) ? TRUE : FALSE;
    case kRestore:
      Restore();
      return 0;
    case WM_TIMER:
      if (wp == kTransition) CheckTransition();
      if (wp == kReRegister && retries) {
        KillTimer(hwnd, kReRegister);
        ReRegisterIcon();
      }
      return 0;
    case WM_DESTROY:
      if (!queue_property.empty()) RemovePropW(hwnd, queue_property.c_str());
      KillTimer(hwnd, kReRegister);
      if (registered) Shell_NotifyIconW(NIM_DELETE, &icon);
      registered = false;
      window = nullptr;
      PostQuitMessage(0);
      return 0;
  }
  return DefWindowProcW(hwnd, msg, wp, lp);
}

bool Reply(const char* status) {
  DWORD written = 0;
  const auto length = static_cast<DWORD>(strlen(status));
  HANDLE output = GetStdHandle(STD_OUTPUT_HANDLE);
  return WriteFile(output, status, length, &written, nullptr) && written == length;
}
}  // namespace

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR args, int) {
  wchar_t* end = nullptr;
  DWORD pid = wcstoul(args, &end, 10);
  if (!pid || !end || *end) return 1;
  ReadLabel(L"DLDM_TRAY_TIP", icon.szTip,
            L"DLDM - " DLDM_PRODUCT_NAME L" · Click to open the download list");
  ReadLabel(L"DLDM_TRAY_ERROR", restore_error,
            L"Couldn't open the download list. Check the DLDM installation folder "
            L"and try again. Background downloads will continue.");
  original = OpenProcess(SYNCHRONIZE, FALSE, pid);
  if (!original) return 1;
  // The owner can disappear during startup. Release its handle on every
  // return path, including failures before the message loop is reached.
  struct Handoff {
    ~Handoff() {
      if (window) DestroyWindow(window);
      if (original) CloseHandle(original);
      if (restoring.hProcess) CloseHandle(restoring.hProcess);
      original = nullptr;
      restoring = {};
    }
  } handoff;
  HWND owner = DesktopWindow(pid);
  if (!owner) return 1;
  placement.length = sizeof(placement);
  if (!GetWindowPlacement(owner, &placement)) placement.length = 0;
  if (placement.showCmd != SW_SHOWMAXIMIZED) placement.showCmd = SW_SHOWNORMAL;

  WNDCLASSW cls{};
  cls.hInstance = instance;
  cls.lpfnWndProc = Procedure;
  cls.lpszClassName = kClass;
  if (!RegisterClassW(&cls)) return 1;
  const auto title = GetEnvironmentVariableW(L"DLDM_HOME", nullptr, 0)
                         ? L"DLDM (custom queue)" : L"DLDM";
  window = CreateWindowW(kClass, title, WS_OVERLAPPED, 0, 0, 0, 0, nullptr, nullptr, instance, nullptr);
  if (!window) return 1;
  queue_property = dldm::tray::queueProperty();
  if (!queue_property.empty()) SetPropW(window, queue_property.c_str(), window);
  taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
  icon.cbSize = sizeof(icon);
  icon.hWnd = window;
  icon.uID = 1;
  icon.uFlags = NIF_ICON | NIF_TIP | NIF_MESSAGE | NIF_SHOWTIP;
  icon.uCallbackMessage = kCallback;
  icon.hIcon = LoadIconW(instance, MAKEINTRESOURCEW(IDI_APP_ICON));
  if (!icon.hIcon || !RegisterInitialIcon()) {
    Reply(GetLastError() == ERROR_ACCESS_DENIED ? "denied\n" : "failed\n");
    DestroyWindow(window);
    return 2;
  }
  deadline = GetTickCount64() + 10000;
  if (!SetTimer(window, kTransition, 70, nullptr) || !Reply("ready\n")) {
    DestroyWindow(window);
    return 3;
  }
  dldm::session_note::start(true);
  MSG message{};
  while (GetMessageW(&message, nullptr, 0, 0) > 0) {
    TranslateMessage(&message);
    DispatchMessageW(&message);
  }
  dldm::session_note::finish();
  return 0;
}
