#include <cstdio>
#include <string>

// Run the checks in release builds too. Avoid GUI assertion dialogs on CI.
#define CHECK(condition)                                                \
  do {                                                                  \
    if (!(condition)) {                                                 \
      std::fprintf(stderr, "Line %d failed: %s\n", __LINE__, #condition); \
      return 1;                                                         \
    }                                                                   \
  } while (false)

#ifdef _WIN32
#include "../../windows/runner/login_item.h"

int main() {
  SetErrorMode(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX);
  CHECK(SUCCEEDED(CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED)));
  wchar_t temp[MAX_PATH], dir[MAX_PATH], exe[MAX_PATH];
  CHECK(GetTempPathW(MAX_PATH, temp));
  CHECK(GetTempFileNameW(temp, L"hsl", 0, dir));
  CHECK(DeleteFileW(dir) && CreateDirectoryW(dir, nullptr));
  CHECK(GetModuleFileNameW(nullptr, exe, MAX_PATH));
  const auto file = std::wstring(dir) + L"\\Hermes Screens.lnk";
  const auto copy = std::wstring(dir) + L"\\Hermes \u00fc.exe";
  CHECK(CopyFileW(exe, copy.c_str(), TRUE));
  const bool on = true, off = false;
  using login_item::configure;
  CHECK(configure(dir, copy, nullptr) == "disabled");
  CHECK(configure(dir, copy, &on) == "enabled");
  auto saved = configure(dir, copy, nullptr);
  if (saved != "enabled") {
    std::fprintf(stderr, "Reading back the new shortcut returned %s\n", saved.c_str());
    Microsoft::WRL::ComPtr<IShellLinkW> link;
    Microsoft::WRL::ComPtr<IPersistFile> persisted;
    CHECK(SUCCEEDED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                    IID_PPV_ARGS(link.GetAddressOf()))));
    CHECK(SUCCEEDED(link.As(&persisted)));
    CHECK(SUCCEEDED(persisted->Load(file.c_str(), STGM_READ)));
    wchar_t path[MAX_PATH] = {};
    CHECK(SUCCEEDED(link->GetPath(path, MAX_PATH, nullptr, 0)));
    std::fprintf(stderr, "Shortcut target %ls, expected %ls\n", path, copy.c_str());
    return 1;
  }
  CHECK(configure(dir, copy, &on) == "enabled");
  CHECK(configure(dir, exe, nullptr) == "moved");
  CHECK(configure(dir, exe, &on) == "enabled");
  CHECK(configure(dir, exe, nullptr) == "enabled");
  CHECK(configure(dir, exe, &off) == "disabled");
  CHECK(configure(dir, exe, &off) == "disabled");
  CHECK(CopyFileW(exe, file.c_str(), TRUE));
  CHECK(configure(dir, exe, &on) == "conflict");
  CHECK(configure(dir, exe, &off) == "conflict");
  CHECK(DeleteFileW(file.c_str()) && DeleteFileW(copy.c_str()));
  CHECK(RemoveDirectoryW(dir));
  CoUninitialize();
}
#else
#include "../../linux/runner/login_item.h"

int main() {
  g_autofree char* config = g_dir_make_tmp("hs-login-XXXXXX", nullptr);
  CHECK(config);
  g_autofree char* directory = g_build_filename(config, "autostart", nullptr);
  g_autofree char* file = g_build_filename(directory, login_item::filename, nullptr);
  const char* exe = "/opt/Hermes ü \"\\$%/hermes_screens";
  const bool on = true, off = false;
  auto status = [&](const bool* value) {
    return std::string(login_item::configure(config, exe, value));
  };
  CHECK(status(nullptr) == "disabled");
  CHECK(!g_file_test(directory, G_FILE_TEST_EXISTS));
  CHECK(status(&on) == "enabled" && status(&on) == "enabled");
  CHECK(status(nullptr) == "enabled");
  g_autoptr(GKeyFile) entry = g_key_file_new();
  CHECK(g_key_file_load_from_file(entry, file, G_KEY_FILE_NONE, nullptr));
  g_autofree char* exec = g_key_file_get_string(entry, login_item::group, "Exec", nullptr);
  CHECK(exec && std::string(exec) == "\"/opt/Hermes ü \\\"\\\\\\$%%/hermes_screens\"");
  for (const char* key : {"Hidden", "X-GNOME-Autostart-enabled"}) {
    g_key_file_set_boolean(entry, login_item::group, key, key[0] == 'H');
    CHECK(g_key_file_save_to_file(entry, file, nullptr));
    CHECK(status(nullptr) == "disabled");
    CHECK(status(&on) == "enabled");
    CHECK(g_key_file_load_from_file(entry, file, G_KEY_FILE_NONE, nullptr));
  }
  CHECK(std::string(login_item::configure(config, "/new/path", &on)) == "enabled");
  CHECK(status(nullptr) == "moved");
  CHECK(status(&off) == "disabled" && status(&off) == "disabled");
  CHECK(g_file_set_contents(file, "[Desktop Entry]\nName=Other\n", -1, nullptr));
  CHECK(status(&on) == "conflict" && status(&off) == "conflict");
  CHECK(g_remove(file) == 0 && g_rmdir(directory) == 0 && g_rmdir(config) == 0);
}
#endif
