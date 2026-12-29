#pragma once
#include <windows.h>
#include <shlobj.h>
#include <string>

namespace profile_upgrade {
// Both path_provider and flutter_secure_storage derive their Windows directory
// from the executable's CompanyName and ProductName version resources. Rename
// the whole profile before either plugin can create an empty destination.
inline bool migrate(const std::wstring& company) {
  const auto current = company + L"\\ScreenRobin";
  const auto legacy = company + L"\\Hermes Screens";
  constexpr DWORD mask = FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT;
  const DWORD dest = GetFileAttributesW(current.c_str());
  if (dest != INVALID_FILE_ATTRIBUTES)
    return (dest & mask) == FILE_ATTRIBUTE_DIRECTORY;
  const DWORD err = GetLastError();
  if (err != ERROR_FILE_NOT_FOUND && err != ERROR_PATH_NOT_FOUND) return false;
  const DWORD src = GetFileAttributesW(legacy.c_str());
  if (src == INVALID_FILE_ATTRIBUTES) {
    const DWORD error = GetLastError();
    return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
  }
  if ((src & mask) != FILE_ATTRIBUTE_DIRECTORY) return false;
  return MoveFileW(legacy.c_str(), current.c_str()) != FALSE;
}

inline bool currentUser() {
  PWSTR path = nullptr;
  const auto result = SHGetKnownFolderPath(
      FOLDERID_RoamingAppData, KF_FLAG_DEFAULT, nullptr, &path);
  const std::wstring root = path ? path : L"";
  CoTaskMemFree(path);
  return SUCCEEDED(result) && !root.empty() &&
         migrate(root + L"\\dev.hermesscreens");
}
}  // namespace profile_upgrade
