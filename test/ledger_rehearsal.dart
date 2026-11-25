// Opt-in rehearsal of the chat-open Ledger migration over every session of a
// private database copy. Nothing is printed or returned except counts, sizes,
// timings and booleans: no session identifiers and no payloads.
//
// The copy goes through the production `ChatOpenLedgerMigration.migrateOnOpen`
// for each session with reconciliation runs, in ascending order of ordinal (the
// order the user would open them is not reproduced). Then the database is
// reopened and every stored effect is read and validated again.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show OrderingTerm, driftRuntimeOptions;
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_ledger_migration.dart';

const _snapshots =
    'length(CAST(before_ledger_json AS BLOB)) + '
    'length(CAST(after_ledger_json AS BLOB)) + '
    'length(CAST(before_knowledge_json AS BLOB)) + '
    'length(CAST(after_knowledge_json AS BLOB))';

Future<Map<String, Object?>> _fileState(File file) async {
  Future<int> size(String suffix) async {
    final part = File('${file.path}$suffix');
    return await part.exists() ? await part.length() : 0;
  }

  return {
    'db_bytes': await size(''),
    'wal_bytes': await size('-wal'),
    'journal_bytes': await size('-journal'),
  };
}

Future<int> _pragma(AppDatabase db, String name) async =>
    (await db.customSelect('PRAGMA $name').getSingle()).data.values.single
        as int;

Future<Map<String, Object?>> _storage(AppDatabase db) async {
  final page = await _pragma(db, 'page_size');
  final free = await _pragma(db, 'freelist_count');
  final pages = await _pragma(db, 'page_count');
  final effects = (await db.customSelect('''
        SELECT count(*) AS effects, coalesce(sum($_snapshots), 0) AS snapshots,
          coalesce(sum(length(CAST(actual_effects_json AS BLOB))), 0) AS diffs
        FROM ledger_reconciliation_effects
      ''').getSingle()).data;
  final compact = (await db.customSelect('''
        SELECT coalesce((SELECT sum(length(CAST(ledger_json AS BLOB)) +
          length(CAST(knowledge_json AS BLOB)))
          FROM reconciliation_state_checkpoint_rows), 0) AS checkpoints,
          coalesce((SELECT sum(length(CAST(bridge_delta_json AS BLOB)) +
          length(CAST(effect_delta_json AS BLOB)))
          FROM reconciliation_state_transition_rows), 0) AS deltas,
          (SELECT count(*) FROM reconciliation_state_checkpoint_rows) AS checkpoint_rows,
          (SELECT count(*) FROM reconciliation_state_transition_rows) AS transition_rows,
          (SELECT count(*) FROM reconciliation_state_storage_rows
            WHERE is_published = 1) AS published_sessions
      ''').getSingle()).data;
  return {
    'page_bytes': page,
    'page_count': pages,
    'freelist_pages': free,
    'freelist_bytes': free * page,
    for (final entry in {...effects, ...compact}.entries)
      // SQLite returns integers for these expressions.
      entry.key: (entry.value as num).toInt(),
  };
}

/// Identity, integrity and audit columns of every stored effect. The four
/// retired snapshot columns and the compact tables are deliberately excluded.
Future<String> _evidenceDigest(AppDatabase db) async {
  final rows = await db.customSelect('''
        SELECT session_id, run_id, before_state_hash, after_state_hash,
          effects_hash, created_at, length(CAST(actual_effects_json AS BLOB)) AS diff
        FROM ledger_reconciliation_effects ORDER BY session_id, run_id
      ''').get();
  final text = rows
      .map(
        (row) =>
            '${row.read<String>('session_id')}|${row.read<String>('run_id')}|'
            '${row.read<String>('before_state_hash')}|${row.read<String>('after_state_hash')}|'
            '${row.read<String>('effects_hash')}|${row.read<int>('created_at')}|${row.read<int>('diff')}',
      )
      .join('\n');
  return '${rows.length}:${sha256.convert(utf8.encode(text))}';
}

/// Reads every effect again through the logical reader. Effects that were
/// absent before the migration must stay absent.
Future<Map<String, Object?>> _reread(AppDatabase db) async {
  final watch = Stopwatch()..start();
  final repo = LedgerReconciliationRunRepo(db);
  final runs =
      await (db.select(db.ledgerReconciliationSuccessfulRuns)..orderBy([
            (row) => OrderingTerm.asc(row.sessionId),
            (row) => OrderingTerm.asc(row.ordinal),
          ]))
          .get();
  final stored = {
    for (final row
        in await db
            .customSelect('SELECT run_id FROM ledger_reconciliation_effects')
            .get())
      row.read<String>('run_id'),
  };
  var read = 0;
  var absent = 0;
  var readMs = 0;
  var validateMs = 0;
  for (final run in runs) {
    final timer = Stopwatch()..start();
    final effect = await repo.readEffect(run.id);
    readMs += timer.elapsedMicroseconds;
    if (!stored.contains(run.id)) {
      if (effect != null) throw StateError('An absent effect was invented');
      absent++;
      continue;
    }
    if (effect == null) throw StateError('A stored effect is not readable');
    timer.reset();
    final validation = repo.validateEffectRow(run, effect);
    validateMs += timer.elapsedMicroseconds;
    if (validation is! ReconciliationEffectValid) {
      throw StateError('A stored effect no longer validates');
    }
    read++;
  }
  return {
    'reread_ms': watch.elapsedMilliseconds,
    'read_ms': readMs ~/ 1000,
    'validate_ms': validateMs ~/ 1000,
    'read': read,
    'absent': absent,
  };
}

/// [open] must be the production native composition for an explicit file.
/// [vacuum] additionally measures `VACUUM` on the copy; the application does
/// not run it, and the figure only shows what file size it would reach.
Future<Map<String, Object?>> runLedgerRehearsal({
  required File file,
  required AppDatabase Function(File file) open,
  bool vacuum = false,
}) async {
  if (!await file.exists()) throw StateError('Rehearsal copy is missing');
  // The copy is opened twice by design; drift counts connections cumulatively.
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final report = <String, Object?>{'file_before_open': await _fileState(file)};
  var watch = Stopwatch()..start();
  var db = open(file);
  report['open_ms'] = watch.elapsedMilliseconds;
  final before = await _storage(db);
  final evidenceBefore = await _evidenceDigest(db);
  final sessions = await db.customSelect('''
        SELECT r.session_id AS sid, count(*) AS runs,
          (SELECT count(*) FROM ledger_reconciliation_effects e
            WHERE e.session_id = r.session_id) AS effects,
          coalesce((SELECT sum($_snapshots) FROM ledger_reconciliation_effects e
            WHERE e.session_id = r.session_id), 0) AS bytes,
          EXISTS(SELECT 1 FROM chat_sessions c
            WHERE c.session_id = r.session_id) AS has_chat
        FROM reconciliation_successful_runs r GROUP BY r.session_id
        ORDER BY r.session_id
      ''').get();
  report['rss_after_open_bytes'] = ProcessInfo.currentRss;

  // Staging grows the file before publication shrinks the payload.
  var peakBytes = 0;
  final statuses = <String, int>{};
  final results = <Map<String, Object?>>[];
  var orphans = 0;
  var orphanBytes = 0;
  watch.reset();
  for (final session in sessions) {
    final id = session.read<String>('sid');
    final snapshotBytes = (session.read<int>('bytes'));
    if (!session.read<bool>('has_chat')) {
      // Never opened by the user, so the chat-open path cannot reach it.
      orphans++;
      orphanBytes += snapshotBytes;
      continue;
    }
    final timer = Stopwatch()..start();
    var progressMs = 0;
    final status = await ChatOpenLedgerMigration(db).migrateOnOpen(
      id,
      shouldPause: () => false,
      onProgress: (staged, total) => progressMs = timer.elapsedMilliseconds,
    );
    statuses.update(status.name, (value) => value + 1, ifAbsent: () => 1);
    results.add({
      'ms': timer.elapsedMilliseconds,
      // The dialog follows staging only; verification runs unblocked.
      'progress_ms': progressMs,
      'runs': session.read<int>('runs'),
      'effects': session.read<int>('effects'),
      'snapshot_bytes': snapshotBytes,
      'status': status.name,
    });
    peakBytes = (await _fileState(file))['db_bytes'] as int;
  }
  final totalMs = watch.elapsedMilliseconds;
  results.sort((a, b) => (b['ms'] as int).compareTo(a['ms'] as int));
  final after = await _storage(db);
  final evidenceAfter = await _evidenceDigest(db);
  await db.close();
  // Before any reopen, VACUUM or other maintenance of the copy.
  final fileAfter = await _fileState(file);

  db = open(file);
  final reopened = await _reread(db);
  report['rss_peak_bytes'] = ProcessInfo.maxRss;
  var afterVacuum = <String, Object?>{};
  var vacuumMs = 0;
  var evidenceVacuum = '';
  if (vacuum) {
    watch.reset();
    await db.customStatement('VACUUM');
    vacuumMs = watch.elapsedMilliseconds;
    afterVacuum = await _storage(db);
    evidenceVacuum = await _evidenceDigest(db);
  }
  await db.close();

  final unexpected = [
    for (final result in results)
      if (!const {'published', 'skipped'}.contains(result['status']))
        result['status'],
  ];
  report.addAll({
    'storage_before': before,
    'storage_after': after,
    'file_after': fileAfter,
    'sessions_with_runs': sessions.length,
    'migrated_sessions': results.length,
    'orphan_sessions': orphans,
    'orphan_snapshot_bytes': orphanBytes,
    'statuses': statuses,
    'unexpected_statuses': unexpected,
    'total_ms': totalMs,
    'max_session': results.isEmpty ? null : results.first,
    'slowest': results.take(5).toList(),
    'median_session_ms': results.isEmpty
        ? 0
        : (results[(results.length - 1) ~/ 2]['ms'] as int),
    'peak_db_bytes_during_migration': peakBytes,
    'evidence_equal': evidenceBefore == evidenceAfter,
    if (vacuum) ...{
      'vacuum_ms': vacuumMs,
      'storage_after_vacuum': afterVacuum,
      'file_after_vacuum': await _fileState(file),
      'evidence_equal_after_vacuum': evidenceBefore == evidenceVacuum,
    },
    'reread': reopened,
  });
  return report;
}
