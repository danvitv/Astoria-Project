import 'dart:convert';

import 'package:drift/drift.dart';

import '../../llm/vector_math.dart';
import '../app_db.dart';
import 'session_lorebook_embedding_job_repo.dart';

/// Database operations for restoring a portable backup into the live database.
class PortableBackupRestoreRepo {
  const PortableBackupRestoreRepo(this._db);

  final AppDatabase _db;

  static const compactStateTables = {
    'reconciliation_state_storage_rows',
    'reconciliation_state_checkpoint_rows',
    'reconciliation_state_transition_rows',
  };
  static const effectTable = 'ledger_reconciliation_effects';
  static const compactRestoreInputs = {
    'chat_sessions',
    'reconciliation_successful_runs',
    effectTable,
  };

  Future<Map<String, Set<String>>> readExistingColumns() async {
    final existingColumns = <String, Set<String>>{};
    final allTableNames = await _db
        .customSelect(
          "SELECT name FROM sqlite_master WHERE type='table' "
          "AND name NOT LIKE 'sqlite_%' AND name NOT LIKE 'drift_%'",
        )
        .get();
    for (final t in allTableNames) {
      final tName = t.read<String>('name');
      final cols = await _db.customSelect("PRAGMA table_info('$tName')").get();
      existingColumns[tName] = cols.map((c) => c.read<String>('name')).toSet();
    }
    return existingColumns;
  }

  Future<void> disableForeignKeys() =>
      _db.customStatement('PRAGMA foreign_keys = OFF');

  Future<void> enableForeignKeys() =>
      _db.customStatement('PRAGMA foreign_keys = ON');

  Future<void> checkpointWal() =>
      _db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');

  Future<void> restoreCompactInputSpan(Future<void> Function() restore) =>
      _db.transaction(restore);

  Future<bool> hasPublishedReconciliation() async {
    final marker = await _db.customSelect('''
      SELECT 1 FROM reconciliation_state_storage_rows
      WHERE is_published = 1 LIMIT 1
    ''').getSingleOrNull();
    return marker != null;
  }

  Future<void> _clearCompactReconciliationState(
    void Function() checkCancellation,
  ) async {
    // Restored effects are full legacy rows. A stale published marker could
    // otherwise make a reader use the target's old compact history.
    checkCancellation();
    for (final table in compactStateTables) {
      await _db.customStatement('DELETE FROM $table');
    }
  }

  Future<void> clearAgentOpsStateMissingFromLegacyBackup(
    void Function() checkCancellation,
  ) => _db.transaction(() async {
    await _clearCompactReconciliationState(checkCancellation);
    for (final table in const [
      'card_evolution_writer_calls',
      'card_evolution_claims',
      'card_evolution_observations',
      'card_evolution_collector_runs',
      'ledger_reconciliation_cursors',
      'ledger_reconciliation_cleanup_journals',
      'ledger_reconciliation_checkpoints',
      'ledger_reconciliation_effects',
      'reconciliation_run_invalidations',
      'reconciliation_successful_runs',
      'lorebook_use_acceptance_records',
      'lorebook_use_manifest_entries',
      'lorebook_use_manifests',
    ]) {
      await _db.customStatement('DELETE FROM $table');
    }
  });

  Future<void> clearLegacyCollectorCadence() => _db.transaction(() async {
    await _db.customStatement(
      'DELETE FROM card_evolution_writer_calls WHERE claim_id IN '
      "(SELECT id FROM card_evolution_claims WHERE status <> 'completed')",
    );
    await _db.customStatement(
      "DELETE FROM card_evolution_claims WHERE status <> 'completed'",
    );
    await _db.customStatement('DELETE FROM card_evolution_collector_runs');
    await _db.customStatement('DELETE FROM card_evolution_observations');
  });

  Future<void> clearMemoryEventInvalidations() =>
      _db.customStatement('DELETE FROM memory_event_invalidation_rows');

  Future<void> clearMemoryEventRegistryMissingFromLegacyBackup() =>
      _db.transaction(() async {
        await clearMemoryEventInvalidations();
        await _db.customStatement('DELETE FROM memory_event_link_rows');
        await _db.customStatement('DELETE FROM memory_event_source_rows');
        await _db.customStatement('DELETE FROM memory_event_rows');
      });

  /// [table] comes from the live schema via [readExistingColumns].
  Future<void> clearTableForRestore(
    String table,
    void Function() checkCancellation,
  ) async {
    if (compactRestoreInputs.contains(table)) {
      // The sequence already owns the transaction. A failed delete must
      // abort the group instead of leaving old and new rows mixed.
      if (table == effectTable) {
        await _clearCompactReconciliationState(checkCancellation);
      }
      await _db.customStatement('DELETE FROM $table');
      return;
    }
    try {
      await _db.customStatement('DELETE FROM $table');
    } catch (_) {}
  }

  /// Builds and queues one INSERT at a time, consuming [rows] inside the
  /// batch so callers can prepare rows lazily. Table and column names come
  /// from the live schema via [readExistingColumns].
  Future<void> insertRows(
    String tableName,
    Set<String> knownCols,
    Iterable<Map<String, dynamic>> rows,
  ) => _db.batch((batch) {
    for (final row in rows) {
      final columns = row.keys.where(knownCols.contains).toList();
      if (columns.isEmpty) continue;

      final placeholders = columns.map((_) => '?').join(', ');
      final quotedColumns = columns.map((c) => '"$c"').join(', ');
      final args = <dynamic>[];
      for (final c in columns) {
        final v = row[c];
        args.add(_columnValue(tableName, c, v));
      }
      batch.customStatement(
        'INSERT OR REPLACE INTO $tableName ($quotedColumns) VALUES ($placeholders)',
        args,
      );
    }
  });

  dynamic _columnValue(String tableName, String column, dynamic value) {
    if (tableName == 'embeddings' && column == 'vectors_blob') {
      final bytes = vectorBytesFromJson(value);
      if (bytes != null) return bytes;
    }
    return value is List || value is Map ? jsonEncode(value) : value;
  }

  Future<void> applyLegacyStudioRuntimePayloads(
    List<Map<String, dynamic>> rows,
  ) => _db.applyLegacyStudioRuntimePayloads(rows);

  Future<void> rebuildSessionLorebookEmbeddingQueue() => _db.transaction(
    () async {
      await _db.customStatement(
        "DELETE FROM embeddings WHERE source_type = 'session_lorebook_entry'",
      );
      await _db.delete(_db.sessionLorebookEmbeddingJobRows).go();
      final overlays = await _db.select(_db.sessionLorebookEvolutionRows).get();
      final jobs = SessionLorebookEmbeddingJobRepo(_db);
      for (final overlay in overlays) {
        final checkpoint =
            await (_db.select(_db.sessionCanonCheckpointRows)
                  ..where(
                    (row) => row.chatSessionId.equals(overlay.chatSessionId),
                  )
                  ..orderBy([(row) => OrderingTerm.desc(row.sequence)])
                  ..limit(1))
                .getSingleOrNull();
        if (checkpoint == null) continue;
        await jobs.enqueueInTransaction(
          sessionId: overlay.chatSessionId,
          checkpointId: checkpoint.id,
          lorebookId: overlay.lorebookId,
          entryId: overlay.entryId,
          expectedContentHash: overlay.contentHash,
        );
      }
    },
  );

  Future<void> clearLocalConsolidationJobs() async {
    await _db.customStatement('DELETE FROM memory_consolidation_job_item_rows');
    await _db.customStatement('DELETE FROM memory_consolidation_job_rows');
  }

  Future<void> updateCharacterGallery(String charId, String galleryJson) =>
      _db.customStatement(
        'UPDATE characters SET gallery_json = ? WHERE char_id = ?',
        [galleryJson, charId],
      );

  Future<void> updateCharacterAvatar(String charId, String avatarPath) =>
      _db.customStatement(
        'UPDATE characters SET avatar_path = ? WHERE char_id = ?',
        [avatarPath, charId],
      );

  Future<void> updatePersonaAvatar(String personaId, String avatarPath) =>
      _db.customStatement(
        'UPDATE personas SET avatar_path = ? WHERE persona_id = ?',
        [avatarPath, personaId],
      );
}
