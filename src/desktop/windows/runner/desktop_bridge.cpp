#include "desktop_bridge.h"
#include "../../../queue_events.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <shobjidl.h>

#include <memory>
#include <string>
#include <thread>

#include "defender_scan.h"
#include "resource.h"
#include "session_note.h"
#undef GetObject
#include "../../../App/BrowserHost.h"
#include "../../../download_defaults.h"

namespace {
using Value = flutter::EncodableValue;
const UINT kQueueChanged = RegisterWindowMessageW(L"DLDM.QueueChanged.v1");

constexpr UINT kScanFinished = WM_APP + 94;
constexpr UINT_PTR kSessionCheck = 0x444C444D;
constexpr UINT kSessionReady = WM_APP + 97;

void CALLBACK SessionReady(void* context, BOOLEAN) {
  PostMessageW(static_cast<HWND>(context), kSessionReady, 0, 0);
}

void BrowseFolder(HWND owner, const std::string& title, const std::string& ok,
                  flutter::MethodResult<>* result) {
  winrt::com_ptr<IFileOpenDialog> dialog;
  winrt::check_hresult(CoCreateInstance(CLSID_FileOpenDialog, nullptr,
                                       CLSCTX_INPROC_SERVER,
                                       IID_PPV_ARGS(dialog.put())));
  DWORD options{};
  winrt::check_hresult(dialog->GetOptions(&options));
  winrt::check_hresult(dialog->SetOptions(options | FOS_PICKFOLDERS |
                                         FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST |
                                         FOS_NOCHANGEDIR));
  dialog->SetTitle(winrt::to_hstring(title).c_str());
  dialog->SetOkButtonLabel(winrt::to_hstring(ok).c_str());
  HRESULT hr = dialog->Show(owner);
  if (hr == HRESULT_FROM_WIN32(ERROR_CANCELLED)) {
    result->Success();
    return;
  }
  winrt::check_hresult(hr);
  winrt::com_ptr<IShellItem> item;
  winrt::check_hresult(dialog->GetResult(item.put()));
  PWSTR path{};
  winrt::check_hresult(item->GetDisplayName(SIGDN_FILESYSPATH, &path));
  std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> cleanup(path, CoTaskMemFree);
  result->Success(Value(winrt::to_string(path)));
}

// The engine persists absolute drive-letter file paths. Open only an existing
// directory and never pass the downloaded file or a URL to ShellExecute.
bool OpenDirectory(HWND owner, const std::wstring& path) {
  if (path.size() < 3 || path.find(L'\0') != std::wstring::npos ||
      !((path[0] >= L'A' && path[0] <= L'Z') ||
        (path[0] >= L'a' && path[0] <= L'z')) ||
      path[1] != L':' || path[2] != L'\\' ||
      path.find_first_of(L":\"*?<>|/", 2) != std::wstring::npos) {
    return false;
  }
  DWORD attributes = GetFileAttributesW(path.c_str());
  return attributes != INVALID_FILE_ATTRIBUTES &&
         (attributes & FILE_ATTRIBUTE_DIRECTORY) &&
         reinterpret_cast<INT_PTR>(ShellExecuteW(owner, L"open", path.c_str(),
                                               nullptr, nullptr, SW_SHOWNORMAL)) > 32;
}

const bool* ReadFlag(const flutter::EncodableMap* args, const char* key) {
  if (!args) return nullptr;
  auto item = args->find(Value(key));
  return item == args->end() ? nullptr : std::get_if<bool>(&item->second);
}

}  // namespace

void CALLBACK DesktopBridge::OnQueueEvent(void* context, BOOLEAN) {
  // The auto-reset event wakes only one waiter, which notifies every window
  // on this queue. The property contains no pointers or download information.
  // Teardown drains pending callbacks before releasing the immutable name.
  const auto* bridge = static_cast<const DesktopBridge*>(context);
  PostMessageW(bridge->window_, kQueueChanged, 0, 0);
  HWND cursor = nullptr;
  while ((cursor = FindWindowExW(nullptr, cursor, L"FLUTTER_RUNNER_WIN32_WINDOW", nullptr))) {
    if (cursor != bridge->window_ && GetPropW(cursor, bridge->queue_name_.c_str())) {
      PostMessageW(cursor, kQueueChanged, 0, 0);
    }
  }
}

DesktopBridge::DesktopBridge(HWND window, flutter::BinaryMessenger* messenger)
    : queue_name_(dldm::queueEventName(L"view")),
      window_(window),
      channel_(messenger, "dldm/windows",
               &flutter::StandardMethodCodec::GetInstance()) {
  channel_.SetMethodCallHandler(
      [this](const flutter::MethodCall<>& call,
             std::unique_ptr<flutter::MethodResult<>> result) {
        try {
          if (call.method_name() == "scanWithDefender") {
            if (scan_reply_) {
              result->Success(Value("busy"));
              return;
            }
            const auto* path = call.arguments()
                ? std::get_if<std::string>(call.arguments()) : nullptr;
            if (!path || path->empty() || path->find('\0') != std::string::npos) {
              result->Success(Value("missing"));
              return;
            }
            // The scan may outlive this window. Keep all Flutter objects on
            // the platform thread, and pass no pointers in the window message.
            std::thread([owner = window_, file = std::wstring(winrt::to_hstring(*path))] {
              auto status = defender::Result::failed;
              try {
                status = defender::Scan(owner, file);
              } catch (...) {
                // Deliver a failure even when Windows could not start the scan.
              }
              PostMessageW(owner, kScanFinished, 0, static_cast<LPARAM>(status));
            }).detach();
            scan_reply_ = std::move(result);
            return;
          }
          HandleCall(call, result.get());
        } catch (...) {
          result->Error("windows", Label("nativeWindowsError",
              "Windows couldn't complete this action. Check the folder and its permissions."));
        }
      });
  // A pool wait posts back to the UI thread. No Dart callback runs off-thread.
  namespace session = dldm::session_note;
  session::joinEstablished();
  if (session::deferredJoin) {
    if (!RegisterWaitForSingleObject(&session_wait_, session::pendingProbe, SessionReady,
                                     window_, 3000, WT_EXECUTEONLYONCE)) {
      session_wait_ = nullptr;
      session::enroll();
    }
  } else {
    session::checkOverlap();
    if (session::joinedDesktop) {
      session_check_ = SetTimer(window_, kSessionCheck, 1900, nullptr) != 0;
    }
    if (!session_check_) session::completeProbe();
  }
  if (!session_check_ && !session_wait_) session::establish();
  SetPropW(window_, queue_name_.c_str(), window_);
  queue_event_ = CreateEventW(nullptr, FALSE, FALSE, queue_name_.c_str());
  if (queue_event_ && kQueueChanged &&
      !RegisterWaitForSingleObject(&queue_wait_, queue_event_, OnQueueEvent, this,
                                   INFINITE, WT_EXECUTEDEFAULT)) {
    queue_wait_ = nullptr;  // Periodic refresh still works.
  }
}

void DesktopBridge::FinishSessionCheck() {
  if (session_wait_) {
    UnregisterWaitEx(session_wait_, INVALID_HANDLE_VALUE);
    session_wait_ = nullptr;
  }
}

DesktopBridge::~DesktopBridge() {
  FinishSessionCheck();
  if (session_check_) KillTimer(window_, kSessionCheck);
  RemovePropW(window_, queue_name_.c_str());
  if (queue_wait_) UnregisterWaitEx(queue_wait_, INVALID_HANDLE_VALUE);
  if (queue_event_) CloseHandle(queue_event_);
  channel_.SetMethodCallHandler(nullptr);
}

std::string DesktopBridge::Label(const char* key, const char* fallback) const {
  const auto it = labels_.find(key);
  return it == labels_.end() ? fallback : it->second;
}

void DesktopBridge::HandleCall(const flutter::MethodCall<>& call,
                               flutter::MethodResult<>* result) {
  const auto& name = call.method_name();
  if (name == "setLabels") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
      result->Error("argument", Label("nativeInvalidLabels", "Invalid language setting."));
      return;
    }
    // Replace the entire table so missing keys cannot retain the previous locale.
    decltype(labels_) labels;
    for (const auto& [key, value] : *args) {
      const auto* id = std::get_if<std::string>(&key);
      const auto* text = std::get_if<std::string>(&value);
      if (!id || id->empty() || id->find('\0') != std::string::npos ||
          !text || text->find('\0') != std::string::npos) {
        result->Error("argument", Label("nativeInvalidLabels", "Invalid language setting."));
        return;
      }
      if (!text->empty()) labels.emplace(*id, *text);
    }
    labels_.swap(labels);
    // Only back off the metadata probe if this window can receive both a
    // direct event and the notification forwarded by another queue window.
    result->Success(Value(queue_wait_ != nullptr &&
                          GetPropW(window_, queue_name_.c_str()) == window_));
  } else if (name == "protectDownloadDefaults" || name == "unprotectDownloadDefaults") {
    const auto* bytes = call.arguments()
        ? std::get_if<dldm::SettingsBytes>(call.arguments()) : nullptr;
    if (!bytes) {
      result->Error("invalid", "Invalid download defaults");
      return;
    }
    Value data(dldm::transformDefaults(*bytes, name == "protectDownloadDefaults"));
    result->Success(data);
    auto& buffer = std::get<dldm::SettingsBytes>(data);
    SecureZeroMemory(buffer.data(), buffer.size());
  } else if (name == "browseFolder") {
    BrowseFolder(window_, Label("nativeChooseFolder", "Choose a download folder"),
                 Label("nativeSelectFolder", "Select Folder"), result);
  } else if (name == "showFolder" || name == "extensionFolder") {
    std::wstring directory;
    if (name == "showFolder") {
      const auto* text = std::get_if<std::string>(call.arguments());
      if (!text || text->empty() || text->find('\0') != std::string::npos ||
          text->back() == '\\') {
        result->Error("path", Label("nativeInvalidPath", "Invalid download path."));
        return;
      }
      const std::wstring path(winrt::to_hstring(*text));
      directory = path.substr(0, path.find_last_of(L'\\') + 1);
    } else {
      auto exe = desktop::cliPath();
      directory = exe.substr(0, exe.find_last_of(L'\\') + 1) + L"chromium";
    }
    if (!OpenDirectory(window_, directory)) {
      result->Error("folder", Label("nativeOpenFolderError",
          "Couldn't open the folder. Check that it still exists."));
      return;
    }
    result->Success();
  } else if (name == "setBrowserHost") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    const auto* edge = ReadFlag(args, "edge");
    const auto* enable = ReadFlag(args, "enable");
    if (!edge || !enable) {
      result->Error("argument", Label("nativeInvalidBrowserAction",
          "Choose a browser and whether to register or unregister the host."));
      return;
    }
    const auto status = desktop::updateBrowserHost(*edge, *enable);
    result->Success(Value(status.key ? Label(status.key, "Couldn't update the browser host.")
                                     : std::string{}));
  } else if (name == "showClosePrompt") {
    if (IsIconic(window_) || !IsWindowVisible(window_)) ShowWindow(window_, SW_RESTORE);
    result->Success();
  } else if (name == "exitApp") {
    // Never destroy the engine from its own method call handler.
    exiting_ = PostMessageW(window_, WM_CLOSE, 0, 0) != FALSE;
    if (exiting_) {
      result->Success();
    } else {
      result->Error("close", Label("nativeCloseError", "Couldn't close the window. Try again."));
    }
  } else {
    result->NotImplemented();
  }
}

bool DesktopBridge::HandleMessage(UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == kSessionReady && session_wait_) {
    FinishSessionCheck();
    dldm::session_note::enroll();
    dldm::session_note::establish();
    if (dldm::session_note::createdNote && !exiting_) {
      channel_.InvokeMethod("diagnosticsChanged", nullptr);
    }
    return true;
  }
  if (message == WM_TIMER && wparam == kSessionCheck && session_check_) {
    KillTimer(window_, kSessionCheck);
    session_check_ = false;
    const bool recovered = dldm::session_note::checkOverlap();
    dldm::session_note::completeProbe();
    dldm::session_note::establish();
    if (recovered && !exiting_) {
      channel_.InvokeMethod("diagnosticsChanged", nullptr);
    }
    return true;
  }
  if (kQueueChanged && message == kQueueChanged) {
    if (!hidden_ && !exiting_) channel_.InvokeMethod("queueChanged", nullptr);
    return true;
  }
  // A parent window can be minimized without Flutter observing the transition.
  if (message == WM_SIZE || message == WM_SHOWWINDOW) {
    const bool hidden = message == WM_SIZE ? wparam == SIZE_MINIMIZED
                                          : !wparam || IsIconic(window_);
    if (hidden != hidden_) {
      hidden_ = hidden;
      channel_.InvokeMethod("windowHidden", std::make_unique<Value>(hidden));
    }
  }
  if (message == kScanFinished) {
    if (scan_reply_) {
      auto reply = std::move(scan_reply_);
      reply->Success(Value(defender::Status(static_cast<defender::Result>(lparam))));
    }
    return true;
  }
  // The cached queue can be stale even in a visible window. Have the Dart
  // handler read the queue before every user-initiated close.
  if (message == WM_CLOSE && !exiting_ && !labels_.empty()) {
    channel_.InvokeMethod("requestClose", nullptr);
    return true;
  }
  return false;
}
