// Skipped unless ASTORIA_LEDGER_REHEARSAL_DB names a disposable database copy.
// Set ASTORIA_LEDGER_REHEARSAL_VACUUM=1 to measure VACUUM on that copy as well.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';

import 'ledger_rehearsal.dart';

void main() {
  final path = Platform.environment['ASTORIA_LEDGER_REHEARSAL_DB'];
  test(
    'compact every reconciliation session in a disposable copy',
    () async {
      final report = await runLedgerRehearsal(
        file: File(path!),
        open: AppDatabase.fixedNativeFile,
        vacuum: Platform.environment['ASTORIA_LEDGER_REHEARSAL_VACUUM'] == '1',
      );
      // Counts, sizes and timings only; no identifiers or payloads.
      // ignore: avoid_print
      print('ASTORIA_LEDGER_REHEARSAL ${jsonEncode(report)}');
      expect(report['unexpected_statuses'], isEmpty);
      expect(report['evidence_equal'], isTrue);
      expect(report['evidence_equal_after_vacuum'], anyOf(isNull, isTrue));
    },
    skip: path == null,
    timeout: const Timeout(Duration(minutes: 90)),
  );
}
