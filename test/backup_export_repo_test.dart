import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/backup_export_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/services/backup/backup_archive_writer.dart';
import 'package:glaze_flutter/core/services/backup/backup_exporter.dart';

final class _ReplacementReadProbe extends QueryInterceptor {
  Future<void> Function()? beforeRead;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('FROM "memory_event_replacement_rows"')) {
      final callback = beforeRead;
      beforeRead = null;
      await callback?.call();
    }
    return executor.runSelect(statement, args);
  }
}

void main() {
  test('ZIP stages registry and replacement rows from the same snapshot', () async {
    final root = Directory.systemTemp.createTempSync('backup_snapshot_');
    addTearDown(() => root.delete(recursive: true));
    final path = File('${root.path}/snapshot.db');
    final live = AppDatabase.forTesting(NativeDatabase(path));
    addTearDown(live.close);
    await live.customSelect('PRAGMA journal_mode = WAL').getSingle();
    final probe = _ReplacementReadProbe();
    final reader = AppDatabase.forTesting(
      NativeDatabase(path).interceptWith(probe),
    );
    addTearDown(reader.close);
    await reader.customSelect('SELECT 1').get();

    Future<void> insertEvent(String id) => live.customStatement(
      "INSERT INTO memory_event_rows (id, session_id, branch_id, kind, description, state, accepted_at, created_at) VALUES (?, 's', 's', 'action', 'An event', 'completed', 1, 1)",
      [id],
    );
    await insertEvent('original');
    await live.customStatement(
      "INSERT INTO memory_event_invalidation_rows (session_id, branch_id, target_type, target_id, reason, created_at) VALUES ('s', 's', 'event', 'original', 'changed', 1)",
    );
    probe.beforeRead = () => live.transaction(() async {
      await insertEvent('successor');
      await live
          .into(live.memoryEventReplacementRows)
          .insert(
            MemoryEventReplacementRowsCompanion.insert(
              sessionId: 's',
              branchId: 's',
              originalEventId: 'original',
              successorEventId: 'successor',
              acceptedAt: 2,
            ),
          );
    });
    final file =
        await BackupArchiveWriter(
          BackupExportRepo(reader),
          LedgerReconciliationRunRepo(reader),
          reader,
        ).build(
          directory: root.path,
          imageDirectory: root.path,
          tableNames: BackupExporter.tableNames,
          schemaVersion: BackupExporter.schemaVersion,
          includeApiKeys: false,
          preferences: const {},
        );
    final zip = ZipDecoder().decodeBytes(await File(file).readAsBytes());
    expect(zip.findFile('tables/memory_event_replacement_rows.jsonl'), isNull);
    final events = utf8.decode(
      zip.findFile('tables/memory_event_rows.jsonl')!.content,
    );
    expect(jsonDecode(events.trim())['id'], 'original');
    expect(
      (await live.select(live.memoryEventReplacementRows).getSingle())
          .successorEventId,
      'successor',
    );
  });

  test('pages are byte-bounded and an oversized row stays intact', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await db
        .into(db.characters)
        .insert(CharactersCompanion.insert(charId: 'c', name: 'Synthetic'));
    final texts = [
      'Ж' * 400000,
      'Ж' * 400000,
      'Ж' * 400000,
      'x' * (BackupExportRepo.pageBytes + 100),
      'Ж' * 400000,
    ];
    for (var i = 0; i < texts.length; i++) {
      await db
          .into(db.chatSessions)
          .insert(
            ChatSessionsCompanion.insert(
              sessionId: 's$i',
              characterId: 'c',
              sessionIndex: i,
              messagesJson: texts[i],
            ),
          );
    }
    final pages = await BackupExportRepo(db).pages('chat_sessions').toList();
    expect(pages.map((page) => page.length), [2, 1, 1, 1]);
    final rows = pages.expand((page) => page).toList();
    expect(rows.map((row) => row['session_id']), [
      's0',
      's1',
      's2',
      's3',
      's4',
    ]);
    expect(rows.map((row) => row['messages_json']), texts);
    for (final page in pages.where((page) => page.length > 1)) {
      final bytes = page.fold<int>(
        0,
        (total, row) =>
            total +
            row.values.fold<int>(
              0,
              (sum, value) => sum + utf8.encode('$value').length,
            ),
      );
      expect(bytes, lessThanOrEqualTo(BackupExportRepo.pageBytes));
    }
  });
}
