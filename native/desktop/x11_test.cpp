// Run only inside the private Xvfb server created by the test runner.
#include "../../linux/runner/host_input.h"
#include <cassert>
#include <cstdio>
#include <vector>
int main() {
  DesktopInput<X11Input> h;
  auto& x = h.device;
  Display* d = x.display = XOpenDisplay(nullptr);
  assert(d);
  x.screen = DefaultScreen(d);
  x.width = 640;
  x.height = 480;
  Window w = XCreateSimpleWindow(d, DefaultRootWindow(d), 0, 0, x.width,
                                 x.height, 0, 0, 0);
  XSelectInput(d, w,
               ButtonPressMask | ButtonReleaseMask | KeyPressMask |
                   KeyReleaseMask | PointerMotionMask);
  XMapRaised(d, w);
  XSetInputFocus(d, w, RevertToParent, CurrentTime);
  XSync(d, True);
  assert(!h.key('a', true) && !h.pointer(0, 0, 1));
  assert(h.arm());
  assert(!h.pointer(-1, 0, 1) && !h.pointer(0, 1, 128));
  assert(h.pointer(.5, .5, 1) && h.pointer(1, 1, 1) && h.pointer(1, 1, 0));
  for (int button : {4, 8, 16, 32, 64}) {
    assert(h.pointer(.5, .5, button) && h.pointer(.5, .5, 0));
  }
  assert(h.shortcut(true));
  assert(h.key(XK_a, true) && h.pointer(.5, .5, 2));
  h.disarm();
  assert(!h.pointer(0, 0, 1));
  XSync(d, False);
  bool drag = false;
  std::vector<int> buttons, keys;
  while (XPending(d)) {
    XEvent e;
    XNextEvent(d, &e);
    if (e.type == MotionNotify && e.xmotion.x == 639 && e.xmotion.y == 479 &&
        (e.xmotion.state & Button1Mask))
      drag = true;
    if (e.type == ButtonPress || e.type == ButtonRelease)
      buttons.push_back((e.type == ButtonPress ? 1 : -1) *
                        static_cast<int>(e.xbutton.button));
    if (e.type == KeyPress || e.type == KeyRelease)
      keys.push_back((e.type == KeyPress ? 1 : -1) *
                     static_cast<int>(XLookupKeysym(&e.xkey, 0)));
  }
  assert(drag);
  assert((buttons ==
          std::vector<int>{1, -1, 3, -3, 4, -4, 5, -5, 6, -6, 7, -7, 2, -2}));
  const int ctrl = XK_Control_L;
  for (int k : keys) fprintf(stderr, "%d ", k);
  assert((keys == std::vector<int>{ctrl, 'c', -'c', -ctrl, 'a', -'a'}));
  XCloseDisplay(d);
}
