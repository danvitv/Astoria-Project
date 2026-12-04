# Pinned SQLite build input

Unmodified official SQLite **3.53.1** amalgamation, acquired from the official
2026 archive. [PROVENANCE.json](PROVENANCE.json) records the acquisition URL, exact source ID,
locally computed archive/header hashes and the **upstream-published C SHA3-256**.
That published C digest was verified before configuring the build. No published
archive digest was located; local archive hashes are not claimed upstream-issued.
The archive is retained as acquired; only C and the two headers were extracted.
There is no authored C, alternative library, copied Astoria implementation or
dependency version change here.

## Platform-aware build entrypoint

The installed `sqlite3` 3.3.2 source hook owns the same sole asset:
`package:sqlite3/src/ffi/libsqlite3.g.dart`. It accepts only a flat defines map.
Disabling defaults is necessary to remove `SQLITE_OMIT_PROGRESS_CALLBACK`; a
null override does **not** undefine it. The explicit list retains **every other
installed default**. The authored build entrypoint `tool/sqlite3_source.c` includes
this unmodified official amalgamation and defines
`SQLITE_API=__declspec(dllexport)` **only when the compiler targets Windows**
(`_WIN32`). Android compilation, including cross-compilation on a Windows host,
does not receive that declaration. No package cache or global SDK configuration
is modified.

The ARM64 Android wrapper (`scripts/build_android_arm64.ps1`), Windows builds
and native checks use the same checked-in hook configuration. **No SQLite hook
target selection or restoration is required.** To verify the pin and restore its
marked configuration if necessary, use the installed Dart executable directly
(not `dart run`, which may build native assets):

```powershell
dart --packages=.dart_tool/package_config.json tool/configure_source_sqlite.dart
```

Run from the repository root after package resolution. Use the Dart SDK
executable from your local Flutter SDK if `dart` is not on `PATH`.

The script verifies pinned source/header SHA256 and source/version identity,
then changes **only** its marked pubspec hook section. It performs no native
build/probe/download. Legacy `windows` and `android` arguments remain accepted,
but both now produce the identical platform-aware configuration. Dependencies,
lockfile and upstream source stay unchanged.

Compiler configuration alone does not verify native symbols, BLOB reads,
allocation, progress handling, migration, readiness or model integration.
This does not claim hard
blocked OS-I/O interruption or bounded distant-cell traversal. The preparation
script does not accept a `linux` argument. Linux app packaging is separate
from native source-navigation verification; the installed source hook's Linux
linker export allowlist does not include the additional Astoria interfaces.

## Historical: paused source-navigation checkpoint

In the schema 138 checkpoint APK, `ASTORIA_SOURCE_NAVIGATION_EXPERIMENTAL`
defaulted to false, the four tools and local history preparation were hidden,
and the index-readiness test returned `incomplete`. The flag now defaults to
true and an explicit false remains an opt-out. See the [current assistant
status](../../docs/ASTORIA_ASSISTANT_STATUS.md) for what has been verified.
