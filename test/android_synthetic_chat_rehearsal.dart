// Android entry point of the synthetic Send rehearsal. It runs only on an
// isolated test emulator, uses the production native executor and refuses
// network traffic. The database lives in the application's private scratch
// directory under `rehearsal/synthetic/` and is never the live database.
//
// Modes are selected by marker files in `rehearsal/`:
//  - `generate` creates the synthetic chat and stops;
//  - otherwise the chat must already exist and is only measured, so that the
//    measurement starts from a fresh process without generation residue.
// Output goes to the log as `ASTORIA_SYNTHETIC_PART <n> <chunk>` lines
// followed by `ASTORIA_SYNTHETIC_DONE`; only counts, sizes and timings.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/services/android_snapshot_namespace.dart';

import 'synthetic_chat_rehearsal.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Synthetic Send rehearsal'))),
    ),
  );
  try {
    final namespace = await AndroidSnapshotNamespace.forStartup();
    if (namespace == null) throw StateError('Missing Android namespace');
    final root = '${namespace.dataRoot}/rehearsal';
    final file = File('$root/synthetic/astoria.db');
    final messagesFile = File('$root/messages');
    final messageCount =
        int.tryParse(
          await messagesFile.exists()
              ? (await messagesFile.readAsString()).trim()
              : '',
        ) ??
        1028;
    if (await File('$root/generate').exists()) {
      await file.parent.create(recursive: true);
      if (await file.exists()) {
        throw StateError('Synthetic copy already exists');
      }
      final report = await HttpOverrides.runZoned(
        () => runSyntheticChatRehearsal(
          file: file,
          open: AppDatabase.fixedNativeFile,
          workerDirectory: file.parent,
          messageCount: messageCount,
          repeats: 1,
        ),
        createHttpClient: (_) => throw StateError('Network is refused'),
      );
      debugPrint(
        'ASTORIA_SYNTHETIC_GENERATED ${report['generate_ms']} '
        'messages=${report['messages']} db=${report['db_bytes']}',
      );
      return;
    }
    if (!await file.exists()) throw StateError('Synthetic copy is missing');
    final compareBaseline = !await File('$root/cursor-only').exists();
    final report = await HttpOverrides.runZoned(
      () => runSyntheticChatRehearsal(
        file: file,
        open: AppDatabase.fixedNativeFile,
        workerDirectory: file.parent,
        messageCount: messageCount,
        repeats: 3,
        compareBaseline: compareBaseline,
      ),
      createHttpClient: (_) => throw StateError('Network is refused'),
    );
    final text = jsonEncode(report);
    const size = 900;
    final parts = (text.length + size - 1) ~/ size;
    for (var i = 0; i < parts; i++) {
      debugPrint(
        'ASTORIA_SYNTHETIC_PART ${i + 1} $parts '
        '${text.substring(i * size, (i + 1) * size > text.length ? text.length : (i + 1) * size)}',
      );
    }
    debugPrint('ASTORIA_SYNTHETIC_DONE');
  } catch (e, st) {
    debugPrint('ASTORIA_SYNTHETIC_FAIL ${e.runtimeType}\n$st');
  }
}
