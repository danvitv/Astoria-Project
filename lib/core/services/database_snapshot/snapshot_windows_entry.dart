@DefaultAsset('package:sqlite3/src/ffi/libsqlite3.g.dart')
library;

import 'dart:ffi';

/// Returns 1 for present, 0 for absent, or -1 for an indeterminate result.
@Native<Int Function(Pointer<Uint16>)>(symbol: 'glaze_snapshot_entry_presence')
external int snapshotWindowsEntryPresence(Pointer<Uint16> path);
