#include "desktop.h"
#include <linux/input-event-codes.h>
#include "session.h"
#include "video.h"

namespace {
class Wayland final : public PortalDesktop {
 public:
  ~Wayland() override { close(); }
  void request(bool control, Completion done, void* context) override {
    close();
    grant_ = std::make_shared<hs::Grant>();
    grant_->control = control;
    grant_->done = done;
    grant_->context = context;
    grant_->begin(hs::Grant::Create);
  }
  bool granted() const override { return grant_ && grant_->active; }
  bool controllable() const override { return granted() && grant_->control; }
  bool capture(PushFrame push, bool noPointer, bool noKeyboard) override {
    if (!granted()) return false;
    connected_ = true;
    if (!video_.open(grant_->openVideo(), grant_->node, push)) return false;
    // Mutter creates missing virtual devices lazily. Let Wayland clients
    // bind the new seat before the viewer's first real input reaches them.
    if (controllable() && noPointer)
      grant_->input("NotifyPointerMotion",
                    g_variant_new("(oa{sv}dd)", path(), nullptr, 0., 0.));
    if (controllable() && noKeyboard) {
      for (guint state : {1u, 0u})
        grant_->input(
            "NotifyKeyboardKeycode",
            g_variant_new("(oa{sv}iu)", path(), nullptr, KEY_RESERVED, state));
    }
    return true;
  }
  bool healthy() const override {
    return granted() && (!connected_ || video_.healthy());
  }
  void pace(int rate) override { video_.pace(rate); }
  void disconnect() override {
    connected_ = false;
    video_.stop();
  }
  void close() override {
    disconnect();
    if (grant_) grant_->close();
    grant_.reset();
  }
  bool move(double x, double y) override {
    if (!controllable()) return false;
    grant_->input(
        "NotifyPointerMotionAbsolute",
        g_variant_new("(oa{sv}udd)", path(), nullptr, grant_->node,
                      x * (grant_->width - 1), y * (grant_->height - 1)));
    return granted();
  }
  bool buttons(unsigned old, unsigned next) override {
    if (!controllable()) return false;
    const int codes[] = {BTN_LEFT, BTN_MIDDLE, BTN_RIGHT};
    for (unsigned i = 0; i < 3 && granted(); i++) {
      const unsigned mask = 1u << i;
      if ((old ^ next) & mask)
        grant_->input("NotifyPointerButton",
                      g_variant_new("(oa{sv}iu)", path(), nullptr, codes[i],
                                    (next & mask) ? 1u : 0u));
    }
    for (unsigned i = 3; i < 7 && granted(); i++) {
      if (next & (1u << i))
        grant_->input(
            "NotifyPointerAxisDiscrete",
            g_variant_new("(oa{sv}ui)", path(), nullptr, i < 5 ? 0u : 1u,
                          (i == 3 || i == 5) ? -1 : 1));
    }
    return granted();
  }
  bool key(uint32_t code, bool down) override {
    if (!controllable()) return false;
    grant_->input("NotifyKeyboardKeysym",
                  g_variant_new("(oa{sv}iu)", path(), nullptr,
                                static_cast<int>(code), down ? 1u : 0u));
    return granted();
  }

 private:
  const char* path() const { return grant_->path.c_str(); }
  std::shared_ptr<hs::Grant> grant_;
  bool connected_ = false;
  PortalVideo video_;
};
}  // namespace
extern "C" PortalDesktop* hs_new_desktop() { return new Wayland(); }
