#pragma once
#include <cstdint>

// The runner loads the optional Wayland module only on Wayland. The PipeWire
// thread sends planar I420 directly to the existing WebRTC encoder.
using PushFrame = void (*)(int, int, const uint8_t*);
using Completion = void (*)(void*, const char*);
class PortalDesktop {
 public:
  virtual ~PortalDesktop() = default;
  virtual void request(bool control, Completion done, void* context) = 0;
  virtual bool granted() const = 0;
  virtual bool controllable() const = 0;
  virtual bool capture(PushFrame push, bool noPointer, bool noKeyboard) = 0;
  virtual bool healthy() const = 0;
  virtual void pace(int rate) = 0;
  virtual void disconnect() = 0;
  virtual void close() = 0;
  virtual bool move(double x, double y) = 0;
  virtual bool buttons(unsigned old, unsigned next) = 0;
  virtual bool key(uint32_t code, bool down) = 0;
};
extern "C" __attribute__((visibility("default"))) PortalDesktop*
hs_new_desktop();
extern "C" __attribute__((visibility("default"))) void hs_portal_frame(
    int width, int height, const uint8_t* pixels);
