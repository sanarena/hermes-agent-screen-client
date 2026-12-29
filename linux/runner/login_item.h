#pragma once
#include <glib.h>
#include <glib/gstdio.h>
#include <cerrno>
#include <string>

namespace login_item {
constexpr char group[] = "Desktop Entry";
constexpr char marker[] = "X-HermesScreens-LoginItem";
constexpr char filename[] = "dev.hermesscreens.desktop";

// Quote one executable, with no shell or arguments. GKeyFile handles the
// separate desktop-file escaping pass when serializing the value.
inline std::string command(const std::string& path) {
  std::string result = "\"";
  for (const char c : path) {
    if (c == '"' || c == '\\' || c == '$' || c == '\x60') result += '\\';
    if (c == '%') result += '%';
    result += c;
  }
  return result + "\"";
}

inline const char* configure(const char* config, const char* exe,
                             const bool* enable) {
  if (!config || !g_path_is_absolute(config) || !exe ||
      !g_path_is_absolute(exe) || !g_utf8_validate(exe, -1, nullptr))
    return "unavailable";
  g_autofree char* directory = g_build_filename(config, "autostart", nullptr);
  g_autofree char* file = g_build_filename(directory, filename, nullptr);
  const auto exec = command(exe);
  GStatBuf info;
  if (g_lstat(file, &info) == 0) {
    g_autoptr(GKeyFile) existing = g_key_file_new();
    if (!S_ISREG(info.st_mode) ||
        !g_key_file_load_from_file(existing, file, G_KEY_FILE_NONE, nullptr) ||
        !g_key_file_get_boolean(existing, group, marker, nullptr))
      return "conflict";
    if (enable && !*enable)
      return g_remove(file) == 0 ? "disabled" : "error";
    g_autofree char* target = g_key_file_get_string(existing, group, "Exec", nullptr);
    const char* flag = "X-GNOME-Autostart-enabled";
    if (!g_key_file_get_boolean(existing, group, "Hidden", nullptr) &&
        (!g_key_file_has_key(existing, group, flag, nullptr) ||
         g_key_file_get_boolean(existing, group, flag, nullptr))) {
      if (target && exec == target) return "enabled";
      if (!enable) return "moved";
    }
  } else if (errno != ENOENT) {
    return "unavailable";
  }
  if (!enable || !*enable) return "disabled";
  if (g_mkdir_with_parents(directory, 0700) != 0) return "error";
  g_autoptr(GKeyFile) entry = g_key_file_new();
  g_key_file_set_string(entry, group, "Type", "Application");
  g_key_file_set_string(entry, group, "Name", "Hermes Screens");
  g_key_file_set_string(entry, group, "Exec", exec.c_str());
  g_key_file_set_boolean(entry, group, marker, TRUE);
  return g_key_file_save_to_file(entry, file, nullptr) ? "enabled" : "error";
}

inline const char* currentUser(const bool* enable) {
  g_autofree char* exe = g_file_read_link("/proc/self/exe", nullptr);
  return configure(g_get_user_config_dir(), exe, enable);
}
}  // namespace login_item
