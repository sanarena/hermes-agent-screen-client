#include <cassert>
#include <string>

#ifdef _WIN32
#include "../../windows/runner/login_item.h"

int main() {
  assert(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
  wchar_t temp[MAX_PATH], dir[MAX_PATH], exe[MAX_PATH];
  assert(GetTempPathW(MAX_PATH, temp));
  assert(GetTempFileNameW(temp, L"hsl", 0, dir));
  assert(DeleteFileW(dir) && CreateDirectoryW(dir, nullptr));
  assert(GetModuleFileNameW(nullptr, exe, MAX_PATH));
  const auto file = std::wstring(dir) + L"\\Hermes Screens.lnk";
  const auto copy = std::wstring(dir) + L"\\Hermes \u00fc.exe";
  assert(CopyFileW(exe, copy.c_str(), TRUE));
  const bool on = true, off = false;
  using login_item::configure;
  assert(configure(dir, copy, nullptr) == "disabled");
  assert(configure(dir, copy, &on) == "enabled");
  assert(configure(dir, copy, nullptr) == "enabled");
  assert(configure(dir, copy, &on) == "enabled");
  assert(configure(dir, exe, nullptr) == "moved");
  assert(configure(dir, exe, &on) == "enabled");
  assert(configure(dir, exe, nullptr) == "enabled");
  assert(configure(dir, exe, &off) == "disabled");
  assert(configure(dir, exe, &off) == "disabled");
  assert(CopyFileW(exe, file.c_str(), TRUE));
  assert(configure(dir, exe, &on) == "conflict");
  assert(configure(dir, exe, &off) == "conflict");
  assert(DeleteFileW(file.c_str()) && DeleteFileW(copy.c_str()));
  assert(RemoveDirectoryW(dir));
  CoUninitialize();
}
#else
#include "../../linux/runner/login_item.h"

int main() {
  g_autofree char* config = g_dir_make_tmp("hs-login-XXXXXX", nullptr);
  assert(config);
  g_autofree char* directory = g_build_filename(config, "autostart", nullptr);
  g_autofree char* file = g_build_filename(directory, login_item::filename, nullptr);
  const char* exe = "/opt/Hermes ü \"\\$%/hermes_screens";
  const bool on = true, off = false;
  auto status = [&](const bool* value) {
    return std::string(login_item::configure(config, exe, value));
  };
  assert(status(nullptr) == "disabled");
  assert(!g_file_test(directory, G_FILE_TEST_EXISTS));
  assert(status(&on) == "enabled" && status(&on) == "enabled");
  assert(status(nullptr) == "enabled");
  g_autoptr(GKeyFile) entry = g_key_file_new();
  assert(g_key_file_load_from_file(entry, file, G_KEY_FILE_NONE, nullptr));
  g_autofree char* exec = g_key_file_get_string(entry, login_item::group, "Exec", nullptr);
  assert(exec && std::string(exec) == "\"/opt/Hermes ü \\\"\\\\\\$%%/hermes_screens\"");
  for (const char* key : {"Hidden", "X-GNOME-Autostart-enabled"}) {
    g_key_file_set_boolean(entry, login_item::group, key, key[0] == 'H');
    assert(g_key_file_save_to_file(entry, file, nullptr));
    assert(status(nullptr) == "disabled");
    assert(status(&on) == "enabled");
    assert(g_key_file_load_from_file(entry, file, G_KEY_FILE_NONE, nullptr));
  }
  assert(std::string(login_item::configure(config, "/new/path", &on)) == "enabled");
  assert(status(nullptr) == "moved");
  assert(status(&off) == "disabled" && status(&off) == "disabled");
  assert(g_file_set_contents(file, "[Desktop Entry]\nName=Other\n", -1, nullptr));
  assert(status(&on) == "conflict" && status(&off) == "conflict");
  assert(g_remove(file) == 0 && g_rmdir(directory) == 0 && g_rmdir(config) == 0);
}
#endif
