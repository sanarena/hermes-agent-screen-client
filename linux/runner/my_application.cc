#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "flutter/generated_plugin_registrant.h"
#include "host_bridge.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "ScreenRobin");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "ScreenRobin");
  }

  gtk_window_set_default_size(window, 1280, 720);
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (executable != nullptr) {
    g_autofree gchar* bundle = g_path_get_dirname(executable);
    g_autofree gchar* icon =
        g_build_filename(bundle, "data", "screenrobin.png", nullptr);
    gtk_window_set_icon_from_file(window, icon, nullptr);
  }

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#0C0D13");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  g_object_set_data_full(G_OBJECT(view), "desktop-host", new HostBridge(view),
      [](gpointer data) { delete static_cast<HostBridge*>(data); });

  g_autoptr(FlStandardMethodCodec) drop_codec = fl_standard_method_codec_new();
  auto* drops = fl_method_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      "dev.hermesscreens/sftp-drag", FL_METHOD_CODEC(drop_codec));
  g_object_set_data_full(G_OBJECT(view), "sftp-drops", drops, g_object_unref);
  fl_method_channel_set_method_call_handler(
      drops, [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
        auto* widget = GTK_WIDGET(data);
        auto* args = fl_method_call_get_args(call);
        if (g_strcmp0(fl_method_call_get_name(call), "export") == 0 &&
            args && fl_value_get_type(args) == FL_VALUE_TYPE_LIST) {
          auto* uris = g_ptr_array_new_with_free_func(g_free);
          const auto count = fl_value_get_length(args);
          for (size_t i = 0; i < count; ++i) {
            auto* entry = fl_value_get_list_value(args, i);
            if (fl_value_get_type(entry) != FL_VALUE_TYPE_STRING) break;
            auto* uri = g_filename_to_uri(fl_value_get_string(entry), nullptr, nullptr);
            if (!uri) break;
            g_ptr_array_add(uris, uri);
          }
          bool started = false;
          if (count && uris->len == count) {
            g_ptr_array_add(uris, nullptr);
            g_object_set_data_full(G_OBJECT(widget), "prepared-uris",
                g_ptr_array_free(uris, FALSE), [](gpointer data) { g_strfreev(static_cast<gchar**>(data)); });
            auto* targets = gtk_target_list_new(nullptr, 0);
            gtk_target_list_add_uri_targets(targets, 0);
            started = gtk_drag_begin_with_coordinates(widget, targets,
                GDK_ACTION_COPY, 1, nullptr, -1, -1) != nullptr;
            gtk_target_list_unref(targets);
          } else {
            g_ptr_array_free(uris, TRUE);
          }
          g_autoptr(FlValue) result = fl_value_new_bool(started);
          fl_method_call_respond_success(call, result, nullptr);
          return;
        }
        if (g_strcmp0(fl_method_call_get_name(call), "enabled") != 0 ||
            !args || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
          fl_method_call_respond_not_implemented(call, nullptr);
          return;
        }
        if (fl_value_get_bool(args)) {
          gtk_drag_dest_set(widget, GTK_DEST_DEFAULT_ALL, nullptr, 0,
                            GDK_ACTION_COPY);
          gtk_drag_dest_add_uri_targets(widget);
        } else {
          gtk_drag_dest_unset(widget);
        }
        fl_method_call_respond_success(call, nullptr, nullptr);
      }, view, nullptr);
  g_signal_connect(view, "drag-data-get",
      G_CALLBACK(+[](GtkWidget* widget, GdkDragContext*, GtkSelectionData* selection,
                     guint, guint, gpointer) {
        auto** uris = static_cast<gchar**>(g_object_get_data(G_OBJECT(widget), "prepared-uris"));
        if (uris) gtk_selection_data_set_uris(selection, uris);
      }), nullptr);
  g_signal_connect(view, "drag-data-received",
      G_CALLBACK(+[](GtkWidget* widget, GdkDragContext* context, gint, gint,
                     GtkSelectionData* selection, guint, guint, gpointer data) {
        if (gtk_drag_get_source_widget(context) == widget) return;
        g_auto(GStrv) uris = gtk_selection_data_get_uris(selection);
        if (!uris) return;
        g_autoptr(FlValue) paths = fl_value_new_list();
        for (auto** uri = uris; *uri; ++uri) {
          g_autofree gchar* host = nullptr;
          g_autofree gchar* path = g_filename_from_uri(*uri, &host, nullptr);
          if (!path || (host && *host && g_strcmp0(host, "localhost") != 0) ||
              !g_utf8_validate(path, -1, nullptr)) return;
          fl_value_append_take(paths, fl_value_new_string(path));
        }
        if (fl_value_get_length(paths)) {
          fl_method_channel_invoke_method(FL_METHOD_CHANNEL(data), "drop", paths,
                                          nullptr, nullptr, nullptr);
        }
      }), drops);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_NON_UNIQUE, nullptr));
}
