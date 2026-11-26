import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/application/sync_reconciliation_source.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/lorebook_manifest_storage.dart';
import 'package:glaze_flutter/core/db/repositories/lorebook_use_manifest_repo.dart';
import 'package:glaze_flutter/core/llm/prompt/exact_lorebook_manifest.dart';
import 'package:glaze_flutter/core/models/lorebook.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/ext_blocks_sync_stores.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/reconciliation_manifest_index.dart';

typedef _Codec = LorebookEntrySnapshotCodec;
const _marker = LorebookEntrySnapshotCodec.referenceMarker;
const _zero = Duration.zero;

/// Entry text of a realistic size: the light fields of an entry are small,
/// so the gain shows only when the text is longer than they are.
final _lore = List.filled(600, 'lore entry text,').join();
const _opening = 'Welcome to the story.';
const _messages = [
  {
    'id': 'opening-assistant',
    'role': 'assistant',
    'content': _opening,
    'swipes': [_opening],
    'agentSwipes': <Object>[],
  },
  {'id': 'user-1', 'role': 'user', 'content': 'Begin.'},
];

LorebookUseGenerationIdentity _identity(
  String message, {
  String session = 'session',
}) => LorebookUseGenerationIdentity(
  sessionId: session,
  messageId: message,
  swipeId: 0,
  agentSwipeId: 0,
);

/// Builds one durable manifest with [seed] in every text field.
ExactLorebookManifest _durable(String seed, {String? text}) {
  final content = text ?? _lore;
  return ExactLorebookManifest(
    entries: [
      for (var i = 0; i < 3; i++)
        ExactLorebookManifestEntry.fromMergedEntry(
          entry: LorebookEntry(
            id: 'entry-$i',
            lorebookId: 'book',
            content: '$content "$seed" $i — {{user}}\n\t"x"',
            position: 'worldInfoBefore',
            order: i + 1,
          ),
          source: 'keyword',
          classification: 'worldInfoBefore',
          injectionIndex: i,
          renderedContent: 'rendered $seed $i',
        ),
    ],
    promptProvenance: const ExactLorebookPromptProvenance(
      characterId: 'character',
      presetSnapshotHash: 'preset-hash',
    ),
    providerMessagesHash: 'final-prompt-hash',
  );
}

List<LorebookUseManifestEntryInput> _entries(ExactLorebookManifest durable) => [
  for (var i = 0; i < durable.entries.length; i++)
    LorebookUseManifestEntryInput(
      lorebookId: durable.entries[i].lorebookId,
      entryId: durable.entries[i].entryId,
      entryOrder: i,
      evidenceJson: jsonEncode(durable.entries[i].toJson()),
    ),
];

LorebookUseManifestInput _input(ExactLorebookManifest durable) =>
    LorebookUseManifestInput(
      manifestJson: durable.canonicalJson,
      manifestHash: durable.canonicalHash,
      manifestSchemaVersion: 1,
      finalPromptHash: durable.providerMessagesHash,
      presetSnapshotHash: durable.promptProvenance.presetSnapshotHash,
    );

/// Writes through the storage directly: `enabled: false` leaves logical rows,
/// exactly as every manifest was stored before snapshots existed.
Future<void> _write(
  LorebookManifestStorage storage,
  ExactLorebookManifest durable,
  String message, {
  String session = 'session',
  String? manifestJson,
}) => storage.insertManifest(
  sessionId: session,
  messageId: message,
  swipeId: 0,
  agentSwipeId: 0,
  manifestJson: manifestJson ?? durable.canonicalJson,
  manifestHash: durable.canonicalHash,
  manifestSchemaVersion: 1,
  finalPromptHash: durable.providerMessagesHash,
  presetSnapshotHash: durable.promptProvenance.presetSnapshotHash,
  createdAt: 10,
  entries: [
    for (final entry in _entries(durable))
      (
        lorebookId: entry.lorebookId,
        entryId: entry.entryId,
        entryOrder: entry.entryOrder,
        evidenceJson: entry.evidenceJson,
      ),
  ],
);

Future<void> _appendRun(AppDatabase db) async {
  final appended = await LedgerReconciliationRunRepo(
    db,
  ).append(
    LedgerReconciliationRun(
      id: 'run-1',
      sessionId: 'session',
      ordinal: 1,
      anchors: [
        ReconciliationAnchor(
          messageId: 'opening-assistant',
          swipeId: 0,
          agentSwipeId: 0,
          role: 'assistant',
          contentHash: computeHash(_opening),
        ),
      ],
      acceptedManifestRefs: const [],
      effectiveCanonStamp: 'stamp-1',
      effectiveCanonRevision: 1,
      effectiveCanonHash: 'canon-1',
      canonicalResult: const {'facts': ['result-1']},
      predecessorChainHash: '',
      contractVersion: 1,
      opsApplied: const [],
      createdAt: 1,
    ),
  );
  expect(appended, isA<ReconciliationRunAppended>());
}

void main() {
  late AppDatabase db;
  late LorebookManifestStorage storage;
  late LorebookUseManifestRepo repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    storage = LorebookManifestStorage(db);
    repo = LorebookUseManifestRepo(db);
  });
  tearDown(() => db.close());

  Future<int> snapshots() async => (await db
          .customSelect('SELECT count(*) AS n FROM lorebook_entry_snapshots')
          .getSingle())
      .read<int>('n');

  Future<int> payloadBytes(String table, String column) async => (await db
          .customSelect(
            'SELECT coalesce(sum(length($column)), 0) AS n '
            'FROM $table',
          )
          .getSingle())
      .read<int>('n');

  Future<int> storedBytes() async =>
      await payloadBytes('lorebook_use_manifests', 'manifest_json') +
      await payloadBytes('lorebook_use_manifest_entries', 'evidence_json');

  /// Characters of one manifest and its evidence, as stored logically.
  int logicalBytes(ExactLorebookManifest durable) => durable.canonicalJson.length +
      _entries(durable).fold(0, (sum, entry) => sum + entry.evidenceJson.length);

  Future<void> expectLogical(
    ExactLorebookManifest durable,
    String message, {
    String session = 'session',
  }) async {
    final identity = _identity(message, session: session);
    final row = (await repo.manifestFor(identity))!;
    final evidence = await repo.getEvidence(identity);
    expect(await storage.logicalManifestJson(row), durable.canonicalJson);
    expect(await storage.logicalEvidence(evidence), [
      for (final entry in _entries(durable)) entry.evidenceJson,
    ]);
  }

  test('new manifests are compact, share snapshots and read back exactly',
      () async {
    final first = _durable('first');
    final second = _durable('second');
    final shared = _durable('shared');
    for (final (message, durable) in [
      ('m0', first),
      ('m1', first),
      ('m2', second),
      ('m3', shared),
    ]) {
      await repo.insertGenerationManifest(
        identity: _identity(message),
        manifest: _input(durable),
        createdAt: 10,
        entries: _entries(durable),
      );
    }

    for (final message in ['m0', 'm1', 'm2', 'm3']) {
      final row = (await repo.manifestFor(_identity(message)))!;
      expect(_Codec.namesSnapshot(row.manifestJson), isTrue, reason: message);
      for (final entry in await repo.getEvidence(_identity(message))) {
        expect(_Codec.evidenceReference(entry.evidenceJson), isNotNull);
      }
    }
    // Nine distinct heavy entries; the two identical manifests share theirs.
    expect(await snapshots(), 9);
    await expectLogical(first, 'm0');
    await expectLogical(first, 'm1');
    await expectLogical(second, 'm2');
    await expectLogical(shared, 'm3');

    final stored = await storedBytes() +
        await payloadBytes('lorebook_entry_snapshots', 'heavy_json');
    final logical =
        2 * logicalBytes(first) + logicalBytes(second) + logicalBytes(shared);
    expect(stored, lessThan(logical ~/ 2));

    // The runner finds logical manifests through the index, not the payloads.
    final plan = await db
        .customSelect(
          'EXPLAIN QUERY PLAN SELECT rowid FROM lorebook_use_manifests '
          "WHERE rowid > 0 AND instr(manifest_json, '$_marker') = 0 "
          'ORDER BY rowid LIMIT 16',
        )
        .get();
    expect(
      plan.map((row) => row.data.values.join(' ')),
      contains(contains('idx_lorebook_use_manifest_stored')),
    );
    final settled = await storage.compactStored(yieldFor: _zero);
    expect(settled.compacted, 0);
  });

  test('replays and conflicts are decided on the logical rows', () async {
    final durable = _durable('replay');
    await repo.insertGenerationManifest(
      identity: _identity('m0'),
      manifest: _input(durable),
      createdAt: 10,
      entries: _entries(durable),
    );
    await repo.insertGenerationManifest(
      identity: _identity('m0'),
      manifest: _input(durable),
      createdAt: 10,
      entries: _entries(durable),
    );
    await expectLater(
      repo.insertGenerationManifest(
        identity: _identity('m0'),
        manifest: _input(durable),
        createdAt: 11,
        entries: _entries(durable),
      ),
      throwsA(isA<LorebookUseManifestIntegrityConflict>()),
    );
    final other = _durable('other');
    await expectLater(
      repo.insertGenerationManifest(
        identity: _identity('m0'),
        manifest: _input(other),
        createdAt: 10,
        entries: _entries(other),
      ),
      throwsA(isA<LorebookUseManifestIntegrityConflict>()),
    );
    expect(await repo.getEvidence(_identity('m0')), hasLength(3));
  });

  test('compacts stored logical rows, resumes and stays idempotent', () async {
    final durables = [for (var i = 0; i < 3; i++) _durable('stored-$i')];
    final logical = LorebookManifestStorage(db, enabled: false);
    for (var i = 0; i < durables.length; i++) {
      await _write(logical, durables[i], 'm$i');
    }
    for (var i = 0; i < durables.length; i++) {
      final row = (await repo.manifestFor(_identity('m$i')))!;
      expect(row.manifestJson, durables[i].canonicalJson);
    }
    expect(await snapshots(), 0);
    final before = await storedBytes();
    expect(before, durables.fold(0, (sum, item) => sum + logicalBytes(item)));

    var pause = false;
    final first = await storage.compactStored(
      yieldFor: _zero,
      onProgress: (_) => pause = true,
      shouldPause: () => pause,
    );
    expect(first.compacted, 1);
    expect(first.paused, isTrue);
    expect(first.failed, 0);
    for (var i = 0; i < durables.length; i++) {
      await expectLogical(durables[i], 'm$i');
    }

    final second = await storage.compactStored(yieldFor: _zero);
    expect(second.compacted, 2);
    expect(second.paused, isFalse);
    expect(second.failed, 0);
    // Three distinct manifests: each heavy part is now stored once, not in
    // the manifest and again in its evidence row.
    expect(second.payloadBytesAfter, lessThan(second.payloadBytesBefore * 3 ~/ 4));
    final after = await storedBytes() +
        await payloadBytes('lorebook_entry_snapshots', 'heavy_json');
    expect(after, lessThan(before * 3 ~/ 4));
    final again = await storage.compactStored(yieldFor: _zero);
    expect(again.compacted, 0);
    expect(await snapshots(), 9);
    for (var i = 0; i < durables.length; i++) {
      await expectLogical(durables[i], 'm$i');
    }
  });

  test('compaction does not change what a session publishes', () async {
    await db.customStatement(
      'INSERT INTO chat_sessions (session_id, character_id, session_index, '
      'messages_json) VALUES (?, ?, 0, ?)',
      ['session', 'character', jsonEncode(_messages)],
    );
    await _appendRun(db);
    final durable = _durable('sync');
    await _write(LorebookManifestStorage(db, enabled: false), durable, 'm0');
    final store = ReconciliationStateSyncStore(db);
    final index = ReconciliationManifestIndex(db);

    Future<Map<String, List<Map<String, dynamic>>>> sections() async =>
        (await store.withExportSnapshot('session', (source) async {
          return {
            'manifests': await source
                .readSection(ReconciliationSection.manifests)
                .toList(),
            'entries': await source
                .readSection(ReconciliationSection.manifestEntries)
                .toList(),
          };
        }))!;

    final exported = await sections();
    final hash = (await store.fingerprintBySessionId('session'))!.hash;
    final before = await index.refresh();
    expect(before.hashes['session'], hash);

    final result = await storage.compactStored(yieldFor: _zero);
    expect(result.compacted, 1);

    // The rewrite marks the session dirty; what it publishes is unchanged.
    expect(await sections(), exported);
    final after = await index.refresh();
    expect(after.hashes['session'], hash);
    expect((await store.fingerprintBySessionId('session'))!.hash, hash);
    final again = await index.refresh();
    expect(again.recomputed, isEmpty);
  });

  test('refuses a missing, corrupt or mis-hashed snapshot', () async {
    final durable = _durable('tamper');
    await _write(storage, durable, 'm0');
    final row = (await repo.manifestFor(_identity('m0')))!;
    final evidence = await repo.getEvidence(_identity('m0'));

    await db.customStatement('DELETE FROM lorebook_entry_snapshots');
    await expectLater(
      storage.logicalManifestJson(row),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      storage.logicalEvidence(evidence),
      throwsA(isA<FormatException>()),
    );

    await _write(storage, durable, 'm1');
    final corrupt = (await repo.manifestFor(_identity('m1')))!;
    await db.customStatement(
      'UPDATE lorebook_entry_snapshots '
      "SET heavy_json = '{\"rawContent\":\"replaced\",\"renderedContent\":\"replaced\",\"entry\":{}}'",
    );
    await expectLater(
      storage.logicalManifestJson(corrupt),
      throwsA(isA<FormatException>()),
    );

    // A stored manifest is bound to its hash by the immutable-row trigger.
    await expectLater(
      db.customStatement(
        "UPDATE lorebook_use_manifests SET manifest_hash = 'forged' "
        "WHERE message_id = 'm1'",
      ),
      throwsA(anything),
    );
  });

  test('only the compaction rewrite passes the immutable-row trigger', () async {
    final durable = _durable('trigger');
    await _write(LorebookManifestStorage(db, enabled: false), durable, 'logical');
    await _write(storage, durable, 'compact');
    final stored = (await repo.manifestFor(_identity('compact')))!;

    Future<void> refuses(String sql) => expectLater(
      db.customStatement(sql),
      throwsA(anything),
    );

    // Identity, hash and timestamp columns never change, in either form.
    for (final message in ['logical', 'compact']) {
      await refuses(
        "UPDATE lorebook_use_manifests SET created_at = created_at + 1 "
        "WHERE message_id = '$message'",
      );
      await refuses(
        "UPDATE lorebook_use_manifests SET manifest_hash = 'x' "
        "WHERE message_id = '$message'",
      );
      await refuses(
        "UPDATE lorebook_use_manifest_entries SET lorebook_id = 'other' "
        "WHERE message_id = '$message'",
      );
      await refuses(
        "UPDATE lorebook_use_manifest_entries SET evidence_json = '{}' "
        "WHERE message_id = '$message'",
      );
    }
    // A compact row is final.
    await refuses(
      "UPDATE lorebook_use_manifests SET manifest_json = "
      "'${stored.manifestJson.replaceAll("'", "''")}' "
      "WHERE message_id = 'compact'",
    );
    // The trigger admits any rewrite towards a reference: it cannot read
    // JSON. A forged one is refused where the row is read, by the hash the
    // trigger made it keep.
    await db.customStatement(
      "UPDATE lorebook_use_manifests SET manifest_json = "
      "'{\"entries\":[{\"snapshot\":\"forged\"}]}' "
      "WHERE message_id = 'logical'",
    );
    final forged = (await repo.manifestFor(_identity('logical')))!;
    await expectLater(
      storage.logicalManifestJson(forged),
      throwsA(isA<FormatException>()),
    );
    await expectLogical(durable, 'compact');
  });

  test('the last deleted entry releases its snapshot', () async {
    final durable = _durable('release');
    await _write(storage, durable, 'm0');
    await _write(storage, durable, 'm1');
    expect(await snapshots(), 3);

    await repo.deleteByVariation(
      sessionId: 'session',
      messageId: 'm0',
      swipeId: 0,
      agentSwipeId: 0,
    );
    expect(await snapshots(), 3);
    await expectLogical(durable, 'm1');

    // Any delete path, including raw SQL, releases the reference.
    await db.customStatement(
      "DELETE FROM lorebook_use_manifest_entries "
      "WHERE message_id = 'm1' AND entry_order = 1",
    );
    expect(await snapshots(), 2);

    await db.customStatement(
      'DELETE FROM lorebook_entry_snapshots WHERE 1 = 1',
    );
    expect(await snapshots(), 0);
    await _write(storage, durable, 'm2');
    expect(await snapshots(), 3);
    await repo.deleteBySessionId('session');
    expect(await snapshots(), 0);
  });

  test('a branch copy shares snapshots and compares logically', () async {
    final durable = _durable('branch');
    await repo.insertGenerationManifest(
      identity: _identity('m0'),
      manifest: _input(durable),
      createdAt: 10,
      entries: _entries(durable),
    );
    Future<void> copy() => repo.copyForSessionBranch(
      fromSessionId: 'session',
      toSessionId: 'branch',
      coordinates: const {('m0', 0, 0)},
      acceptanceIdMap: const {},
    );

    await copy();
    final branch = (await repo.manifestFor(_identity('m0', session: 'branch')))!;
    expect(_Codec.namesSnapshot(branch.manifestJson), isTrue);
    expect(await storage.logicalManifestJson(branch), durable.canonicalJson);
    expect(
      await storage.logicalEvidence(
        await repo.getEvidence(_identity('m0', session: 'branch')),
      ),
      [for (final entry in _entries(durable)) entry.evidenceJson],
    );
    expect(await snapshots(), 3);

    // The same copy again is a replay, not a conflict.
    await copy();
    expect(await snapshots(), 3);

    // The branch keeps the shared snapshots alive after the source is gone.
    await repo.deleteBySessionId('session');
    expect(await snapshots(), 3);
    expect(
      await storage.logicalManifestJson(
        (await repo.manifestFor(_identity('m0', session: 'branch')))!,
      ),
      durable.canonicalJson,
    );
    await repo.deleteBySessionId('branch');
    expect(await snapshots(), 0);
  });

  test('text that resembles the reference is ordinary content', () async {
    // Inside a JSON string every quote is escaped, so the prefilter cannot
    // mistake entry text for a structural reference.
    final durable = _durable('marker', text: '$_marker is only text');
    await _write(storage, durable, 'm0');
    expect(await snapshots(), 3);
    await expectLogical(durable, 'm0');
    final settled = await storage.compactStored(yieldFor: _zero);
    expect(settled.compacted, 0);
  });

  test('a stored manifest that already names a snapshot is left alone', () async {
    final durable = _durable('marked');
    final compact =
        _Codec.compactManifest(durable.canonicalJson, durable.canonicalHash)!;
    // Nothing is gained twice, and a reference is never nested in another.
    expect(_Codec.compactManifest(compact.json, durable.canonicalHash), isNull);
    await _write(storage, durable, 'm0', manifestJson: compact.json);
    expect(
      (await repo.manifestFor(_identity('m0')))?.manifestJson,
      compact.json,
    );
    final result = await storage.compactStored(yieldFor: _zero);
    expect(result.compacted, 0);
    expect(result.skipped, 0);
    expect(result.failed, 0);
    await expectLogical(durable, 'm0');
  });

  test('compact rows stay readable when new rows are logical again', () async {
    final durable = _durable('off');
    await _write(storage, durable, 'compact');
    final off = LorebookManifestStorage(db, enabled: false);
    await _write(off, durable, 'logical');
    await expectLogical(durable, 'compact');
    await expectLogical(durable, 'logical');
    expect(await snapshots(), 3);
  });

  test('a v147 database gains the snapshot table, index and triggers', () async {
    final file = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      'glaze_v148_${DateTime.now().microsecondsSinceEpoch}.db',
    );
    addTearDown(() async {
      if (await file.exists()) await file.delete();
    });
    final seeded = AppDatabase.forTesting(
      NativeDatabase.createInBackground(file),
    );
    await seeded.customSelect('SELECT 1').get();
    final durable = _durable('upgrade');
    await _write(LorebookManifestStorage(seeded, enabled: false), durable, 'm0');
    for (final object in [
      'DROP TRIGGER IF EXISTS lorebook_entry_snapshot_release',
      'DROP INDEX IF EXISTS idx_lorebook_use_manifest_stored',
      'DROP INDEX IF EXISTS idx_lorebook_use_manifest_entry_snapshot',
      'DROP TABLE lorebook_entry_snapshots',
      'PRAGMA user_version = 147',
    ]) {
      await seeded.customStatement(object);
    }
    await seeded.close();

    final upgraded = AppDatabase.forTesting(
      NativeDatabase.createInBackground(file),
    );
    addTearDown(upgraded.close);
    await upgraded.customSelect('SELECT 1').get();

    expect(
      (await upgraded.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version'),
      148,
    );
    expect(
      await upgraded.customSelect(
        "PRAGMA table_info('lorebook_entry_snapshots')",
      ).get(),
      isNotEmpty,
    );
    final objects = (await upgraded
            .customSelect(
              "SELECT name FROM sqlite_master "
              "WHERE type IN ('index', 'trigger')",
            )
            .get())
        .map((row) => row.read<String>('name'));
    expect(objects, containsAll([
      'idx_lorebook_use_manifest_stored',
      'idx_lorebook_use_manifest_entry_snapshot',
      'lorebook_entry_snapshot_release',
      'lorebook_use_manifests_no_update',
      'lorebook_use_manifest_entries_no_update',
    ]));

    // Existing rows are not rewritten by the upgrade: the pass compacts them.
    final storage = LorebookManifestStorage(upgraded);
    final result = await storage.compactStored(yieldFor: _zero);
    expect(result.compacted, 1);
    expect(result.failed, 0);
    expect(
      await storage.logicalManifestJson(
        await upgraded.select(upgraded.lorebookUseManifests).getSingle(),
      ),
      durable.canonicalJson,
    );
  });
}
