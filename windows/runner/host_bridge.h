#pragma once
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>
#include <wtsapi32.h>
#include <shellapi.h>
#include <algorithm>
#include <string>
#include <vector>
#include "host_input.h"
#include "login_item.h"

class HostBridge {
  using Value = flutter::EncodableValue;
  using List = flutter::EncodableList;
  using Bytes = std::vector<uint8_t>;
  HWND window_;
  DesktopInput<WindowsInput> input_;
  bool hosting_ = false;
  bool paused_ = false;
  NOTIFYICONDATAW attention_{};

  void alert() {
    FLASHWINFO flash{sizeof(FLASHWINFO), window_, FLASHW_TRAY, 3, 0};
    FlashWindowEx(&flash);
    if (!attention_.cbSize) {
      attention_.cbSize = sizeof(attention_);
      attention_.hWnd = window_;
      attention_.uID = 46;
      attention_.uFlags = NIF_ICON | NIF_TIP;
      attention_.hIcon = LoadIconW(nullptr, IDI_INFORMATION);
      wcscpy_s(attention_.szTip, L"ScreenRobin");
      if (!Shell_NotifyIconW(NIM_ADD, &attention_)) {
        attention_ = {};
        return;
      }
    }
    attention_.uFlags = NIF_INFO;
    attention_.dwInfoFlags = NIIF_INFO;
    wcscpy_s(attention_.szInfoTitle, L"ScreenRobin");
    wcscpy_s(attention_.szInfo, L"An agent needs your attention.");
    Shell_NotifyIconW(NIM_MODIFY, &attention_);
  }
  flutter::MethodChannel<Value> channel_;

  static BOOL CALLBACK monitor(HMONITOR, HDC, LPRECT rect, LPARAM data) {
    reinterpret_cast<std::vector<RECT>*>(data)->push_back(*rect);
    return TRUE;
  }
  bool choose(const Value* args) {
    const auto index = args ? std::get_if<int32_t>(args) : nullptr;
    if (!index || *index < 0) return false;
    std::vector<RECT> monitors;
    if (!EnumDisplayMonitors(nullptr, nullptr, monitor,
                             reinterpret_cast<LPARAM>(&monitors)) ||
        static_cast<size_t>(*index) >= monitors.size())
      return false;
    input_.device.region = monitors[*index];
    return input_.device.ready();
  }
  bool event(const Value* args) {
    const auto* list = args ? std::get_if<List>(args) : nullptr;
    if (!list || list->size() < 3) return false;
    const auto* tag = std::get_if<std::string>(&list->at(0));
    if (!tag) return false;
    if (*tag == "key") {
      const auto* sym = std::get_if<int32_t>(&list->at(1));
      const auto* down = std::get_if<bool>(&list->at(2));
      return sym && down && input_.key(*sym, *down);
    }
    if (*tag != "pointer" || list->size() != 4) return false;
    const auto* x = std::get_if<double>(&list->at(1));
    const auto* y = std::get_if<double>(&list->at(2));
    const auto* mask = std::get_if<int32_t>(&list->at(3));
    return x && y && mask && input_.pointer(*x, *y, *mask);
  }
  bool png(const Value* args, Value& response, bool write) {
    const auto* bytes = args ? std::get_if<Bytes>(args) : nullptr;
    constexpr size_t limit = 24 * 1024 * 1024;
    const UINT format = RegisterClipboardFormatW(L"PNG");
    if (!format || !OpenClipboard(window_)) return false;
    bool ok = false;
    if (!write) {
      auto data = GetClipboardData(format);
      auto length = data ? GlobalSize(data) : 0;
      if (length && length <= limit) {
        auto* p = static_cast<const uint8_t*>(GlobalLock(data));
        if (p) {
          response = Value(Bytes(p, p + length));
          GlobalUnlock(data);
        }
      }
      ok = true;
    } else if (bytes && !bytes->empty() && bytes->size() <= limit) {
      auto mem = GlobalAlloc(GMEM_MOVEABLE, bytes->size());
      auto* ptr = mem ? GlobalLock(mem) : nullptr;
      if (ptr) {
        memcpy(ptr, bytes->data(), bytes->size());
        GlobalUnlock(mem);
        ok = EmptyClipboard() && SetClipboardData(format, mem) != nullptr;
      }
      if (!ok && mem) GlobalFree(mem);
    }
    CloseClipboard();
    return ok;
  }

 public:
  HostBridge(HWND window, flutter::BinaryMessenger* messenger)
      : window_(window),
        channel_(messenger, "dev.hermesscreens/host",
                 &flutter::StandardMethodCodec::GetInstance()) {
    WTSRegisterSessionNotification(window_, NOTIFY_FOR_THIS_SESSION);
    channel_.SetMethodCallHandler([this](const auto& call, auto result) {
      const auto& op = call.method_name();
      const Value* args = call.arguments();
      bool ok = true;
      Value response;
      if (op == "hostingAvailable") {
        HDESK desktop = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS);
        bool ready = desktop && !paused_;
        if (desktop) CloseDesktop(desktop);
        response = Value(ready);
      } else if (op == "allowAlerts") {
        response = Value(true);
      } else if (op == "alert") {
        alert();
      } else if (op == "loginItem") {
        response = Value(login_item::currentUser(args ? std::get_if<bool>(args) : nullptr));
      } else if (op == "status") {
        hosting_ = args && std::holds_alternative<std::string>(*args);
        if (!hosting_) input_.disarm();
      } else if (op == "authorize")
        response = Value(choose(args));
      else if (op == "arm")
        ok = hosting_ && choose(args) && input_.arm();
      else if (op == "release")
        input_.release();
      else if (op == "disarm")
        input_.disarm();
      else if (op == "input")
        ok = hosting_ && input_.active() && event(args);
      else if (op == "count")
        response = Value(static_cast<int64_t>(GetClipboardSequenceNumber()));
      else if (op == "shortcut") {
        auto tag = args ? std::get_if<std::string>(args) : nullptr;
        ok = tag && input_.active() && input_.shortcut(*tag == "c");
      } else if (op == "readPng" || op == "writePng")
        ok = png(args, response, op == "writePng");
      else {
        result->NotImplemented();
        return;
      }
      if (ok)
        result->Success(response);
      else
        result->Error("control", "Desktop input or clipboard unavailable.");
    });
  }
  ~HostBridge() {
    input_.disarm();
    if (attention_.cbSize) Shell_NotifyIconW(NIM_DELETE, &attention_);
    WTSUnRegisterSessionNotification(window_);
    channel_.SetMethodCallHandler(nullptr);
  }
  void message(UINT msg, WPARAM w) {
    if (msg == WM_WTSSESSION_CHANGE && w == WTS_SESSION_UNLOCK) {
      paused_ = false;
      channel_.InvokeMethod("resumeHosting", nullptr);
      return;
    }
    if (msg == WM_WTSSESSION_CHANGE && w == WTS_SESSION_LOCK) {
      input_.disarm();
      hosting_ = false;
      paused_ = true;
      channel_.InvokeMethod("pauseHosting", nullptr);
      return;
    }
    if (!hosting_ && !paused_) return;
    if (msg == WM_DISPLAYCHANGE ||
        (msg == WM_POWERBROADCAST && w == PBT_APMSUSPEND) ||
        (msg == WM_WTSSESSION_CHANGE &&
         (w == WTS_CONSOLE_DISCONNECT || w == WTS_REMOTE_DISCONNECT ||
          w == WTS_SESSION_LOGOFF))) {
      input_.disarm();
      hosting_ = false;
      channel_.InvokeMethod("stop", nullptr);
    }
  }
};
