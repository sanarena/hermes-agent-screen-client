#include "../../windows/runner/host_input.h"
#include <cassert>
#include <vector>
// CI can run without an interactive desktop. Verify the exact Win32 records
// without targeting another application on the build machine.
static std::vector<INPUT> events;
static UINT WINAPI collect(UINT count, LPINPUT value, int size) {
  assert(size == sizeof(INPUT));
  events.insert(events.end(), value, value + count);
  return count;
}
int main() {
  DesktopInput<WindowsInput> h;
  h.device.emit = collect;
  h.device.region = {0, 0, 640, 480};
  assert(!h.key('x', true) && !h.pointer(0, 0, 1));
  assert(h.arm() && !h.pointer(.5, -1, 0));
  assert(h.device.buttons(0, 1) && h.device.buttons(1, 4) &&
         h.device.buttons(4, 8 | 32));
  assert(events.size() == 6);
  assert(events[0].mi.dwFlags == MOUSEEVENTF_LEFTDOWN &&
         events[1].mi.dwFlags == MOUSEEVENTF_LEFTUP);
  assert(events[2].mi.dwFlags == MOUSEEVENTF_RIGHTDOWN &&
         events[3].mi.dwFlags == MOUSEEVENTF_RIGHTUP);
  assert(events[4].mi.dwFlags == MOUSEEVENTF_WHEEL &&
         events[4].mi.mouseData == WHEEL_DELTA);
  assert(events[5].mi.dwFlags == MOUSEEVENTF_HWHEEL &&
         static_cast<LONG>(events[5].mi.mouseData) == -WHEEL_DELTA);
  events.clear();
  assert(h.shortcut(false) && events.size() == 4);
  assert(events[0].ki.wVk == VK_LCONTROL && events[1].ki.wVk == 'V');
  assert(events[2].ki.dwFlags & KEYEVENTF_KEYUP);
  assert(events[3].ki.dwFlags & KEYEVENTF_KEYUP);
  assert(h.key(0xff53, true) &&
         (events.back().ki.dwFlags & KEYEVENTF_EXTENDEDKEY));
  h.disarm();
  assert(events.back().ki.dwFlags & KEYEVENTF_KEYUP);
  assert(!h.key('v', true));
}
