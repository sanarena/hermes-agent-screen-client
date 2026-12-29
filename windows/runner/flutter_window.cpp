#include "flutter_window.h"
#include "host_bridge.h"
#include "utils.h"
#include <shellapi.h>

#include <optional>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  flutter::MethodChannel<flutter::EncodableValue> monitor(
      flutter_controller_->engine()->messenger(), "dev.hermesscreens/windows",
      &flutter::StandardMethodCodec::GetInstance());
  monitor.SetMethodCallHandler([](const auto& call, auto result) {
    if (call.method_name() != "cpu") {
      result->NotImplemented();
      return;
    }
    FILETIME idle{}, kernel{}, user{};
    if (!GetSystemTimes(&idle, &kernel, &user)) {
      result->Success();
      return;
    }
    auto ticks = [](FILETIME t) -> int64_t {
      return (static_cast<int64_t>(t.dwHighDateTime) << 32) | t.dwLowDateTime;
    };
    // Windows includes idle time in kernel time.
    const auto total = ticks(kernel) + ticks(user);
    result->Success(flutter::EncodableValue(flutter::EncodableList{
        flutter::EncodableValue(total - ticks(idle)),
        flutter::EncodableValue(total), flutter::EncodableValue(0)}));
  });
  flutter::MethodChannel<flutter::EncodableValue> drops(
      flutter_controller_->engine()->messenger(), "dev.hermesscreens/sftp-drag",
      &flutter::StandardMethodCodec::GetInstance());
  drops.SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* enabled = std::get_if<bool>(call.arguments());
    if (call.method_name() != "enabled" || !enabled) {
      result->NotImplemented();
      return;
    }
    DragAcceptFiles(GetHandle(), *enabled);
    result->Success();
  });
  host_ = std::make_unique<HostBridge>(GetHandle(), flutter_controller_->engine()->messenger());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  host_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (host_) host_->message(message,wparam);
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_DROPFILES: {
      const auto drop = reinterpret_cast<HDROP>(wparam);
      flutter::EncodableList paths;
      const UINT count = DragQueryFileW(drop, 0xffffffff, nullptr, 0);
      for (UINT i = 0; i < count; ++i) {
        const UINT length = DragQueryFileW(drop, i, nullptr, 0);
        std::vector<wchar_t> path(length + 1);
        if (!length || DragQueryFileW(drop, i, path.data(), length + 1) != length) {
          paths.clear();
          break;
        }
        paths.emplace_back(Utf8FromUtf16(path.data()));
      }
      DragFinish(drop);
      if (flutter_controller_ && !paths.empty()) {
        flutter::MethodChannel<flutter::EncodableValue> drops(
            flutter_controller_->engine()->messenger(), "dev.hermesscreens/sftp-drag",
            &flutter::StandardMethodCodec::GetInstance());
        drops.InvokeMethod("drop", std::make_unique<flutter::EncodableValue>(paths));
      }
      return 0;
    }
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
