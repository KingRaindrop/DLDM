#ifndef RUNNER_DESKTOP_BRIDGE_H_
#define RUNNER_DESKTOP_BRIDGE_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>
#include <map>
#include <memory>
#include <string>

// Platform methods live on the runner's UI thread. The channel must be
// unregistered before the Flutter engine is released.
class DesktopBridge {
 public:
  DesktopBridge(HWND window, flutter::BinaryMessenger* messenger);
  ~DesktopBridge();
  bool HandleMessage(UINT message, WPARAM wparam, LPARAM lparam);

 private:
  static void CALLBACK OnQueueEvent(void* context, BOOLEAN);
  void FinishSessionCheck();
  void HandleCall(const flutter::MethodCall<>& call, flutter::MethodResult<>* result);
  std::string Label(const char* key, const char* fallback) const;

  HANDLE queue_event_ = nullptr;
  HANDLE queue_wait_ = nullptr;
  const std::wstring queue_name_;
  HWND window_;
  flutter::MethodChannel<> channel_;
  std::unique_ptr<flutter::MethodResult<>> scan_reply_;
  std::map<std::string, std::string> labels_;
  bool hidden_ = false;
  bool session_check_ = false;
  HANDLE session_wait_ = nullptr;
  bool exiting_ = false;
};

#endif  // RUNNER_DESKTOP_BRIDGE_H_
