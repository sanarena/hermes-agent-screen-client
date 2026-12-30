#pragma once
#include <flutter_linux/flutter_linux.h>
#include <gdk/gdkx.h>
#include <gtk/gtk.h>
#include <string>
#include <vector>
#include "wayland/input.h"
#include "login_item.h"

class HostBridge {
 public:
  explicit HostBridge(FlView* view) {
    auto* messenger = fl_engine_get_binary_messenger(fl_view_get_engine(view));
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    channel_ = fl_method_channel_new(messenger, "dev.hermesscreens/host",
                                     FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(
        channel_,
        [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
          static_cast<HostBridge*>(data)->handle(call);
        },
        this, nullptr);
    auto* display = gdk_display_get_default();
    wayland_ = !GDK_IS_X11_DISPLAY(display) || g_getenv("WAYLAND_DISPLAY") ||
               !g_strcmp0(g_getenv("XDG_SESSION_TYPE"), "wayland");
    if (!wayland_) {
      input_.device.display = gdk_x11_display_get_xdisplay(display);
      input_.device.screen = DefaultScreen(input_.device.display);
    }
    clipboard_ = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
    g_signal_connect(
        clipboard_, "owner-change",
        G_CALLBACK(+[](GtkClipboard*, GdkEventOwnerChange*, gpointer data) {
          static_cast<HostBridge*>(data)->count_++;
        }),
        this);
    g_signal_connect(gdk_screen_get_default(), "monitors-changed",
                     G_CALLBACK(+[](GdkScreen*, gpointer data) {
                       static_cast<HostBridge*>(data)->stop();
                     }),
                     this);
    g_autoptr(GError) error = nullptr;
    bus_ = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
    if (bus_) {
      for (const char* iface :
           {"org.freedesktop.ScreenSaver", "org.gnome.ScreenSaver",
            "org.kde.screensaver"}) {
        watches_.push_back(g_dbus_connection_signal_subscribe(
            bus_, nullptr, iface, "ActiveChanged", nullptr, nullptr,
            G_DBUS_SIGNAL_FLAGS_NONE,
            [](GDBusConnection*, const gchar*, const gchar*, const gchar*,
               const gchar*, GVariant* args, gpointer data) {
              if (!g_variant_is_of_type(args, G_VARIANT_TYPE("(b)"))) return;
              gboolean active = FALSE;
              g_variant_get(args, "(b)", &active);
              static_cast<HostBridge*>(data)->lockChanged(active != FALSE);
            },
            this, nullptr));
      }
    }
  }
  ~HostBridge() {
    shutdown();
    if (bus_) {
      for (auto watch : watches_)
        g_dbus_connection_signal_unsubscribe(bus_, watch);
      g_object_unref(bus_);
    }
    g_signal_handlers_disconnect_by_data(clipboard_, this);
    g_signal_handlers_disconnect_by_data(gdk_screen_get_default(), this);
    fl_method_channel_set_method_call_handler(channel_, nullptr, nullptr,
                                              nullptr);
    g_object_unref(channel_);
  }

 private:
  DesktopInput<LinuxInput> input_;
  bool wayland_ = false;
  guint monitor_ = 0;
  bool capturing_ = false;
  void disconnect() {
    input_.disarm();
    if (input_.device.portal) {
      input_.device.portal->disconnect();
      hs_portal_frame(0, 0, nullptr);
    }
    capturing_ = false;
  }
  void shutdown() {
    if (monitor_) {
      g_source_remove(monitor_);
      monitor_ = 0;
    }
    disconnect();
    if (input_.device.portal) input_.device.portal->close();
  }
  void watch() {
    if (monitor_) return;
    monitor_ = g_timeout_add(
        250,
        [](gpointer data) -> gboolean {
          auto* self = static_cast<HostBridge*>(data);
          if (self->input_.device.portal->healthy()) return G_SOURCE_CONTINUE;
          self->monitor_ = 0;
          self->stop();
          return G_SOURCE_REMOVE;
        },
        this);
  }
  static void approved(void* data, const char* error) {
    auto* call = FL_METHOD_CALL(data);
    if (error)
      fl_method_call_respond_error(call, "portal", error, nullptr, nullptr);
    else {
      g_autoptr(FlValue) success = fl_value_new_bool(true);
      fl_method_call_respond_success(call, success, nullptr);
    }
    g_object_unref(call);
  }
  FlMethodChannel* channel_;
  GtkClipboard* clipboard_;
  int64_t count_ = 0;
  bool hosting_ = false;
  GDBusConnection* bus_ = nullptr;
  std::vector<guint> watches_;
  bool paused_ = false;
  void lockChanged(bool active) {
    if (wayland_) {
      if (active) stop();
      return;
    }
    if (active == paused_) return;
    paused_ = active;
    if (active) {
      shutdown();
      hosting_ = false;
    }
    fl_method_channel_invoke_method(channel_, active ? "pauseHosting" : "resumeHosting",
                                    nullptr, nullptr, nullptr, nullptr);
  }
  void stop() {
    shutdown();
    if (!hosting_ && !paused_) return;
    hosting_ = false;
    fl_method_channel_invoke_method(channel_, "stop", nullptr, nullptr, nullptr,
                                    nullptr);
  }
  bool choose(FlValue* args) {
    if (!input_.device.display || !args ||
        fl_value_get_type(args) != FL_VALUE_TYPE_INT)
      return false;
    auto* display = gdk_display_get_default();
    const auto index = fl_value_get_int(args);
    if (index < 0 || index >= gdk_display_get_n_monitors(display)) return false;
    auto* m = gdk_display_get_monitor(display, static_cast<int>(index));
    GdkRectangle area;
    gdk_monitor_get_geometry(m, &area);
    int scale = gdk_monitor_get_scale_factor(m);
    auto& d = input_.device;
    d.left = area.x * scale;
    d.top = area.y * scale;
    d.width = area.width * scale;
    d.height = area.height * scale;
    return d.ready();
  }
  bool event(FlValue* args) {
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_LIST ||
        fl_value_get_length(args) < 3)
      return false;
    auto* tag = fl_value_get_list_value(args, 0);
    auto* a = fl_value_get_list_value(args, 1);
    auto* b = fl_value_get_list_value(args, 2);
    if (fl_value_get_type(tag) != FL_VALUE_TYPE_STRING) return false;
    const std::string op = fl_value_get_string(tag);
    if (op == "key" && fl_value_get_type(a) == FL_VALUE_TYPE_INT &&
        fl_value_get_type(b) == FL_VALUE_TYPE_BOOL)
      return input_.key(fl_value_get_int(a), fl_value_get_bool(b));
    if (op != "pointer" || fl_value_get_length(args) != 4 ||
        fl_value_get_type(a) != FL_VALUE_TYPE_FLOAT ||
        fl_value_get_type(b) != FL_VALUE_TYPE_FLOAT)
      return false;
    auto* mask = fl_value_get_list_value(args, 3);
    return fl_value_get_type(mask) == FL_VALUE_TYPE_INT &&
           input_.pointer(fl_value_get_float(a), fl_value_get_float(b),
                          fl_value_get_int(mask));
  }
  void handle(FlMethodCall* call) {
    const std::string name = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    g_autoptr(FlValue) result = nullptr;
    bool ok = true;
    auto& device = input_.device;
    if (name == "hostingAvailable") {
      result = fl_value_new_bool(!paused_ && !wayland_);
    } else if (name == "allowAlerts") {
      result = fl_value_new_bool(bus_ != nullptr);
    } else if (name == "alert") {
      if (bus_) {
        g_dbus_connection_call(
            bus_, "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
            "org.freedesktop.Notifications", "Notify",
            g_variant_new("(susssasa{sv}i)", "ScreenRobin", 0u, "",
                          "ScreenRobin", "An agent needs your attention.",
                          nullptr, nullptr, -1),
            nullptr, G_DBUS_CALL_FLAGS_NONE, 3000, nullptr, nullptr, nullptr);
      }
      result = fl_value_new_null();
    } else if (name == "loginItem") {
      const bool change = args && fl_value_get_type(args) == FL_VALUE_TYPE_BOOL;
      const bool enabled = change && fl_value_get_bool(args);
      result = fl_value_new_string(login_item::currentUser(change ? &enabled : nullptr));
    } else if (name == "wayland")
      result = fl_value_new_bool(wayland_);
    else if (name == "requestPortal" && wayland_ && !hosting_ && args &&
             fl_value_get_type(args) == FL_VALUE_TYPE_BOOL) {
      if (!bus_ || !device.load()) {
        fl_method_call_respond_error(
            call, "portal",
            "Wayland sharing needs the session bus, PipeWire and "
            "libyuv. Check the Linux setup instructions.",
            nullptr, nullptr);
        return;
      }
      device.portal->request(fl_value_get_bool(args), approved,
                             g_object_ref(call));
      return;
    } else if (name == "cancelPortal" && wayland_)
      shutdown();
    else if (name == "portalCapture" && wayland_) {
      auto* seat = gdk_display_get_default_seat(gdk_display_get_default());
      const auto caps =
          seat ? gdk_seat_get_capabilities(seat) : GDK_SEAT_CAPABILITY_NONE;
      capturing_ = ok =
          hosting_ && device.portal &&
          device.portal->capture(hs_portal_frame,
                                 !(caps & GDK_SEAT_CAPABILITY_POINTER),
                                 !(caps & GDK_SEAT_CAPABILITY_KEYBOARD));
    } else if (name == "portalRate" && wayland_ && args &&
               fl_value_get_type(args) == FL_VALUE_TYPE_INT) {
      if (capturing_) device.portal->pace(fl_value_get_int(args));
    } else if (name == "status") {
      hosting_ = args && fl_value_get_type(args) == FL_VALUE_TYPE_STRING;
      if (!hosting_)
        shutdown();
      else if (wayland_) {
        ok = device.portal && device.portal->granted();
        if (ok) watch();
      }
    } else if (name == "authorize")
      result = fl_value_new_bool(choose(args));
    else if (name == "arm")
      ok = hosting_ && (wayland_ ? capturing_ : choose(args)) && input_.arm();
    else if (name == "release")
      input_.release();
    else if (name == "disarm")
      disconnect();
    else if (name == "hasFiles")
      result = fl_value_new_bool(gtk_clipboard_wait_is_uris_available(clipboard_));
    else if (name == "readFiles") {
      g_auto(GStrv) uris = gtk_clipboard_wait_for_uris(clipboard_);
      if (uris) {
        result = fl_value_new_list();
        for (size_t i = 0; uris[i]; ++i) {
          g_autofree gchar* host = nullptr;
          g_autofree gchar* path = g_filename_from_uri(uris[i], &host, nullptr);
          if (!path || (host && *host) || i >= 1024 || !g_utf8_validate(path, -1, nullptr)) {
            ok = false;
            break;
          }
          fl_value_append_take(result, fl_value_new_string(path));
        }
      }
    } else if (name == "writeFiles") {
      auto* paths = fl_value_lookup_string(args, "paths");
      auto* revision = fl_value_lookup_string(args, "revision");
      bool valid = paths && fl_value_get_type(paths) == FL_VALUE_TYPE_LIST &&
          fl_value_get_length(paths) > 0 && fl_value_get_length(paths) <= 1024 &&
          (!revision || fl_value_get_type(revision) == FL_VALUE_TYPE_NULL ||
           fl_value_get_int(revision) == count_);
      auto* items = g_ptr_array_new_with_free_func(g_free);
      for (size_t i = 0; valid && i < fl_value_get_length(paths); ++i) {
        auto* uri = g_filename_to_uri(fl_value_get_string(fl_value_get_list_value(paths,i)), nullptr, nullptr);
        if (!uri) valid = false;
        else g_ptr_array_add(items, uri);
      }
      g_ptr_array_add(items, nullptr);
      static GtkTargetEntry targets[] = {{const_cast<char*>("text/uri-list"),0,0},
        {const_cast<char*>("x-special/gnome-copied-files"),0,1}};
      bool written = valid && gtk_clipboard_set_with_data(clipboard_, targets, 2,
        [](GtkClipboard*, GtkSelectionData* selection, guint info, gpointer data) {
          auto** uris = reinterpret_cast<gchar**>(static_cast<GPtrArray*>(data)->pdata);
          if (!info) { gtk_selection_data_set_uris(selection, uris); return; }
          g_autofree gchar* list = g_strjoinv("\n", uris);
          g_autofree gchar* offer = g_strconcat("copy\n", list, nullptr);
          gtk_selection_data_set(selection,gtk_selection_data_get_target(selection),8,
            reinterpret_cast<const guchar*>(offer), static_cast<gint>(strlen(offer)));
        },[](GtkClipboard*,gpointer data) { g_ptr_array_unref(static_cast<GPtrArray*>(data)); },items);
      if (!written) g_ptr_array_unref(items);
      result = fl_value_new_bool(written);
    } else if (name == "count")
      result = fl_value_new_int(count_);
    else if (name == "input")
      ok = hosting_ && input_.active() && event(args);
    else if (name == "shortcut")
      ok = input_.active() && fl_value_get_type(args) == FL_VALUE_TYPE_STRING &&
           input_.shortcut(std::string(fl_value_get_string(args)) == "c");
    else if (name == "readPng") {
      g_autoptr(GdkPixbuf) img = gtk_clipboard_wait_for_image(clipboard_);
      if (img) {
        g_autofree gchar* bytes = nullptr;
        gsize size = 0;
        ok = gdk_pixbuf_save_to_buffer(img, &bytes, &size, "png", nullptr,
                                       nullptr);
        if (ok && size <= 24 * 1024 * 1024)
          result =
              fl_value_new_uint8_list(reinterpret_cast<uint8_t*>(bytes), size);
      }
    } else if (name == "writePng" &&
               fl_value_get_type(args) == FL_VALUE_TYPE_UINT8_LIST) {
      g_autoptr(GdkPixbufLoader) loader =
          gdk_pixbuf_loader_new_with_type("png", nullptr);
      ok = loader &&
           gdk_pixbuf_loader_write(loader, fl_value_get_uint8_list(args),
                                   fl_value_get_length(args), nullptr);
      if (loader) ok = gdk_pixbuf_loader_close(loader, nullptr) && ok;
      if (ok && gdk_pixbuf_loader_get_pixbuf(loader))
        gtk_clipboard_set_image(clipboard_,
                                gdk_pixbuf_loader_get_pixbuf(loader));
      else
        ok = false;
    } else
      ok = false;
    if (ok)
      fl_method_call_respond_success(call, result, nullptr);
    else
      fl_method_call_respond_error(call, "control",
                                   "Desktop input or clipboard unavailable.",
                                   nullptr, nullptr);
  }
};
