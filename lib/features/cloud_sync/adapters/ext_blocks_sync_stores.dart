import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/db/app_db.dart';
import '../../../core/db/repositories/character_folder_repo.dart';
import '../../../core/db/repositories/extension_presets_repository.dart';
import '../../../core/db/repositories/info_blocks_repository.dart';
import '../../../core/db/repositories/session_lorebook_embedding_job_repo.dart';
import '../../../core/db/repositories/summary_repo.dart';
import '../../../core/db/repositories/tracker_snapshot_repo.dart';
import '../../../core/db/repositories/tracker_repo.dart';
import '../../../core/models/tracker.dart';
import '../../../core/models/chat_message.dart';
import '../../../core/models/tracker_snapshot.dart';
import '../../../core/services/card_rewriter/card_rewriter_contracts.dart';
import '../../extensions/models/extension_preset.dart';
import '../../extensions/models/extensions_settings.dart';
import '../../extensions/models/info_block.dart';
import '../sync_repo_interfaces.dart';

export 'reconciliation_state_sync_store.dart' show ReconciliationStateSyncStore;

// ---------------------------------------------------------------------------
// ExtensionPresetSyncStore
// ---------------------------------------------------------------------------

class ExtensionPresetSyncStore implements SyncExtensionPresetStore {
  final ExtensionPresetsRepository _repo;

  ExtensionPresetSyncStore(this._repo);

  @override
  Future<List<ExtensionPreset>> getAll() => _repo.getAll();

  @override
  Future<ExtensionPreset?> getById(String id) => _repo.getById(id);

  @override
  Future<void> put(ExtensionPreset p) async {
    final existing = await _repo.getById(p.id);
    if (existing == null) {
      await _repo.insert(p);
    } else {
      await _repo.updatePreset(p);
    }
  }

  @override
  Future<void> delete(String id) => _repo.deletePreset(id);
}

// ---------------------------------------------------------------------------
// ExtensionsSettingsSyncStore
// ---------------------------------------------------------------------------

class ExtensionsSettingsSyncStore implements SyncExtensionsSettingsStore {
  static const _storageKey = 'extensions_settings';

  @override
  Future<ExtensionsSettings> get() async {
    final prefs = await SharedPreferences.getInstance();
    final jsonStr = prefs.getString(_storageKey);
    if (jsonStr == null) return const ExtensionsSettings();
    try {
      return ExtensionsSettings.fromJson(
        jsonDecode(jsonStr) as Map<String, dynamic>,
      );
    } catch (_) {
      return const ExtensionsSettings();
    }
  }

  @override
  Future<void> put(ExtensionsSettings s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_storageKey, jsonEncode(s.toJson()));
  }
}

// ---------------------------------------------------------------------------
// InfoBlockSyncStore
// ---------------------------------------------------------------------------

class InfoBlockSyncStore implements SyncInfoBlockStore {
  final InfoBlocksRepository _repo;

  InfoBlockSyncStore(this._repo);

  @override
  Future<List<String>> getAllSessionIds() => _repo.getAllSessionIds();

  @override
  Future<List<InfoBlock>> getBySessionId(String sessionId) =>
      _repo.getBySessionId(sessionId);

  @override
  Future<void> deleteBySessionId(String sessionId) =>
      _repo.deleteBySessionId(sessionId);

  @override
  Future<void> insert(InfoBlock block) => _repo.insert(block);
}

/// Adapter wrapping [TrackerSnapshotRepo] for cloud sync. Per-session
/// collection, same shape as [InfoBlockSyncStore].
class TrackerSnapshotSyncStore implements SyncAtomicTrackerSnapshotStore {
  final TrackerSnapshotRepo _repo;

  TrackerSnapshotSyncStore(this._repo);

  @override
  Future<List<String>> getAllSessionIds() => _repo.getAllSessionIds();

  @override
  Future<List<Map<String, dynamic>>> getBySessionId(String sessionId) async {
    final snapshots = await _repo.getBySessionId(sessionId);
    // Generated snapshot.toJson() leaves Tracker objects in its nested list.
    // The sync store exposes JSON values that can be decoded directly as well
    // as encoded for upload/fingerprinting, without an implicit JSON roundtrip.
    return snapshots
        .map(
          (snapshot) => {
            ...snapshot.toJson(),
            'trackers': snapshot.trackers
                .map((tracker) => tracker.toJson())
                .toList(),
          },
        )
        .toList();
  }

  @override
  Future<void> deleteBySessionId(String sessionId) =>
      _repo.deleteBySessionId(sessionId);

  @override
  Future<void> insertRaw(Map<String, dynamic> snapshot) async {
    await _repo.upsert(TrackerSnapshot.fromJson(snapshot));
  }

  @override
  Future<void> replaceBySessionId(
    String sessionId,
    List<TrackerSnapshot> snapshots, {
    List<TrackerSnapshot>? expectedSnapshots,
    ChatSession? expectedChat,
    void Function()? checkCurrent,
  }) => _repo.replaceForSession(
    sessionId,
    snapshots,
    expectedSnapshots: expectedSnapshots,
    expectedChat: expectedChat,
    checkCurrent: checkCurrent,
  );
}

/// Adapter wrapping [TrackerRepo] for cloud sync of the live Tracker Values
/// store. Snapshots are synced separately; this preserves current mutable rows
/// such as canon overrides/locks that may not be represented by an accepted
/// assistant-turn snapshot yet.
class TrackerValueSyncStore implements SyncTrackerValueStore {
  final TrackerRepo _repo;

  TrackerValueSyncStore(this._repo);

  @override
  Future<List<String>> getAllSessionIds() => _repo.getAllSessionIds();

  @override
  Future<List<Map<String, dynamic>>> getBySessionId(String sessionId) async {
    final trackers = await _repo.getBySessionId(sessionId);
    return trackers.map((t) => t.toJson()).toList();
  }

  @override
  Future<void> deleteBySessionId(String sessionId) =>
      _repo.clearForSession(sessionId);

  @override
  Future<void> insertRaw(Map<String, dynamic> tracker) async {
    await _repo.upsert(Tracker.fromJson(tracker));
  }
}

// ---------------------------------------------------------------------------
// ChatSummarySyncStore
// ---------------------------------------------------------------------------

/// Adapter wrapping [SummaryRepo] for cloud sync of chat summaries.
/// Per-session collection, same shape as [TrackerValueSyncStore].
class ChatSummarySyncStore implements SyncChatSummaryStore {
  final SummaryRepo _repo;

  ChatSummarySyncStore(this._repo);

  @override
  Future<List<String>> getAllSessionIds() => _repo.getAllSessionIds();

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async {
    final row = await _repo.get(sessionId);
    if (row == null) return null;
    return {
      'sessionId': row.sessionId,
      'content': row.content,
      'enabled': row.enabled,
      'messageCount': row.messageCount,
      'prompt': row.prompt,
      'updatedAt': row.updatedAt,
    };
  }

  @override
  Future<void> putRaw(Map<String, dynamic> summary) async {
    final sessionId = summary['sessionId'] as String? ?? '';
    if (sessionId.isEmpty) return;
    await _repo.putSynced(
      sessionId: sessionId,
      content: summary['content'] as String? ?? '',
      messageCount: summary['messageCount'] as int? ?? 0,
      enabled: summary['enabled'] as bool? ?? true,
      prompt: summary['prompt'] as String?,
      updatedAt: summary['updatedAt'] as int? ?? 0,
    );
  }

  @override
  Future<void> deleteBySessionId(String sessionId) =>
      _repo.deleteBySessionId(sessionId);
}

// ---------------------------------------------------------------------------
// CharacterFolderSyncStore
// ---------------------------------------------------------------------------

/// Adapter wrapping [CharacterFolderRepo] for cloud sync of character folders
/// and their membership rows. Singleton — all folders + members in one JSON.
class CharacterFolderSyncStore implements SyncCharacterFolderStore {
  final CharacterFolderRepo _repo;

  CharacterFolderSyncStore(this._repo);

  @override
  Future<Map<String, dynamic>> getAll() async {
    final folders = await _repo.getFolders();
    final members = await _repo.getAllMembers();
    return {
      '__singleton': true,
      'folders': folders
          .map(
            (f) => {
              'folderId': f.id,
              'name': f.name,
              'color': f.color,
              'sortOrder': f.sortOrder,
              'createdAt': f.createdAt,
              'updatedAt': f.updatedAt,
            },
          )
          .toList(),
      'members': members
          .map(
            (m) => {
              'folderId': m.folderId,
              'charId': m.charId,
              'addedAt': m.addedAt,
            },
          )
          .toList(),
    };
  }

  @override
  Future<void> applyAll(Map<String, dynamic> data) async {
    final folders =
        (data['folders'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final members =
        (data['members'] as List?)?.cast<Map<String, dynamic>>() ?? [];

    await _repo.deleteAllFoldersAndMembers();
    for (final f in folders) {
      await _repo.upsertFolderRaw(
        CharacterFolderRow(
          folderId: f['folderId'] as String? ?? '',
          name: f['name'] as String? ?? '',
          color: f['color'] as String?,
          sortOrder: f['sortOrder'] as int? ?? 0,
          createdAt: f['createdAt'] as int? ?? 0,
          updatedAt: f['updatedAt'] as int? ?? 0,
        ),
      );
    }
    for (final m in members) {
      await _repo.upsertMemberRaw(
        CharacterFolderMemberRow(
          folderId: m['folderId'] as String? ?? '',
          charId: m['charId'] as String? ?? '',
          addedAt: m['addedAt'] as int? ?? 0,
        ),
      );
    }
  }
}

// ---------------------------------------------------------------------------
// MemoryGraphSyncStore
// ---------------------------------------------------------------------------

/// Adapter for cloud sync of the 5 memory-graph tables. Per-session —
/// all rows for one session packed into a single JSON payload.
class MemoryGraphSyncStore implements SyncMemoryGraphStore {
  final AppDatabase _db;

  MemoryGraphSyncStore(this._db);

  @override
  Future<List<String>> getAllSessionIds() async {
    final ids = <String>{};
    final catalog = await _db
        .customSelect(
          "SELECT DISTINCT chat_session_id FROM memory_catalog_rows",
        )
        .get();
    for (final r in catalog) {
      ids.add(r.read<String>('chat_session_id'));
    }
    final entities = await _db
        .customSelect("SELECT DISTINCT chat_session_id FROM memory_entity_rows")
        .get();
    for (final r in entities) {
      ids.add(r.read<String>('chat_session_id'));
    }
    final salience = await _db
        .customSelect(
          "SELECT DISTINCT chat_session_id FROM memory_salience_rows",
        )
        .get();
    for (final r in salience) {
      ids.add(r.read<String>('chat_session_id'));
    }
    final cadence = await _db
        .customSelect(
          "SELECT DISTINCT chat_session_id FROM memory_cadence_rows",
        )
        .get();
    for (final r in cadence) {
      ids.add(r.read<String>('chat_session_id'));
    }
    final consolidation = await _db
        .customSelect(
          "SELECT DISTINCT chat_session_id FROM memory_consolidation_rows",
        )
        .get();
    for (final r in consolidation) {
      ids.add(r.read<String>('chat_session_id'));
    }
    return ids.toList();
  }

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async {
    final catalog = await (_db.select(
      _db.memoryCatalogRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).get();
    final entities = await (_db.select(
      _db.memoryEntityRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).get();
    final salience = await (_db.select(
      _db.memorySalienceRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).get();
    final cadence = await (_db.select(
      _db.memoryCadenceRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).get();
    final consolidation = await (_db.select(
      _db.memoryConsolidationRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).get();

    if (catalog.isEmpty &&
        entities.isEmpty &&
        salience.isEmpty &&
        cadence.isEmpty &&
        consolidation.isEmpty) {
      return null;
    }

    return {
      '__memoryGraph': true,
      'sessionId': sessionId,
      'catalog': catalog.map((r) => r.toJson()).toList(),
      'entities': entities.map((r) => r.toJson()).toList(),
      'salience': salience.map((r) => r.toJson()).toList(),
      'cadence': cadence.map((r) => r.toJson()).toList(),
      'consolidation': consolidation.map((r) => r.toJson()).toList(),
    };
  }

  @override
  Future<void> applyBySessionId(
    String sessionId,
    Map<String, dynamic> data,
  ) async {
    await _db.transaction(() async {
      await _applyBySessionId(sessionId, data);
    });
  }

  Future<void> _applyBySessionId(
    String sessionId,
    Map<String, dynamic> data,
  ) async {
    await deleteBySessionId(sessionId);

    final catalog =
        (data['catalog'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final entities =
        (data['entities'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final salience =
        (data['salience'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final cadence =
        (data['cadence'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final consolidation =
        (data['consolidation'] as List?)?.cast<Map<String, dynamic>>() ?? [];

    for (final row in catalog) {
      await _db
          .into(_db.memoryCatalogRows)
          .insert(
            MemoryCatalogRow.fromJson(row),
            mode: InsertMode.insertOrReplace,
          );
    }
    for (final row in entities) {
      await _db
          .into(_db.memoryEntityRows)
          .insert(
            MemoryEntityRow.fromJson(row),
            mode: InsertMode.insertOrReplace,
          );
    }
    for (final row in salience) {
      await _db
          .into(_db.memorySalienceRows)
          .insert(
            MemorySalienceRow.fromJson(row),
            mode: InsertMode.insertOrReplace,
          );
    }
    for (final row in cadence) {
      await _db
          .into(_db.memoryCadenceRows)
          .insert(
            MemoryCadenceRow.fromJson(row),
            mode: InsertMode.insertOrReplace,
          );
    }
    for (final row in consolidation) {
      await _db
          .into(_db.memoryConsolidationRows)
          .insert(
            MemoryConsolidationRow.fromJson(row),
            mode: InsertMode.insertOrReplace,
          );
    }
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    await (_db.delete(
      _db.memoryCatalogRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.memoryEntityRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.memorySalienceRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.memoryCadenceRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.memoryConsolidationRows,
    )..where((t) => t.chatSessionId.equals(sessionId))).go();
  }
}

/// Adapter for atomic character knowledge and immutable session baselines.
/// Retained/retracted rows are intentionally included: their lifecycle is
/// provenance, not disposable cache state.
class CharacterKnowledgeSyncStore implements SyncCharacterKnowledgeStore {
  final AppDatabase _db;

  CharacterKnowledgeSyncStore(this._db);

  @override
  Future<List<String>> getAllSessionIds() async {
    final ids = <String>{};
    final facts = await _db
        .customSelect(
          'SELECT DISTINCT chat_session_id FROM character_knowledge_fact_rows',
        )
        .get();
    final baselines = await _db
        .customSelect(
          'SELECT DISTINCT chat_session_id FROM character_session_baseline_rows',
        )
        .get();
    for (final row in [...facts, ...baselines]) {
      ids.add(row.read<String>('chat_session_id'));
    }
    return ids.toList();
  }

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async {
    final facts = await (_db.select(
      _db.characterKnowledgeFactRows,
    )..where((row) => row.chatSessionId.equals(sessionId))).get();
    final baseline = await (_db.select(
      _db.characterSessionBaselineRows,
    )..where((row) => row.chatSessionId.equals(sessionId))).getSingleOrNull();
    if (facts.isEmpty && baseline == null) return null;
    return {
      '__characterKnowledge': true,
      'sessionId': sessionId,
      'facts': facts.map((row) => row.toJson()).toList(),
      if (baseline != null) 'baseline': baseline.toJson(),
    };
  }

  @override
  Future<void> applyBySessionId(
    String sessionId,
    Map<String, dynamic> data,
  ) async {
    final facts = (data['facts'] as List?)?.cast<Map<String, dynamic>>() ?? [];
    final baseline = data['baseline'] as Map<String, dynamic>?;
    await _db.transaction(() async {
      await deleteBySessionId(sessionId);
      for (final fact in facts) {
        await _db
            .into(_db.characterKnowledgeFactRows)
            .insert(
              CharacterKnowledgeFactRow.fromJson(fact),
              mode: InsertMode.insertOrReplace,
            );
      }
      if (baseline != null) {
        await _db
            .into(_db.characterSessionBaselineRows)
            .insert(
              CharacterSessionBaselineRow.fromJson(baseline),
              mode: InsertMode.insertOrReplace,
            );
      }
    });
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    await (_db.delete(
      _db.characterKnowledgeFactRows,
    )..where((row) => row.chatSessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.characterSessionBaselineRows,
    )..where((row) => row.chatSessionId.equals(sessionId))).go();
  }
}

/// Syncs the current session-local lorebook projection without manufacturing
/// rewrite history that does not exist on the receiving device.
class SessionLorebookOverlaySyncStore
    implements SyncSessionLorebookOverlayStore {
  SessionLorebookOverlaySyncStore(this._db)
    : _embeddingJobs = SessionLorebookEmbeddingJobRepo(_db);

  static const _marker = '__sessionLorebookOverlays';
  static const _schemaVersion = 1;

  final AppDatabase _db;
  final SessionLorebookEmbeddingJobRepo _embeddingJobs;

  @override
  Future<bool> hasBySessionId(String sessionId) async {
    final table = _db.sessionLorebookEvolutionRows;
    final row =
        await (_db.selectOnly(table)
              ..addColumns([table.chatSessionId])
              ..where(table.chatSessionId.equals(sessionId))
              ..limit(1))
            .getSingleOrNull();
    return row != null;
  }

  @override
  Future<List<String>> getAllSessionIds() async {
    final rows = await _db
        .customSelect(
          'SELECT DISTINCT chat_session_id '
          'FROM session_lorebook_evolution_rows '
          'ORDER BY chat_session_id',
        )
        .get();
    return rows
        .map((row) => row.read<String>('chat_session_id'))
        .toList(growable: false);
  }

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async {
    final rows = await _readRows(sessionId);
    return rows.isEmpty ? null : _payload(sessionId, rows);
  }

  @override
  Future<void> applyBySessionId(
    String sessionId,
    Map<String, dynamic> data,
  ) async {
    await _db.transaction(() async {
      final incoming = await _decodeAndValidate(sessionId, data);
      final sessions = _db.chatSessions;
      final owner = await (_db.selectOnly(sessions)
            ..addColumns([sessions.sessionId])
            ..where(sessions.sessionId.equals(sessionId)))
          .getSingleOrNull();
      if (owner == null) {
        throw StateError(
          'Session lorebook overlays have no owning chat: $sessionId',
        );
      }

      final local = await _readRows(sessionId);
      if (_canonicalRows(local) == _canonicalRows(incoming)) return;

      await _deleteProjection(sessionId, clearLoreHistory: true);
      for (final row in incoming) {
        await _db.into(_db.sessionLorebookEvolutionRows).insert(row);
      }

      final projectionHash = CardCanonicalizer.scalarSha256(
        _canonicalRows(incoming),
      );
      final rootCheckpoint =
          await (_db.select(_db.sessionCanonCheckpointRows)
                ..where((row) => row.chatSessionId.equals(sessionId))
                ..orderBy([(row) => OrderingTerm.asc(row.sequence)])
                ..limit(1))
              .getSingleOrNull();
      if (rootCheckpoint != null) {
        for (final row in incoming) {
          await _db
              .into(_db.sessionLorebookRevisionRows)
              .insert(
                SessionLorebookRevisionRowsCompanion.insert(
                  checkpointId: rootCheckpoint.id,
                  chatSessionId: sessionId,
                  lorebookId: row.lorebookId,
                  entryId: row.entryId,
                  baseContentHash: row.baseContentHash,
                  previousContentHash: row.contentHash,
                  content: row.content,
                  contentHash: row.contentHash,
                  rewriteOperationId: 'cloud-overlay@$projectionHash',
                  createdAt: rootCheckpoint.createdAt,
                ),
              );
        }
      }

      final workToken = 'cloud-overlay:$projectionHash';
      for (final row in incoming) {
        await _embeddingJobs.enqueueInTransaction(
          sessionId: sessionId,
          checkpointId: workToken,
          lorebookId: row.lorebookId,
          entryId: row.entryId,
          expectedContentHash: row.contentHash,
        );
      }
    });
  }

  @override
  Future<void> deleteBySessionId(String sessionId) => _db.transaction(
    () => _deleteProjection(sessionId, clearLoreHistory: true),
  );

  Future<List<SessionLorebookEvolutionRow>> _readRows(String sessionId) =>
      (_db.select(_db.sessionLorebookEvolutionRows)
            ..where((row) => row.chatSessionId.equals(sessionId))
            ..orderBy([
              (row) => OrderingTerm.asc(row.lorebookId),
              (row) => OrderingTerm.asc(row.entryId),
            ]))
          .get();

  Future<List<SessionLorebookEvolutionRow>> _decodeAndValidate(
    String sessionId,
    Map<String, dynamic> data,
  ) async {
    if (sessionId.isEmpty ||
        data[_marker] != true ||
        data['schemaVersion'] != _schemaVersion ||
        data['sessionId'] != sessionId) {
      throw const FormatException('Invalid session lorebook overlay payload');
    }
    final rawOverlays = data['overlays'];
    if (rawOverlays is! List) {
      throw const FormatException('Lorebook overlays must be a list');
    }

    final lorebooks = <String, Set<String>>{};
    final rows = <SessionLorebookEvolutionRow>[];
    final targets = <String>{};
    for (final raw in rawOverlays) {
      if (raw is! Map<Object?, Object?>) {
        throw const FormatException('Lorebook overlay must be an object');
      }
      final json = Map<String, dynamic>.from(raw);
      final SessionLorebookEvolutionRow row;
      try {
        row = SessionLorebookEvolutionRow(
          chatSessionId: json['chatSessionId'] as String,
          lorebookId: json['lorebookId'] as String,
          entryId: json['entryId'] as String,
          baseContent: json['baseContent'] as String,
          baseContentHash: json['baseContentHash'] as String,
          content: json['content'] as String,
          contentHash: json['contentHash'] as String,
          createdAt: 0,
          updatedAt: 0,
        );
      } catch (error) {
        throw FormatException('Invalid lorebook overlay row', error);
      }
      if (row.chatSessionId != sessionId ||
          row.lorebookId.isEmpty ||
          row.entryId.isEmpty ||
          row.baseContentHash !=
              CardCanonicalizer.scalarSha256(row.baseContent) ||
          row.contentHash != CardCanonicalizer.scalarSha256(row.content)) {
        throw const FormatException(
          'Invalid lorebook overlay identity or hash',
        );
      }
      final target = _targetKey(row.lorebookId, row.entryId);
      if (!targets.add(target)) {
        throw const FormatException('Duplicate lorebook overlay target');
      }

      var entryIds = lorebooks[row.lorebookId];
      if (entryIds == null) {
        final source =
            await (_db.select(_db.lorebooks)
                  ..where((book) => book.lorebookId.equals(row.lorebookId)))
                .getSingleOrNull();
        if (source == null) {
          throw FormatException('Missing source lorebook ${row.lorebookId}');
        }
        final rawEntries = jsonDecode(source.entriesJson);
        if (rawEntries is! List) {
          throw FormatException('Invalid source lorebook ${row.lorebookId}');
        }
        entryIds = rawEntries
            .whereType<Map<Object?, Object?>>()
            .map((entry) => entry['id']?.toString() ?? '')
            .where((id) => id.isNotEmpty)
            .toSet();
        lorebooks[row.lorebookId] = entryIds;
      }
      if (!entryIds.contains(row.entryId)) {
        throw FormatException(
          'Missing source lorebook entry ${row.lorebookId}:${row.entryId}',
        );
      }
      rows.add(row);
    }
    rows.sort(_compareRows);
    return rows;
  }

  Future<void> _deleteProjection(
    String sessionId, {
    required bool clearLoreHistory,
  }) async {
    await (_db.delete(
      _db.sessionLorebookEmbeddingJobRows,
    )..where((row) => row.chatSessionId.equals(sessionId))).go();
    await (_db.delete(_db.embeddings)..where(
          (row) =>
              row.sourceType.equals('session_lorebook_entry') &
              row.sourceId.equals(sessionId),
        ))
        .go();
    if (clearLoreHistory) {
      // Checkpoints also own card transitions. Preserve them and reset only
      // lore history so the imported projection becomes the new lore root.
      await (_db.delete(
        _db.sessionLorebookRevisionRows,
      )..where((row) => row.chatSessionId.equals(sessionId))).go();
    }
    await (_db.delete(
      _db.sessionLorebookEvolutionRows,
    )..where((row) => row.chatSessionId.equals(sessionId))).go();
  }

  static Map<String, dynamic> _payload(
    String sessionId,
    Iterable<SessionLorebookEvolutionRow> source,
  ) {
    final rows = source.toList()..sort(_compareRows);
    return {
      _marker: true,
      'schemaVersion': _schemaVersion,
      'sessionId': sessionId,
      'overlays': [
        for (final row in rows)
          {
            'chatSessionId': row.chatSessionId,
            'lorebookId': row.lorebookId,
            'entryId': row.entryId,
            'baseContent': row.baseContent,
            'baseContentHash': row.baseContentHash,
            'content': row.content,
            'contentHash': row.contentHash,
          },
      ],
    };
  }

  static String _canonicalRows(Iterable<SessionLorebookEvolutionRow> source) {
    final rows = source.toList()..sort(_compareRows);
    return jsonEncode([
      for (final row in rows)
        {
          'chatSessionId': row.chatSessionId,
          'lorebookId': row.lorebookId,
          'entryId': row.entryId,
          'baseContent': row.baseContent,
          'baseContentHash': row.baseContentHash,
          'content': row.content,
          'contentHash': row.contentHash,
        },
    ]);
  }

  static int _compareRows(
    SessionLorebookEvolutionRow first,
    SessionLorebookEvolutionRow second,
  ) {
    final lorebook = first.lorebookId.compareTo(second.lorebookId);
    return lorebook != 0 ? lorebook : first.entryId.compareTo(second.entryId);
  }

  static String _targetKey(String lorebookId, String entryId) =>
      '$lorebookId\u0000$entryId';
}
