#pragma once
#include <dlfcn.h>
#include <glib.h>
#include <memory>
#include "../host_input.h"
#include "desktop.h"

class LinuxInput : public X11Input {
 public:
  std::unique_ptr<PortalDesktop> portal;
  bool load() {
    if (portal) return true;
    g_autofree char* file = g_file_read_link("/proc/self/exe", nullptr);
    if (!file) return false;
    g_autofree char* dir = g_path_get_dirname(file);
    g_autofree char* path =
        g_build_filename(dir, "lib", "libhs_wayland.so", nullptr);
    // Keep the module loaded for callbacks finishing after a window closes.
    static void* module = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!module) return false;
    auto create = reinterpret_cast<decltype(&hs_new_desktop)>(
        dlsym(module, "hs_new_desktop"));
    if (create) portal.reset(create());
    return portal != nullptr;
  }
  bool ready() const {
    return portal ? portal->controllable() : X11Input::ready();
  }
  bool move(double x, double y) {
    return portal ? portal->move(x, y) : X11Input::move(x, y);
  }
  bool buttons(unsigned old, unsigned next) {
    return portal ? portal->buttons(old, next) : X11Input::buttons(old, next);
  }
  bool key(uint32_t code, bool down) {
    return portal ? portal->key(code, down) : X11Input::key(code, down);
  }
};
