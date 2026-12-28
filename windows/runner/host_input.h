#pragma once
#include <windows.h>
#include <cmath>
#include <map>
#include "../../native/desktop/input.h"

class WindowsInput {
 public:
  RECT region{};
  decltype(&SendInput) emit = &SendInput;
  bool ready() const {
    return region.right > region.left && region.bottom > region.top;
  }
  void flush() {}
  bool move(double x, double y) {
    const auto to_axis = [](double fraction, LONG start, LONG end, int offset,
                            int extent) {
      return static_cast<LONG>(std::lround(
          65535.0 * (start - offset + fraction * (end - start - 1)) /
          (extent - 1)));
    };
    const int width = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    const int height = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (width <= 1 || height <= 1) return false;
    INPUT input{};
    input.type = INPUT_MOUSE;
    input.mi.dwFlags =
        MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK;
    input.mi.dx = to_axis(x, region.left, region.right,
                          GetSystemMetrics(SM_XVIRTUALSCREEN), width);
    input.mi.dy = to_axis(y, region.top, region.bottom,
                          GetSystemMetrics(SM_YVIRTUALSCREEN), height);
    return emit(1, &input, sizeof(INPUT)) == 1;
  }
  bool buttons(unsigned old, unsigned next) {
    const DWORD down[] = {MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_MIDDLEDOWN,
                          MOUSEEVENTF_RIGHTDOWN};
    const DWORD up[] = {MOUSEEVENTF_LEFTUP, MOUSEEVENTF_MIDDLEUP,
                        MOUSEEVENTF_RIGHTUP};
    for (unsigned i = 0; i < 7; ++i) {
      const auto bit = 1u << i;
      if (!((old ^ next) & bit)) continue;
      INPUT input{};
      input.type = INPUT_MOUSE;
      if (i < 3) {
        input.mi.dwFlags = (next & bit) ? down[i] : up[i];
      } else {
        input.mi.dwFlags = i < 5 ? MOUSEEVENTF_WHEEL : MOUSEEVENTF_HWHEEL;
        input.mi.mouseData =
            static_cast<DWORD>((i == 3 || i == 6) ? WHEEL_DELTA : -WHEEL_DELTA);
      }
      if (!emit(1, &input, sizeof(INPUT))) return false;
    }
    return true;
  }
  static WORD vk(uint32_t sym) {
    if (sym >= 0xffbe && sym <= 0xffd5)
      return static_cast<WORD>(VK_F1 + (sym - 0xffbe));
    if (sym >= 0xffb0 && sym <= 0xffb9)
      return static_cast<WORD>(VK_NUMPAD0 + sym - 0xffb0);
    static const std::map<uint32_t, int> codes = {
        {0xff08, VK_BACK},     {0xff09, VK_TAB},      {0xff0d, VK_RETURN},
        {0xff1b, VK_ESCAPE},   {0xff50, VK_HOME},     {0xff51, VK_LEFT},
        {0xff52, VK_UP},       {0xff53, VK_RIGHT},    {0xff54, VK_DOWN},
        {0xff55, VK_PRIOR},    {0xff56, VK_NEXT},     {0xff57, VK_END},
        {0xff63, VK_INSERT},   {0xffff, VK_DELETE},   {0xff8d, VK_RETURN},
        {0xff13, VK_PAUSE},    {0xffe1, VK_LSHIFT},   {0xffe2, VK_RSHIFT},
        {0xffe3, VK_LCONTROL}, {0xffe4, VK_RCONTROL}, {0xffe5, VK_CAPITAL},
        {0xffe9, VK_LMENU},    {0xffea, VK_RMENU},    {0xffeb, VK_LWIN},
        {0xffec, VK_RWIN},     {0xff67, VK_APPS},     {0xff61, VK_SNAPSHOT},
        {0xff7f, VK_NUMLOCK},  {0xffaa, VK_MULTIPLY}, {0xffab, VK_ADD},
        {0xffad, VK_SUBTRACT}, {0xffae, VK_DECIMAL},  {0xffaf, VK_DIVIDE}};
    auto item = codes.find(sym);
    if (item != codes.end()) return static_cast<WORD>(item->second);
    if (sym < 32 || sym > 126) return 0;
    const auto k = VkKeyScanW(static_cast<WCHAR>(sym));
    return k == -1 ? 0 : LOBYTE(k);
  }
  bool key(uint32_t sym, bool down) {
    auto keycode = vk(sym);
    // A soft keyboard sends the final character, without a Shift key event.
    if (sym >= 32 && sym <= 126 && keycode &&
        HIBYTE(VkKeyScanW(static_cast<WCHAR>(sym))) != 0 &&
        !(GetAsyncKeyState(VK_SHIFT) & 0x8000))
      keycode = 0;
    const bool extended = (sym >= 0xff50 && sym <= 0xff57) || sym == 0xff63 ||
                          sym == 0xffff || sym == 0xffe4 || sym == 0xffea ||
                          sym == 0xff8d || sym == 0xffeb || sym == 0xffec ||
                          sym == 0xffaf;
    INPUT input{};
    input.type = INPUT_KEYBOARD;
    input.ki.dwFlags = down ? 0 : KEYEVENTF_KEYUP;
    if (keycode) {
      input.ki.wVk = keycode;
      if (extended) input.ki.dwFlags |= KEYEVENTF_EXTENDEDKEY;
      return emit(1, &input, sizeof(INPUT)) == 1;
    }
    if ((sym >= 0xff00 && sym <= 0xffff) || sym < 32) return true;
    const auto cp = sym & 0x00ffffff;
    if (cp > 0x10ffff || (cp >= 0xd800 && cp <= 0xdfff)) return false;
    input.ki.dwFlags |= KEYEVENTF_UNICODE;
    if (cp > 0xffff) {
      input.ki.wScan = static_cast<WORD>(0xd800 + ((cp - 0x10000) >> 10));
      if (!emit(1, &input, sizeof(INPUT))) return false;
      input.ki.wScan = static_cast<WORD>(0xdc00 + (cp & 0x3ff));
    } else {
      input.ki.wScan = static_cast<WORD>(cp);
    }
    return emit(1, &input, sizeof(INPUT)) == 1;
  }
};
