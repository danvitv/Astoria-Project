import 'dart:async';
import 'dart:isolate';

import 'package:drift/drift.dart';

import '../app_db.dart';
import '../../llm/prompt/exact_lorebook_manifest.dart';

typedef _Codec = LorebookEntrySnapshotCodec;

/// `false` stores manifest and evidence rows logically again. Compact rows
/// stay readable either way.
const lorebookEntrySnapshotsEnabled = bool.fromEnvironment(
  'ASTORIA_LOREBOOK_SNAPSHOTS',
  defaultValue: true,
);

/// Counts of one compaction pass.
final class LorebookManifestCompactionResult {
  const LorebookManifestCompactionResult({
    required this.compacted,
    required this.skipped,
    required this.failed,
    required this.paused,
    required this.payloadBytesBefore,
    required this.payloadBytesAfter,
  });

  final int compacted;
  /// Logical rows that would not reproduce their bytes exactly, and rows
  /// another pass compacted in the meantime.
  final int skipped;
  final int failed;
  final bool paused;
  final int payloadBytesBefore;
  final int payloadBytesAfter;
}

/// Stored form of lorebook-use manifests. A manifest, and the evidence row of
/// each of its entries, repeats the entry with its raw and rendered text for
/// every generation of a chat. A stored row keeps the light fields and names
/// that heavy part by content hash; `lorebook_entry_snapshots` holds it once.
///
/// Everything outside this class deals in logical rows: the exact JSON, byte
/// for byte, that was stored before. Only the `insert…` and `copy…` methods
/// and [compactStored] write the compact form, always inside the caller's
/// transaction; this class never starts one, except [compactStored].
final class LorebookManifestStorage {
  LorebookManifestStorage(
    this._db, {
    this.enabled = lorebookEntrySnapshotsEnabled,
    bool cacheSnapshots = false,
  }) : _cache = cacheSnapshots ? <String, Map<String, dynamic>?>{} : null;

  final AppDatabase _db;

  /// Whether new rows are written compactly.
  final bool enabled;

  /// Only for an instance that lives inside one read snapshot (a transaction-
  /// scoped export). A long-lived instance must not cache: snapshots are
  /// released while it is alive.
  final Map<String, Map<String, dynamic>?>? _cache;

  // ---------------------------------------------------------------- reading

  /// The canonical logical manifest of a stored row. Refused when a named
  /// snapshot is missing or the expansion is not the content the row hashes.
  Future<String> logicalManifestJson(LorebookUseManifestRow row) async {
    if (!_Codec.namesSnapshot(row.manifestJson)) return row.manifestJson;
    return _Codec.expandManifestJson(
      row.manifestJson,
      row.manifestHash,
      await _snapshotsFor(_Codec.manifestReferences(row.manifestJson)),
    );
  }

  /// Logical evidence of stored rows, in the same order.
  Future<List<String>> logicalEvidence(
    List<LorebookUseManifestEntryRow> rows,
  ) async {
    final references = [
      for (final row in rows) _Codec.evidenceReference(row.evidenceJson),
    ];
    final snapshots = await _snapshotsFor(references.nonNulls);
    return [
      for (var i = 0; i < rows.length; i++)
        if (references[i] case final reference?)
          _Codec.expandEvidence(rows[i].evidenceJson, snapshots[reference])
        else
          rows[i].evidenceJson,
    ];
  }

  /// Whether two stored manifest rows are the same logical manifest.
  Future<bool> sameManifest(
    LorebookUseManifestRow first,
    LorebookUseManifestRow second,
  ) async =>
      first.manifestJson == second.manifestJson ||
      await logicalManifestJson(first) == await logicalManifestJson(second);

  /// Whether two stored evidence rows are the same logical evidence.
  Future<bool> sameEvidence(
    LorebookUseManifestEntryRow first,
    LorebookUseManifestEntryRow second,
  ) async =>
      first.evidenceJson == second.evidenceJson ||
      (await logicalEvidence([first])).single ==
          (await logicalEvidence([second])).single;

  /// Wire JSON (`toJson` keys) of stored rows as logical rows.
  Future<Map<String, dynamic>> logicalManifestRow(
    Map<String, dynamic> stored,
  ) async {
    final json = stored['manifestJson'] as String;
    if (!_Codec.namesSnapshot(json)) return stored;
    return {
      ...stored,
      'manifestJson': await _manifestPayload(
        json,
        stored['manifestHash'] as String,
      ),
    };
  }

  Future<Map<String, dynamic>> logicalEntryRow(
    Map<String, dynamic> stored,
  ) async {
    final json = stored['evidenceJson'] as String;
    final reference = _Codec.evidenceReference(json);
    if (reference == null) return stored;
    return {...stored, 'evidenceJson': await _evidencePayload(json)};
  }

  /// A `SELECT *` row (column names) of one of the two manifest tables, with
  /// its payload expanded. The backup archive stores rows in this shape.
  Future<Map<String, dynamic>> logicalRawRow(
    String table,
    Map<String, dynamic> stored,
  ) async {
    switch (table) {
      case 'lorebook_use_manifests':
        final json = stored['manifest_json'] as String;
        if (!_Codec.namesSnapshot(json)) return stored;
        return {
          ...stored,
          'manifest_json': await _manifestPayload(
            json,
            stored['manifest_hash'] as String,
          ),
        };
      case 'lorebook_use_manifest_entries':
        final json = stored['evidence_json'] as String;
        final reference = _Codec.evidenceReference(json);
        if (reference == null) return stored;
        return {...stored, 'evidence_json': await _evidencePayload(json)};
      default:
        throw ArgumentError.value(table, 'table', 'Not a manifest table');
    }
  }

  Future<String> _manifestPayload(String storedJson, String hash) async =>
      _Codec.expandManifestJson(
        storedJson,
        hash,
        await _snapshotsFor(_Codec.manifestReferences(storedJson)),
      );

  Future<String> _evidencePayload(String storedJson) async {
    final reference = _Codec.evidenceReference(storedJson)!;
    final snapshots = await _snapshotsFor([reference]);
    return _Codec.expandEvidence(storedJson, snapshots[reference]);
  }

  Future<Map<String, Map<String, dynamic>>> _snapshotsFor(
    Iterable<String> ids,
  ) async {
    final found = <String, Map<String, dynamic>>{};
    final missing = <String>{};
    for (final id in ids) {
      final cache = _cache;
      if (cache != null && cache.containsKey(id)) {
        final cached = cache[id];
        if (cached != null) found[id] = cached;
        continue;
      }
      missing.add(id);
    }
    if (missing.isEmpty) return found;
    final rows =
        await (_db.select(_db.lorebookEntrySnapshots)
              ..where((table) => table.snapshotId.isIn(missing)))
            .get();
    final present = {for (final row in rows) row.snapshotId: row.heavyJson};
    for (final id in missing) {
      final heavyJson = present[id];
      if (heavyJson == null) {
        _cache?[id] = null;
        continue;
      }
      // A snapshot is its id: a row that does not hash to it is refused.
      if (_Codec.snapshotId(heavyJson) != id) {
        throw const FormatException('Manifest entry snapshot is corrupt');
      }
      final heavy = _Codec.decodeObject(heavyJson);
      found[id] = heavy;
      _cache?[id] = heavy;
    }
    return found;
  }

  // ---------------------------------------------------------------- writing

  /// Writes a verified logical manifest and its derived entries.
  Future<void> insertManifest({
    required String sessionId,
    required String messageId,
    required int swipeId,
    required int agentSwipeId,
    required String manifestJson,
    required String manifestHash,
    required int manifestSchemaVersion,
    required String finalPromptHash,
    required String presetSnapshotHash,
    required int createdAt,
    required List<
      ({String lorebookId, String entryId, int entryOrder, String evidenceJson})
    >
        entries,
  }) async {
    final compact = _compactManifest(manifestJson, manifestHash);
    await _insertSnapshots(compact?.snapshots.values ?? const []);
    await _db
        .into(_db.lorebookUseManifests)
        .insert(
          LorebookUseManifestsCompanion.insert(
            sessionId: sessionId,
            messageId: messageId,
            swipeId: swipeId,
            agentSwipeId: agentSwipeId,
            manifestJson: Value(compact?.json ?? manifestJson),
            manifestHash: Value(manifestHash),
            manifestSchemaVersion: Value(manifestSchemaVersion),
            finalPromptHash: Value(finalPromptHash),
            presetSnapshotHash: Value(presetSnapshotHash),
            createdAt: createdAt,
          ),
        );
    for (final entry in entries) {
      await insertEntry(
        sessionId: sessionId,
        messageId: messageId,
        swipeId: swipeId,
        agentSwipeId: agentSwipeId,
        lorebookId: entry.lorebookId,
        entryId: entry.entryId,
        entryOrder: entry.entryOrder,
        evidenceJson: entry.evidenceJson,
      );
    }
  }

  /// Writes a logical row that arrived from a backup or cloud sync.
  Future<void> insertManifestRow(LorebookUseManifestRow logical) =>
      insertManifest(
        sessionId: logical.sessionId,
        messageId: logical.messageId,
        swipeId: logical.swipeId,
        agentSwipeId: logical.agentSwipeId,
        manifestJson: logical.manifestJson,
        manifestHash: logical.manifestHash,
        manifestSchemaVersion: logical.manifestSchemaVersion,
        finalPromptHash: logical.finalPromptHash,
        presetSnapshotHash: logical.presetSnapshotHash,
        createdAt: logical.createdAt,
        entries: const [],
      );

  /// Writes one logical evidence row.
  Future<void> insertEntry({
    required String sessionId,
    required String messageId,
    required int swipeId,
    required int agentSwipeId,
    required String lorebookId,
    required String entryId,
    required int entryOrder,
    required String evidenceJson,
  }) async {
    final compact = _compactEvidence(evidenceJson);
    if (compact != null) await _insertSnapshot(compact.heavyJson);
    await _db
        .into(_db.lorebookUseManifestEntries)
        .insert(
          LorebookUseManifestEntriesCompanion.insert(
            sessionId: sessionId,
            messageId: messageId,
            swipeId: swipeId,
            agentSwipeId: agentSwipeId,
            lorebookId: lorebookId,
            entryId: entryId,
            entryOrder: entryOrder,
            evidenceJson: Value(compact?.json ?? evidenceJson),
          ),
        );
  }

  /// Writes a logical evidence row that arrived from a backup or cloud sync.
  Future<void> insertEntryRow(LorebookUseManifestEntryRow logical) =>
      insertEntry(
        sessionId: logical.sessionId,
        messageId: logical.messageId,
        swipeId: logical.swipeId,
        agentSwipeId: logical.agentSwipeId,
        lorebookId: logical.lorebookId,
        entryId: logical.entryId,
        entryOrder: logical.entryOrder,
        evidenceJson: logical.evidenceJson,
      );

  /// Copies a manifest and its entries to another session in the form they
  /// are stored. The source is read back first: a compact row is copied only
  /// with every snapshot it names. Snapshots are shared, not copied.
  Future<void> copyManifest({
    required LorebookUseManifestRow manifest,
    required List<LorebookUseManifestEntryRow> entries,
    required String toSessionId,
  }) async {
    await logicalManifestJson(manifest);
    await logicalEvidence(entries);
    await _db
        .into(_db.lorebookUseManifests)
        .insert(
          LorebookUseManifestsCompanion.insert(
            sessionId: toSessionId,
            messageId: manifest.messageId,
            swipeId: manifest.swipeId,
            agentSwipeId: manifest.agentSwipeId,
            manifestJson: Value(manifest.manifestJson),
            manifestHash: Value(manifest.manifestHash),
            manifestSchemaVersion: Value(manifest.manifestSchemaVersion),
            finalPromptHash: Value(manifest.finalPromptHash),
            presetSnapshotHash: Value(manifest.presetSnapshotHash),
            createdAt: manifest.createdAt,
          ),
        );
    for (final entry in entries) {
      await _db
          .into(_db.lorebookUseManifestEntries)
          .insert(
            LorebookUseManifestEntriesCompanion.insert(
              sessionId: toSessionId,
              messageId: entry.messageId,
              swipeId: entry.swipeId,
              agentSwipeId: entry.agentSwipeId,
              lorebookId: entry.lorebookId,
              entryId: entry.entryId,
              entryOrder: entry.entryOrder,
              evidenceJson: Value(entry.evidenceJson),
            ),
          );
    }
  }

  /// A stored manifest is written only in the form its own reader accepts.
  ({String json, Map<String, String> snapshots})? _compactManifest(
    String logicalJson,
    String hash,
  ) =>
      enabled ? _Codec.compactManifest(logicalJson, hash) : null;

  ({String json, String heavyJson})? _compactEvidence(String logicalJson) =>
      enabled ? _Codec.compactEvidence(logicalJson) : null;

  Future<void> _insertSnapshots(Iterable<String> heavyJsons) async {
    for (final heavyJson in heavyJsons) {
      await _insertSnapshot(heavyJson);
    }
  }

  Future<void> _insertSnapshot(String heavyJson) => _db
      .into(_db.lorebookEntrySnapshots)
      .insert(
        LorebookEntrySnapshotsCompanion.insert(
          snapshotId: _Codec.snapshotId(heavyJson),
          heavyJson: heavyJson,
        ),
        onConflict: DoNothing(),
      );

  // ------------------------------------------------------------- compaction

  /// Rewrites stored logical manifests and their entries compactly, one
  /// manifest per transaction, starting a new one only between manifests.
  /// A pass is resumable: each pass continues with the rows that are still
  /// logical, whether the previous one paused, failed or was killed.
  Future<LorebookManifestCompactionResult> compactStored({
    bool Function()? shouldPause,
    Duration yieldFor = const Duration(milliseconds: 16),
    int batchSize = 16,
    FutureOr<void> Function(int compacted)? onProgress,
  }) async {
    var compacted = 0, skipped = 0, failed = 0;
    var bytesBefore = 0, bytesAfter = 0;
    var paused = false;
    var cursor = 0;
    while (!(shouldPause?.call() ?? false)) {
      final batch = await _db
          .customSelect(
            'SELECT rowid AS source_rowid, session_id, message_id, swipe_id, '
            'agent_swipe_id, manifest_json, manifest_hash '
            'FROM lorebook_use_manifests '
            'WHERE rowid > ? AND instr(manifest_json, ?) = 0 '
            'ORDER BY rowid LIMIT ?',
            variables: [
              Variable.withInt(cursor),
              Variable.withString(_Codec.referenceMarker),
              Variable.withInt(batchSize),
            ],
            readsFrom: {_db.lorebookUseManifests},
          )
          .get();
      if (batch.isEmpty) break;
      cursor = batch.last.read<int>('source_rowid');
      List<_CompactionPlan?> plans;
      try {
        plans = await _planBatch([
          for (final row in batch)
            _LogicalManifest(
              row.read<String>('session_id'),
              row.read<String>('message_id'),
              row.read<int>('swipe_id'),
              row.read<int>('agent_swipe_id'),
              row.read<String>('manifest_json'),
              row.read<String>('manifest_hash'),
            ),
        ]);
      } catch (_) {
        // Nothing was written: the rows stay logical and exact.
        failed += batch.length;
        continue;
      }
      for (final plan in plans) {
        if (shouldPause?.call() ?? false) {
          paused = true;
          break;
        }
        if (plan == null) {
          skipped++;
        } else {
          try {
            await _apply(plan);
            compacted++;
            bytesBefore += plan.bytesBefore;
            bytesAfter += plan.bytesAfter;
          } catch (_) {
            // The transaction rolled back: the rows stay logical and exact.
            failed++;
          }
        }
        await onProgress?.call(compacted);
        // Let frames, chat queries and generation writes in between.
        await Future<void>.delayed(yieldFor);
      }
    }
    paused = paused || (shouldPause?.call() ?? false);
    return LorebookManifestCompactionResult(
      compacted: compacted,
      skipped: skipped,
      failed: failed,
      paused: paused,
      payloadBytesBefore: bytesBefore,
      payloadBytesAfter: bytesAfter,
    );
  }

  /// Reads the evidence rows of the batch and computes every compaction in
  /// one worker isolate. A manifest whose rows are not in entry order, or
  /// whose text would not come back byte for byte, yields null and stays.
  Future<List<_CompactionPlan?>> _planBatch(
    List<_LogicalManifest> batch,
  ) async {
    final table = _db.lorebookUseManifestEntries;
    final inputs = <List<String>?>[];
    final sizes = <int>[];
    for (final source in batch) {
      final entries =
          await (_db.select(table)
                ..where(
                  (row) =>
                      row.sessionId.equals(source.sessionId) &
                      row.messageId.equals(source.messageId) &
                      row.swipeId.equals(source.swipeId) &
                      row.agentSwipeId.equals(source.agentSwipeId),
                )
                ..orderBy([(row) => OrderingTerm.asc(row.entryOrder)]))
              .get();
      sizes.add(
        source.json.length +
            entries.fold(0, (sum, entry) => sum + entry.evidenceJson.length),
      );
      var ordered = true;
      for (var i = 0; i < entries.length; i++) {
        if (entries[i].entryOrder != i) ordered = false;
      }
      inputs.add(
        ordered
            ? [
                source.json,
                source.hash,
                for (final entry in entries) entry.evidenceJson,
              ]
            : null,
      );
    }
    final units = await _compactOffThread(inputs);
    return [
      for (var i = 0; i < batch.length; i++)
        if (units[i] case final unit?)
          _CompactionPlan(
            batch[i],
            sizes[i],
            unit.manifest,
            unit.snapshots,
            inputs[i]!.sublist(2),
            unit.evidences,
          )
        else
          null,
    ];
  }

  /// One manifest per transaction. Rows are immutable outside this pass, so
  /// each rewrite also requires the exact payload that was planned; a row
  /// deleted and re-created meanwhile makes the transaction roll back.
  Future<void> _apply(_CompactionPlan plan) async {
    final source = plan.source;
    await _db.transaction(() async {
      await _insertSnapshots(plan.snapshots);
      final updated = await _db.customUpdate(
        'UPDATE lorebook_use_manifests SET manifest_json = ? '
        'WHERE session_id = ? AND message_id = ? AND swipe_id = ? '
        'AND agent_swipe_id = ? AND manifest_json = ?',
        variables: [
          Variable.withString(plan.manifest),
          Variable.withString(source.sessionId),
          Variable.withString(source.messageId),
          Variable.withInt(source.swipeId),
          Variable.withInt(source.agentSwipeId),
          Variable.withString(source.json),
        ],
        updates: {_db.lorebookUseManifests},
      );
      if (updated != 1) {
        throw StateError('Manifest changed while it was compacted');
      }
      for (var i = 0; i < plan.logicalEvidences.length; i++) {
        final changed = await _db.customUpdate(
          'UPDATE lorebook_use_manifest_entries SET evidence_json = ? '
          'WHERE session_id = ? AND message_id = ? AND swipe_id = ? '
          'AND agent_swipe_id = ? AND entry_order = ? AND evidence_json = ?',
          variables: [
            Variable.withString(plan.evidences[i]),
            Variable.withString(source.sessionId),
            Variable.withString(source.messageId),
            Variable.withInt(source.swipeId),
            Variable.withInt(source.agentSwipeId),
            Variable.withInt(i),
            Variable.withString(plan.logicalEvidences[i]),
          ],
          updates: {_db.lorebookUseManifestEntries},
        );
        if (changed != 1) {
          throw StateError('Manifest entry changed while it was compacted');
        }
      }
    });
  }
}

/// One stored manifest the pass selected, with its identity columns.
final class _LogicalManifest {
  const _LogicalManifest(
    this.sessionId,
    this.messageId,
    this.swipeId,
    this.agentSwipeId,
    this.json,
    this.hash,
  );

  final String sessionId;
  final String messageId;
  final int swipeId;
  final int agentSwipeId;
  final String json;
  final String hash;
}

/// A compaction computed off the UI isolate and not yet applied.
final class _CompactionPlan {
  const _CompactionPlan(
    this.source,
    this.bytesBefore,
    this.manifest,
    this.snapshots,
    this.logicalEvidences,
    this.evidences,
  );

  final _LogicalManifest source;
  final int bytesBefore;

  /// The compact manifest and the compact evidence rows, in entry order.
  final String manifest;
  final List<String> evidences;

  /// The evidence rows the compact ones replace, in the same order.
  final List<String> logicalEvidences;
  final List<String> snapshots;

  int get bytesAfter =>
      manifest.length + evidences.fold(0, (sum, json) => sum + json.length);
}
/// Off the UI isolate, one isolate for a whole batch. Top-level functions on
/// purpose: a closure created in a storage method would capture the database,
/// which cannot be sent.
Future<List<({String manifest, List<String> snapshots, List<String> evidences})?>>
_compactOffThread(List<List<String>?> inputs) => Isolate.run(
  () => [for (final input in inputs) input == null ? null : _compactUnit(input)],
);

/// Pure and isolate-safe: a logical manifest with its evidence rows in entry
/// order, or null when any row must stay logical. A manifest is compacted only
/// together with every entry that names the same snapshot at the same index.
({String manifest, List<String> snapshots, List<String> evidences})? _compactUnit(
  List<String> input,
) {
  final manifest = LorebookEntrySnapshotCodec.compactManifest(input[0], input[1]);
  if (manifest == null) return null;
  final references = LorebookEntrySnapshotCodec.manifestReferenceList(
    manifest.json,
  );
  final evidences = input.sublist(2);
  if (references.length != evidences.length) return null;
  final stored = <String>[];
  for (var i = 0; i < evidences.length; i++) {
    final compact = LorebookEntrySnapshotCodec.compactEvidence(evidences[i]);
    if (compact == null) return null;
    if (references[i] != LorebookEntrySnapshotCodec.snapshotId(compact.heavyJson)) {
      return null;
    }
    stored.add(compact.json);
  }
  return (
    manifest: manifest.json,
    snapshots: manifest.snapshots.values.toList(growable: false),
    evidences: stored,
  );
}
