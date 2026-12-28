#pragma once

#include <cmath>
#include <cstdint>
#include <set>

// Only the host's UI thread owns this state. A disconnect, permission loss
// or a hand-back must release the buttons and keys belonging to this viewer.
template <class Device>
class DesktopInput {
 public:
  Device device;
  bool arm() {
    disarm();
    armed_ = device.ready();
    return armed_;
  }
  bool active() const { return armed_; }
  void release() {
    if (!armed_) return;
    if (mask_) device.buttons(mask_, 0);
    for (auto code : held_) device.key(code, false);
    mask_ = 0;
    held_.clear();
    device.flush();
  }
  void disarm() {
    release();
    armed_ = false;
  }
  bool pointer(double x, double y, int64_t mask) {
    if (!armed_ || !std::isfinite(x) || !std::isfinite(y) || x < 0 || y < 0 ||
        x > 1 || y > 1 || mask < 0 || mask > 127)
      return false;
    const auto next = static_cast<unsigned>(mask);
    if (!device.move(x, y)) return false;
    const bool ok = device.buttons(mask_, next);
    mask_ = next & 7;
    device.flush();
    return ok;
  }
  bool key(int64_t code, bool down) {
    if (!armed_ || code <= 0 || code > 0x0110ffff) return false;
    auto sym = static_cast<uint32_t>(code);
    if (down) {
      if (held_.size() >= 128 && !held_.count(sym)) return false;
      held_.insert(sym);
    } else if (!held_.erase(sym)) {
      return true;
    }
    const bool ok = device.key(sym, down);
    device.flush();
    return ok;
  }
  bool shortcut(bool copy) {
    if (!armed_) return false;
    release();
    const auto letter = copy ? 'c' : 'v';
    const bool ok = key(0xffe3, true) && key(letter, true);
    release();
    return ok;
  }

 private:
  bool armed_ = false;
  unsigned mask_ = 0;
  std::set<uint32_t> held_;
};
