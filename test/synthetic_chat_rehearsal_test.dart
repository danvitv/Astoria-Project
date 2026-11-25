import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';

import 'synthetic_chat_rehearsal.dart';

void main() {
  final directory = Platform.environment['ASTORIA_SYNTHETIC_REHEARSAL_DIR'];
  test(
    'measure ordinary Send preparation on a synthetic chat',
    () async {
      final workerDirectory = await Directory.systemTemp.createTemp(
        'synthetic_rehearsal',
      );
      addTearDown(() => workerDirectory.delete(recursive: true));
      final report = await runSyntheticChatRehearsal(
        file: File('$directory${Platform.pathSeparator}synthetic.db'),
        open: (file) =>
            AppDatabase.forTesting(NativeDatabase.createInBackground(file)),
        workerDirectory: workerDirectory,
        messageCount:
            int.tryParse(
              Platform.environment['ASTORIA_SYNTHETIC_REHEARSAL_MESSAGES'] ??
                  '',
            ) ??
            1028,
        compareBaseline:
            Platform.environment['ASTORIA_SYNTHETIC_REHEARSAL_CURSOR_ONLY'] !=
            '1',
        repeats:
            int.tryParse(
              Platform.environment['ASTORIA_SYNTHETIC_REHEARSAL_REPEATS'] ?? '',
            ) ??
            3,
      );
      // Counts, sizes and timings only; the chat itself is generated.
      // ignore: avoid_print
      print('ASTORIA_SYNTHETIC ${jsonEncode(report)}');
    },
    skip: directory == null,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
