import 'dart:convert';

import 'package:drift/drift.dart';

import '../../llm/vector_math.dart';
import '../../models/memory_event_semantics.dart';
import '../../models/memory_source_manifest.dart';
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
  static const memoryEventTable = 'memory_event_rows';
  static const memoryEventSourceTable = 'memory_event_source_rows';
  static const memoryEventReplacementTable = 'memory_event_replacement_rows';
  static const memoryEventRegistryTables = {
    memoryEventTable,
    memoryEventSourceTable,
    'memory_event_link_rows',
    'memory_event_invalidation_rows',
  };
  static const structuredMemoryInputs = {
    ...memoryEventRegistryTables,
    'chat_sessions',
    'memory_book_rows',
  };

  Future<void> clearMemoryReplacementHistory() =>
      _db.customStatement('DELETE FROM $memoryEventReplacementTable');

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

  Future<void> restoreArchiveTables(Future<void> Function() restore) =>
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

  Future<void> restoreMemoryEventRegistry(
    Future<void> Function() restore, {
    required int schemaVersion,
    required bool structuredMemory,
    required bool replacementHistory,
    required void Function() checkCancellation,
  }) => _db.transaction(() async {
    checkCancellation();
    // A legacy replacement of the registry has no explicit lineage payload.
    // Never let stale edges bind to event IDs restored from a different archive.
    if (!replacementHistory) {
      await clearMemoryReplacementHistory();
    }
    if (schemaVersion < 14) {
      for (final table in memoryEventRegistryTables.toList().reversed) {
        await _db.customStatement('DELETE FROM $table');
      }
    } else if (schemaVersion < 15) {
      await _db.customStatement('DELETE FROM memory_event_invalidation_rows');
    }
    await restore();
    if (structuredMemory) {
      await _validateMemoryEventSemantics(checkCancellation);
    }
    if (replacementHistory) {
      final invalid = await _db.customSelect('''
        SELECT 1 FROM $memoryEventReplacementTable AS r
        WHERE NOT EXISTS (
          SELECT 1 FROM chat_sessions AS c WHERE c.session_id = r.session_id
        ) OR NOT EXISTS (
          SELECT 1 FROM memory_event_rows AS e WHERE e.id = r.original_event_id
          AND e.session_id = r.session_id AND e.branch_id = r.branch_id AND e.status = 'active'
        ) OR NOT EXISTS (
          SELECT 1 FROM memory_event_rows AS e WHERE e.id = r.successor_event_id
          AND e.session_id = r.session_id AND e.branch_id = r.branch_id AND e.status = 'active'
        ) OR NOT EXISTS (
          SELECT 1 FROM memory_event_invalidation_rows AS i
          WHERE i.target_type = 'event' AND i.target_id = r.original_event_id
          AND i.session_id = r.session_id AND i.branch_id = r.branch_id
        ) LIMIT 1
        ''').getSingleOrNull();
      if (invalid != null) {
        throw const FormatException('Invalid Memory replacement history.');
      }
    }
    checkCancellation();
  });

  static void canonicalizeMemoryEventSemantics(
    Map<String, dynamic> row, {
    required bool allowStructured,
  }) {
    final raw = row['semantics_json'];
    if (raw == null) return;
    if (!allowStructured || raw is! String) {
      throw const FormatException('Invalid structured memory event.');
    }
    row['semantics_json'] = jsonEncode(
      _decodeMemoryEventSemantics(raw).toJson(),
    );
  }

  static MemoryEventSemantics _decodeMemoryEventSemantics(String raw) {
    try {
      final semantics = MemoryEventSemantics.decode(raw);
      if (semantics != null) return semantics;
    } on FormatException {
      // Do not surface private claim text in a JSON decoder error.
    }
    throw const FormatException('Invalid structured memory event.');
  }

  Future<void> _validateMemoryEventSemantics(
    void Function() checkCancellation,
  ) async {
    final events = _db.memoryEventRows;
    final sources = _db.memoryEventSourceRows;
    String? after;
    while (true) {
      checkCancellation();
      final page =
          await (_db.select(events)
                ..where((row) {
                  final cursor = after;
                  return row.semanticsJson.isNotNull() &
                      (cursor == null
                          ? const Constant(true)
                          : row.id.isBiggerThanValue(cursor));
                })
                ..orderBy([(row) => OrderingTerm.asc(row.id)])
                ..limit(500))
              .get();
      if (page.isEmpty) return;
      for (final event in page) {
        checkCancellation();
        final cited = _decodeMemoryEventSemantics(
          event.semanticsJson!,
        ).claims.map((claim) => claim.sourceFingerprint).toSet();
        final matching =
            await (_db.select(sources)..where(
                  (row) =>
                      row.eventId.equals(event.id) &
                      row.sessionId.equals(event.sessionId) &
                      row.branchId.equals(event.branchId) &
                      row.fingerprint.isIn(cited),
                ))
                .get();
        // Historical or invalidated evidence can outlive the cited revision.
        // Check the archived source-row binding here. The prompt loader must
        // still re-prove the revision fingerprint, live history, invalidation
        // status and exact quote before any claim can be used as a prompt fact.
        final bound = <String>{};
        for (final source in matching) {
          checkCancellation();
          if (!_hasBoundSourceManifest(source)) {
            throw const FormatException(
              'Invalid memory semantic source manifest.',
            );
          }
          bound.add(source.fingerprint);
        }
        if (!bound.containsAll(cited)) {
          throw const FormatException('Memory semantic claim has no source.');
        }
      }
      after = page.last.id;
    }
  }

  static final _contentHash = RegExp(r'^[0-9a-f]{64}$');

  static bool _hasBoundSourceManifest(MemoryEventSourceRow row) {
    try {
      final ids = jsonDecode(row.messageIdsJson);
      final json = jsonDecode(row.sourceManifestJson);
      if (ids is! List || ids.isEmpty || json is! Map<String, dynamic>) {
        return false;
      }
      final manifest = MemorySourceManifest.fromJson(json);
      return row.memoryEntryId.isNotEmpty &&
          row.revisionId.isNotEmpty &&
          row.sourceSwipeId >= 0 &&
          row.sourceAgentSwipeId >= 0 &&
          manifest.version == 1 &&
          manifest.originSessionId.trim().isNotEmpty &&
          manifest.messages.length == ids.length &&
          manifest.messages.asMap().entries.every((entry) {
            final stamp = entry.value;
            return stamp.messageId == ids[entry.key] &&
                stamp.messageId.trim().isNotEmpty &&
                stamp.swipeId >= 0 &&
                stamp.agentSwipeId >= 0 &&
                _contentHash.hasMatch(stamp.contentHash);
          });
    } on FormatException {
      return false;
    }
  }

  /// [table] comes from the live schema via [readExistingColumns].
  Future<void> clearTableForRestore(
    String table,
    void Function() checkCancellation, {
    bool strict = false,
  }) async {
    if (strict ||
        compactRestoreInputs.contains(table) ||
        memoryEventRegistryTables.contains(table)) {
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
      final verb = tableName == memoryEventReplacementTable
          ? 'INSERT'
          : 'INSERT OR REPLACE';
      batch.customStatement(
        '$verb INTO $tableName ($quotedColumns) VALUES ($placeholders)',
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

  Future<void> fillMissingCharacterGallery(String charId, String galleryJson) =>
      _db.customStatement(
        'UPDATE characters SET gallery_json = ? WHERE char_id = ? AND gallery_json IS NULL',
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
