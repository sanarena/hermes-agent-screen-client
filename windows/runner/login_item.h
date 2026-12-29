#pragma once
#include <windows.h>
#include <shlobj.h>
#include <wrl/client.h>
#include <string>

namespace login_item {
constexpr wchar_t description[] = L"Open ScreenRobin at login";
constexpr wchar_t oldDescription[] = L"Open Hermes Screens at login";

// Only manage our own shortcut. A query never creates or repairs anything.
inline std::string configure(const std::wstring& directory,
                             const std::wstring& exe, const bool* enable) {
  const auto current = directory + L"\\ScreenRobin.lnk";
  const auto legacy = directory + L"\\Hermes Screens.lnk";
  DWORD attributes = GetFileAttributesW(current.c_str());
  bool upgrade = false;
  if (attributes == INVALID_FILE_ATTRIBUTES &&
      GetLastError() == ERROR_FILE_NOT_FOUND) {
    attributes = GetFileAttributesW(legacy.c_str());
    upgrade = attributes != INVALID_FILE_ATTRIBUTES;
  }
  const auto& file = upgrade ? legacy : current;
  const bool exists = attributes != INVALID_FILE_ATTRIBUTES;
  if (!exists) {
    const DWORD error = GetLastError();
    if (error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND)
      return "unavailable";
    if (!enable || !*enable) return "disabled";
  } else if (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) {
    return "conflict";
  }

  Microsoft::WRL::ComPtr<IShellLinkW> link;
  Microsoft::WRL::ComPtr<IPersistFile> persist;
  if (FAILED(CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(link.GetAddressOf()))) ||
      FAILED(link.As(&persist)))
    return "unavailable";
  if (exists) {
    wchar_t text[MAX_PATH] = {};
    if (FAILED(persist->Load(file.c_str(), STGM_READ)) ||
        FAILED(link->GetDescription(text, MAX_PATH)) ||
        wcscmp(text, upgrade ? oldDescription : description) != 0)
      return "conflict";
    if (enable && !*enable)
      return DeleteFileW(file.c_str()) ? "disabled" : "error";
    wchar_t target[MAX_PATH] = {};
    // The shell can store an environment-relative path and expand 8.3
    // names. Compare the resolved path with both forms of our executable.
    if (!upgrade && SUCCEEDED(link->GetPath(target, MAX_PATH, nullptr, 0))) {
      wchar_t expanded[MAX_PATH] = {};
      const DWORD n = GetLongPathNameW(exe.c_str(), expanded, MAX_PATH);
      if (_wcsicmp(target, exe.c_str()) == 0 ||
          (n && n < MAX_PATH && _wcsicmp(target, expanded) == 0))
        return "enabled";
    }
    if (!enable) return "moved";
  }
  const auto folder = exe.substr(0, exe.find_last_of(L'\\'));
  if (FAILED(link->SetPath(exe.c_str())) ||
      FAILED(link->SetArguments(L"")) ||
      FAILED(link->SetWorkingDirectory(folder.c_str())) ||
      FAILED(link->SetDescription(description)) ||
      FAILED(link->SetShowCmd(SW_SHOWNORMAL)) ||
      FAILED(persist->Save(current.c_str(), TRUE)))
    return "error";
  if (upgrade && !DeleteFileW(legacy.c_str())) {
    DeleteFileW(current.c_str());
    return "error";
  }
  return "enabled";
}

inline std::string currentUser(const bool* enable) {
  wchar_t exe[MAX_PATH];
  const DWORD length = GetModuleFileNameW(nullptr, exe, MAX_PATH);
  if (!length || length >= MAX_PATH) return "unavailable";
  PWSTR path = nullptr;
  const auto result = SHGetKnownFolderPath(
      FOLDERID_Startup, enable && *enable ? KF_FLAG_CREATE : KF_FLAG_DONT_VERIFY,
      nullptr, &path);
  const std::wstring directory = path ? path : L"";
  CoTaskMemFree(path);
  if (FAILED(result) || directory.empty()) return "unavailable";
  return configure(directory, exe, enable);
}
}  // namespace login_item
