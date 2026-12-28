#pragma once
#include <gio/gio.h>
#include <algorithm>
#include <deque>
#include <memory>
#include <string>
#include "desktop.h"

namespace hs {
constexpr auto service = "org.freedesktop.portal.Desktop";
constexpr auto root = "/org/freedesktop/portal/desktop";
constexpr auto cast = "org.freedesktop.portal.ScreenCast";
constexpr auto remote = "org.freedesktop.portal.RemoteDesktop";
constexpr auto request = "org.freedesktop.portal.Request";
constexpr auto session = "org.freedesktop.portal.Session";
constexpr guint devices = 3;  // Keyboard and pointer.
constexpr guint monitor = 1, embedded = 2;

// All state belongs to the GTK main context. Both pointer coordinates and
// video refer to the same monitor selected in one system-owned dialog.
struct Grant : std::enable_shared_from_this<Grant> {
  GDBusConnection* bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  std::string path, pending;
  guint response = 0, closed = 0;
  bool control = false, active = false;
  unsigned node = 0;
  int width = 0, height = 0;
  Completion done = nullptr;
  void* context = nullptr;
  enum Step { Create, Devices, Sources, Start };
  ~Grant() {
    close();
    g_clear_object(&bus);
  }
  void clearRequest() {
    if (response) g_dbus_connection_signal_unsubscribe(bus, response);
    response = 0;
    pending.clear();
  }
  void finish(const char* message) {
    auto callback = done;
    done = nullptr;
    if (callback) callback(context, message);
  }
  void close() {
    active = false;
    queue.clear();
    if (!pending.empty()) {
      g_dbus_connection_call(bus, service, pending.c_str(), request, "Close",
                             nullptr, nullptr, G_DBUS_CALL_FLAGS_NONE, 2000,
                             nullptr, nullptr, nullptr);
      clearRequest();
    }
    if (closed) g_dbus_connection_signal_unsubscribe(bus, closed);
    closed = 0;
    if (!path.empty()) {
      g_dbus_connection_call(bus, service, path.c_str(), session, "Close",
                             nullptr, nullptr, G_DBUS_CALL_FLAGS_NONE, 2000,
                             nullptr, nullptr, nullptr);
      path.clear();
    }
    finish("Desktop sharing ended.");
  }
  void fail(const char* error) {
    finish(error);
    close();
  }
  struct Call {
    std::shared_ptr<Grant> grant;
    std::string token;
  };
  static void acknowledged(GObject* object, GAsyncResult* result,
                           gpointer data) {
    std::unique_ptr<Call> call(static_cast<Call*>(data));
    g_autoptr(GVariant) value = g_dbus_connection_call_finish(
        G_DBUS_CONNECTION(object), result, nullptr);
    auto& grant = *call->grant;
    if (grant.pending != call->token) return;
    const char* returned = nullptr;
    if (value) g_variant_get(value, "(&o)", &returned);
    if (!returned || grant.pending != returned)
      grant.fail(grant.control ? "Remote Desktop portal unavailable. Try "
                                 "sharing with control off."
                               : "ScreenCast portal unavailable. Check your "
                                 "desktop portal backend.");
  }
  Step step = Create;
  void begin(Step next) {
    if (!bus) return fail("A desktop session bus is required.");
    step = next;
    const auto token = "hs" + std::to_string(g_random_int());
    std::string sender = g_dbus_connection_get_unique_name(bus) + 1;
    std::replace(sender.begin(), sender.end(), '.', '_');
    pending = std::string(root) + "/request/" + sender + "/" + token;
    response = g_dbus_connection_signal_subscribe(
        bus, service, request, "Response", pending.c_str(), nullptr,
        G_DBUS_SIGNAL_FLAGS_NONE,
        [](GDBusConnection*, const char*, const char*, const char*, const char*,
           GVariant* args, gpointer data) {
          auto self = static_cast<Grant*>(data)->shared_from_this();
          self->clearRequest();
          guint result;
          g_autoptr(GVariant) values = nullptr;
          if (!g_variant_is_of_type(args, G_VARIANT_TYPE("(ua{sv})")))
            return self->fail("Invalid desktop response.");
          g_variant_get(args, "(u@a{sv})", &result, &values);
          if (result)
            return self->fail(
                "Sharing was cancelled or denied by the desktop.");
          self->advance(values);
        },
        this, nullptr);
    GVariantBuilder opts;
    g_variant_builder_init(&opts, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&opts, "{sv}", "handle_token",
                          g_variant_new_string(token.c_str()));
    if (next == Create)
      g_variant_builder_add(&opts, "{sv}", "session_handle_token",
                            g_variant_new_string(token.c_str()));
    if (next == Devices || next == Sources)
      g_variant_builder_add(
          &opts, "{sv}", "types",
          g_variant_new_uint32(next == Devices ? devices : monitor));
    if (next == Sources)
      g_variant_builder_add(&opts, "{sv}", "cursor_mode",
                            g_variant_new_uint32(embedded));
    const char* methods[] = {"CreateSession", "SelectDevices", "SelectSources",
                             "Start"};
    GVariant* args = next == Create ? g_variant_new("(a{sv})", &opts)
                     : next == Start
                         ? g_variant_new("(osa{sv})", path.c_str(), "", &opts)
                         : g_variant_new("(oa{sv})", path.c_str(), &opts);
    g_dbus_connection_call(
        bus, service, root, control && next != Sources ? remote : cast,
        methods[next], args, G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE,
        10000, nullptr, acknowledged, new Call{shared_from_this(), pending});
  }
  void advance(GVariant* values) {
    if (step == Create) {
      const char* handle = nullptr;
      if (!g_variant_lookup(values, "session_handle", "&s", &handle) ||
          !g_variant_is_object_path(handle))
        return fail("The portal could not start a sharing session.");
      path = handle;
      closed = g_dbus_connection_signal_subscribe(
          bus, service, session, "Closed", path.c_str(), nullptr,
          G_DBUS_SIGNAL_FLAGS_NONE,
          [](GDBusConnection*, const char*, const char*, const char*,
             const char*, GVariant*, gpointer data) {
            auto self = static_cast<Grant*>(data)->shared_from_this();
            self->path.clear();
            self->close();
          },
          this, nullptr);
      return begin(control ? Devices : Sources);
    }
    if (step == Devices) return begin(Sources);
    if (step == Sources) return begin(Start);
    g_autoptr(GVariant) streams =
        g_variant_lookup_value(values, "streams", G_VARIANT_TYPE("a(ua{sv})"));
    if (!streams || g_variant_n_children(streams) != 1)
      return fail("Select one monitor in the sharing dialog.");
    g_autoptr(GVariant) props = nullptr;
    g_variant_get_child(streams, 0, "(u@a{sv})", &node, &props);
    guint type = monitor, allowed = 0;
    g_variant_lookup(props, "source_type", "u", &type);
    if (!node || type != monitor)
      return fail("The desktop did not provide a monitor stream.");
    if (control) {
      if (!g_variant_lookup(values, "devices", "u", &allowed) ||
          (allowed & devices) != devices)
        return fail(
            "Allow pointer and keyboard access or start again in view-only "
            "mode.");
      if (!g_variant_lookup(props, "size", "(ii)", &width, &height) ||
          width <= 0 || height <= 0)
        return fail(
            "The desktop did not report the monitor size. Use view-only mode.");
    }
    active = true;
    finish(nullptr);
  }
  int openVideo() {
    g_autoptr(GUnixFDList) fds = nullptr;
    g_autoptr(GVariant) value = g_dbus_connection_call_with_unix_fd_list_sync(
        bus, service, root, cast, "OpenPipeWireRemote",
        g_variant_new("(oa{sv})", path.c_str(), nullptr), G_VARIANT_TYPE("(h)"),
        G_DBUS_CALL_FLAGS_NONE, 3000, nullptr, &fds, nullptr, nullptr);
    int index = -1;
    if (value) g_variant_get(value, "(h)", &index);
    if (!fds || index < 0 || index >= g_unix_fd_list_get_length(fds)) return -1;
    return g_unix_fd_list_get(fds, index, nullptr);
  }

  // Portal calls may be dispatched on different worker threads. Wait for
  // each acknowledgement before sending the next edge. Coalesce only motion.
  struct Event {
    std::string method;
    GVariant* args;
    Event(const char* name, GVariant* value)
        : method(name), args(g_variant_ref_sink(value)) {}
    Event(const Event&) = delete;
    ~Event() { g_variant_unref(args); }
  };
  std::deque<Event> queue;
  bool sending = false;
  void send() {
    if (sending || queue.empty() || !active) return;
    sending = true;
    const auto& e = queue.front();
    g_dbus_connection_call(
        bus, service, root, remote, e.method.c_str(), e.args,
        G_VARIANT_TYPE_UNIT, G_DBUS_CALL_FLAGS_NONE, 2000, nullptr,
        [](GObject* object, GAsyncResult* result, gpointer data) {
          std::unique_ptr<std::shared_ptr<Grant>> ref(
              static_cast<std::shared_ptr<Grant>*>(data));
          g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
              G_DBUS_CONNECTION(object), result, nullptr);
          auto& self = **ref;
          self.sending = false;
          if (!reply)
            self.close();
          else
            self.send();
        },
        new std::shared_ptr<Grant>(shared_from_this()));
    queue.pop_front();
  }
  void input(const char* name, GVariant* args) {
    if (!queue.empty() && queue.back().method == name &&
        queue.back().method == "NotifyPointerMotionAbsolute")
      queue.pop_back();
    queue.emplace_back(name, args);
    if (queue.size() > 512) return close();
    send();
  }
};
}  // namespace hs
