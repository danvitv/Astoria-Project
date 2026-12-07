/* Keep platform-specific exports out of the shared native hook defines.
 * _WIN32 describes the compiler target, including when cross-compiling.
 * The pinned official amalgamation below remains unmodified.
 */
#if defined(_WIN32) && !defined(SQLITE_API)
#define SQLITE_API __declspec(dllexport)
#endif

#include "../third_party/sqlite3_3530100/sqlite3.c"

#if defined(_WIN32)
/* Capture the thread-local error before returning across the FFI boundary. */
__declspec(dllexport) int glaze_snapshot_entry_presence(const WCHAR *path) {
  if (GetFileAttributesW(path) != INVALID_FILE_ATTRIBUTES) return 1;
  const DWORD error = GetLastError();
  return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND ? 0 : -1;
}
#endif
