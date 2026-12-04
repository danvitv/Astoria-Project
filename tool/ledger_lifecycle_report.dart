import 'dart:convert';
import 'dart:io';

import 'package:glaze_flutter/core/db/repositories/ledger_lifecycle_report_repo.dart';
import 'package:sqlite3/sqlite3.dart';

/// Intentionally separate from app startup: no default database or write mode.
void main(List<String> args) {
  if (args.length != 2 || args.any((value) => value.trim().isEmpty)) {
    stderr.writeln(
      'Usage: dart run tool/ledger_lifecycle_report.dart <sqlite-copy> <session-id>',
    );
    exitCode = 64;
    return;
  }
  try {
    final report = const LedgerLifecycleReportRepo().read(
      databasePath: args[0],
      sessionId: args[1],
    );
    stdout.writeln(const JsonEncoder.withIndent('  ').convert(report));
    if (report['status'] != 'complete') exitCode = 1;
  } on SqliteException catch (error) {
    stderr.writeln(
      'Ledger report could not read the database (SQLite ${error.extendedResultCode}).',
    );
    exitCode = 1;
  }
}
