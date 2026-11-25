import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/database_compaction.dart';

/// Opt-in real-file rehearsal. The file is a disposable copy: compaction
/// rewrites it. Prints sizes and counts only.
void main() {
  final path = Platform.environment['ASTORIA_COMPACTION_REHEARSAL_DB'];
  test(
    'rebuild a migrated database copy',
    () async {
      final file = File(path!);
      var db = AppDatabase.forTesting(NativeDatabase.createInBackground(file));
      addTearDown(db.close);

      Future<List<dynamic>> row(String sql) async =>
          (await db.customSelect(sql).getSingle()).data.values.toList();

      final tables = await (db.customSelect('''
      SELECT name FROM sqlite_schema
      WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
        AND sql NOT LIKE '%INTEGER PRIMARY KEY%'
      ORDER BY name
    ''')).get();
      Future<Map<String, (int, int)>> rowids() async {
        final result = <String, (int, int)>{};
        for (final table in tables) {
          final name = table.read<String>('name');
          final value = await row(
            'SELECT count(*), coalesce(sum(rowid), 0) FROM "$name"',
          );
          result[name] = (value[0] as int, value[1] as int);
        }
        return result;
      }

      final schemaBefore =
          (await db.customSelect('PRAGMA schema_version').getSingle())
              .read<int>('schema_version');
      final rowidsBefore = await rowids();
      final compaction = DatabaseCompaction(db);
      final spaceBefore = await compaction.readFreeSpace();
      final bytesBefore = file.lengthSync();
      var announced = 0;
      final watch = Stopwatch()..start();
      final status = await compaction.afterMigration(
        shouldPause: () => false,
        onRebuildStart: () => announced++,
      );
      final elapsed = watch.elapsedMilliseconds;
      final spaceAfter = await compaction.readFreeSpace();
      final bytesAfter = file.lengthSync();
      final schemaAfter =
          (await db.customSelect('PRAGMA schema_version').getSingle())
              .read<int>('schema_version');
      final rowidsAfter = await rowids();
      final quick = (await db.customSelect('PRAGMA quick_check').getSingle())
          .read<String>('quick_check');

      // ignore: avoid_print
      print(
        'compaction rehearsal: status=$status announced=$announced '
        'file_before=$bytesBefore free_before=${spaceBefore.freeBytes} '
        'file_after=$bytesAfter free_after=${spaceAfter.freeBytes} '
        'ms=$elapsed schema=$schemaBefore->$schemaAfter quick_check=$quick '
        'rowid_tables=${tables.length}',
      );
      expect(status, DatabaseCompactionStatus.compacted);
      expect(announced, 1);
      expect(quick, 'ok');
      expect(spaceAfter.freeBytes, 0);
      expect(bytesAfter, lessThan(bytesBefore));
      expect(rowidsAfter, rowidsBefore);
    },
    skip: path == null,
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
