#include "desktop.h"
#include <libportal/portal.h>
#include <linux/input-event-codes.h>
#include <memory>
#include "video.h"

namespace {
constexpr auto devices =
    static_cast<XdpDeviceType>(XDP_DEVICE_KEYBOARD | XDP_DEVICE_POINTER);

// Keep a pending request alive until its last async callback, even when the
// application is quitting or the user cancels the invitation.
struct Grant {
  XdpPortal* portal = xdp_portal_new();
  GCancellable* cancel = g_cancellable_new();
  XdpSession* session = nullptr;
  bool control = false;
  unsigned node = 0;
  int width = 0, height = 0;
  Completion done = nullptr;
  void* context = nullptr;
  ~Grant() {
    if (session) {
      if (xdp_session_get_session_state(session) != XDP_SESSION_CLOSED)
        xdp_session_close(session);
      g_object_unref(session);
    }
    g_object_unref(cancel);
    g_object_unref(portal);
  }
  bool active() const {
    return session && !g_cancellable_is_cancelled(cancel) &&
           xdp_session_get_session_state(session) == XDP_SESSION_ACTIVE;
  }
  void finish(const char* error) {
    if (error && active()) xdp_session_close(session);
    done(context, error);
  }
  static void started(GObject* object, GAsyncResult* result, gpointer data) {
    std::unique_ptr<std::shared_ptr<Grant>> pending(
        static_cast<std::shared_ptr<Grant>*>(data));
    auto& grant = **pending;
    g_autoptr(GError) error = nullptr;
    if (!xdp_session_start_finish(XDP_SESSION(object), result, &error) ||
        !grant.active())
      return grant.finish("Sharing was cancelled or denied by the desktop.");
    auto* streams = xdp_session_get_streams(grant.session);
    if (!streams || g_variant_n_children(streams) != 1)
      return grant.finish("Select a single monitor in the sharing dialog.");
    g_autoptr(GVariant) props = nullptr;
    g_variant_get_child(streams, 0, "(u@a{sv})", &grant.node, &props);
    guint type = XDP_OUTPUT_MONITOR;
    g_variant_lookup(props, "source_type", "u", &type);
    if (!grant.node || type != XDP_OUTPUT_MONITOR)
      return grant.finish("The desktop did not provide a monitor stream.");
    if (grant.control) {
      if ((xdp_session_get_devices(grant.session) & devices) != devices)
        return grant.finish(
            "Pointer and keyboard access are required. You can start again in "
            "view-only mode.");
      if (!g_variant_lookup(props, "size", "(ii)", &grant.width,
                            &grant.height) ||
          grant.width <= 0 || grant.height <= 0)
        return grant.finish(
            "The desktop did not report the monitor size. Use view-only mode.");
    }
    grant.finish(nullptr);
  }
  static void created(GObject* object, GAsyncResult* result, gpointer data) {
    auto* pending = static_cast<std::shared_ptr<Grant>*>(data);
    auto& grant = **pending;
    g_autoptr(GError) error = nullptr;
    grant.session = grant.control
                        ? xdp_portal_create_remote_desktop_session_finish(
                              XDP_PORTAL(object), result, &error)
                        : xdp_portal_create_screencast_session_finish(
                              XDP_PORTAL(object), result, &error);
    if (!grant.session || g_cancellable_is_cancelled(grant.cancel)) {
      grant.finish(grant.control
                       ? "Remote control unavailable. Check your Remote "
                         "Desktop portal or try view-only mode."
                       : "Screen sharing unavailable. Check PipeWire and your "
                         "ScreenCast portal.");
      delete pending;
      return;
    }
    xdp_session_start(grant.session, nullptr, grant.cancel, started, data);
  }
};

class Wayland final : public PortalDesktop {
 public:
  ~Wayland() override { close(); }
  void request(bool control, Completion done, void* context) override {
    close();
    grant_ = std::make_shared<Grant>();
    grant_->control = control;
    grant_->done = done;
    grant_->context = context;
    auto* pending = new std::shared_ptr<Grant>(grant_);
    if (control) {
      xdp_portal_create_remote_desktop_session(
          grant_->portal, devices, XDP_OUTPUT_MONITOR,
          XDP_REMOTE_DESKTOP_FLAG_NONE, XDP_CURSOR_MODE_EMBEDDED,
          grant_->cancel, Grant::created, pending);
    } else {
      xdp_portal_create_screencast_session(
          grant_->portal, XDP_OUTPUT_MONITOR, XDP_SCREENCAST_FLAG_NONE,
          XDP_CURSOR_MODE_EMBEDDED, XDP_PERSIST_MODE_NONE, nullptr,
          grant_->cancel, Grant::created, pending);
    }
  }
  bool granted() const override { return grant_ && grant_->active(); }
  bool controllable() const override { return granted() && grant_->control; }
  bool capture(PushFrame push) override {
    if (!granted()) return false;
    connected_ = true;
    return video_.open(xdp_session_open_pipewire_remote(grant_->session),
                       grant_->node, push);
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
    if (grant_) g_cancellable_cancel(grant_->cancel);
    grant_.reset();
  }
  bool move(double x, double y) override {
    if (!controllable()) return false;
    xdp_session_pointer_position(grant_->session, grant_->node,
                                 x * (grant_->width - 1),
                                 y * (grant_->height - 1));
    return true;
  }
  bool buttons(unsigned old, unsigned next) override {
    if (!controllable()) return false;
    const int codes[] = {BTN_LEFT, BTN_MIDDLE, BTN_RIGHT};
    for (unsigned i = 0; i < 3; i++) {
      const unsigned mask = 1u << i;
      if ((old ^ next) & mask)
        xdp_session_pointer_button(
            grant_->session, codes[i],
            (next & mask) ? XDP_BUTTON_PRESSED : XDP_BUTTON_RELEASED);
    }
    // Continuous axes avoid inconsistent discrete-axis numbering in older
    // libportal.
    const int dx = ((next & 64) ? 1 : 0) - ((next & 32) ? 1 : 0);
    const int dy = ((next & 16) ? 1 : 0) - ((next & 8) ? 1 : 0);
    if (dx || dy) {
      xdp_session_pointer_axis(grant_->session, FALSE, dx * 15, dy * 15);
      xdp_session_pointer_axis(grant_->session, TRUE, 0, 0);
    }
    return true;
  }
  bool key(uint32_t code, bool down) override {
    if (!controllable()) return false;
    xdp_session_keyboard_key(grant_->session, TRUE, code,
                             down ? XDP_KEY_PRESSED : XDP_KEY_RELEASED);
    return true;
  }

 private:
  std::shared_ptr<Grant> grant_;
  bool connected_ = false;
  PortalVideo video_;
};
}  // namespace
extern "C" PortalDesktop* hs_new_desktop() { return new Wayland(); }
