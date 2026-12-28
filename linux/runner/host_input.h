#pragma once
#include <X11/XKBlib.h>
#include <X11/extensions/XTest.h>
#include <X11/keysym.h>
#include <cmath>

#include "../../native/desktop/input.h"

class X11Input {
 public:
  Display* display = nullptr;
  int screen = 0, left = 0, top = 0, width = 0, height = 0;
  bool ready() const {
    int a, b, c, d;
    return display && width > 0 && height > 0 &&
           XTestQueryExtension(display, &a, &b, &c, &d);
  }
  void flush() {
    if (display) XFlush(display);
  }
  bool move(double x, double y) {
    return XTestFakeMotionEvent(
        display, screen, left + static_cast<int>(std::lround(x * (width - 1))),
        top + static_cast<int>(std::lround(y * (height - 1))), CurrentTime);
  }
  bool buttons(unsigned old, unsigned next) {
    for (unsigned i = 0; i < 7; ++i) {
      const auto bit = 1u << i;
      if (!((old ^ next) & bit)) continue;
      if (!XTestFakeButtonEvent(display, i + 1, (next & bit) != 0, CurrentTime))
        return false;
      if (i >= 3 && !XTestFakeButtonEvent(display, i + 1, False, CurrentTime))
        return false;
    }
    return true;
  }
  bool key(uint32_t sym, bool down) {
    auto code = XKeysymToKeycode(display, sym);
    if (!code && sym >= 0x01000020 && sym <= 0x010000ff)
      code = XKeysymToKeycode(display, sym & 255);
    if (!code) return true;  // Unmapped on the host layout.
    const bool shift = sym == XK_Shift_L || sym == XK_Shift_R;
    if (shift) {
      if (down)
        shifts_.insert(sym);
      else
        shifts_.erase(sym);
    }
    const auto left_shift = XKeysymToKeycode(display, XK_Shift_L);
    const bool shifted = !shift && shifts_.empty() && left_shift &&
                         XkbKeycodeToKeysym(display, code, 0, 0) != sym &&
                         XkbKeycodeToKeysym(display, code, 0, 1) == sym;
    if (shifted && down && synthetic_.insert(sym).second &&
        synthetic_.size() == 1)
      XTestFakeKeyEvent(display, left_shift, True, CurrentTime);
    bool ok = XTestFakeKeyEvent(display, code, down, CurrentTime);
    if (!down && synthetic_.erase(sym) && synthetic_.empty() && shifts_.empty())
      XTestFakeKeyEvent(display, left_shift, False, CurrentTime);
    return ok;
  }

 private:
  std::set<uint32_t> shifts_, synthetic_;
};
