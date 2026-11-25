// Android entry point of the Ledger migration rehearsal. It runs only on an
// isolated test emulator, uses the production native executor with an explicit
// file and refuses network traffic. The database is a private copy under
// `rehearsal/ledger/`, never the application database.
//
// A marker file `rehearsal/vacuum` additionally measures VACUUM on the copy.
// Output goes to the log as `ASTORIA_LEDGER_PART <n> <total> <chunk>` lines
// followed by `ASTORIA_LEDGER_DONE`; only counts, sizes and timings.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/services/android_snapshot_namespace.dart';

import 'ledger_rehearsal.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Ledger rehearsal'))),
    ),
  );
  try {
    final namespace = await AndroidSnapshotNamespace.forStartup();
    if (namespace == null) throw StateError('Missing Android namespace');
    final root = '${namespace.dataRoot}/rehearsal';
    final file = File('$root/ledger/astoria.db');
    if (!await file.exists()) throw StateError('Rehearsal copy is missing');
    final vacuum = await File('$root/vacuum').exists();
    final report = await HttpOverrides.runZoned(
      () => runLedgerRehearsal(
        file: file,
        open: AppDatabase.fixedNativeFile,
        vacuum: vacuum,
      ),
      createHttpClient: (_) => throw StateError('Network is refused'),
    );
    final text = jsonEncode(report);
    const size = 900;
    final parts = (text.length + size - 1) ~/ size;
    for (var i = 0; i < parts; i++) {
      debugPrint(
        'ASTORIA_LEDGER_PART ${i + 1} $parts '
        '${text.substring(i * size, (i + 1) * size > text.length ? text.length : (i + 1) * size)}',
      );
    }
    debugPrint('ASTORIA_LEDGER_DONE');
  } catch (e, st) {
    debugPrint('ASTORIA_LEDGER_FAIL ${e.runtimeType}\n$st');
  }
}
