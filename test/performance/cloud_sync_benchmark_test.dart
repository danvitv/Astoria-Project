import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:drift/drift.dart'
    show BatchedStatements, QueryExecutor, QueryInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_sync_repo.dart';
import 'package:glaze_flutter/core/db/repositories/rewrite_job_history_sync_repo.dart';
import 'package:glaze_flutter/core/db/repositories/sync_session_consistency_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/state/character_folder_provider.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/ext_blocks_sync_stores.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/reconciliation_manifest_index.dart';
import 'package:glaze_flutter/features/cloud_sync/cloud_adapter.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_engine.dart';
import 'package:glaze_flutter/features/cloud_sync/sync_models.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../sync_lifecycle_test.dart' as fixture;

const _enabled = bool.fromEnvironment('SYNC_SYNTHETIC_PERF');
const _pageSize = 100; // Google Drive adapter page size.
const _latency = Duration(milliseconds: 40);
const _manifestPathType = 'manifest';
const _startTime = 1700000000;
const _history = 16;

/// Real engine/builder and a fake cloud, with no OAuth or network calls.
/// Run with flutter test --no-pub --dart-define=SYNC_SYNTHETIC_PERF=true
/// test/performance/cloud_sync_benchmark_test.dart --reporter expanded
/// Set ASTORIA_SYNC_BENCH_SNAPSHOT to a disposable SQLite backup to use real
/// repositories instead of in-memory stores. The benchmark modifies the backup.
void main() {
  final snapshot = Platform.environment['ASTORIA_SYNC_BENCH_SNAPSHOT'];
  if (snapshot != null) {
    test(
      'push and pull against disposable SQLite snapshot',
      () async {
        await _benchmarkSnapshot(snapshot);
      },
      skip: !_enabled,
      timeout: const Timeout(Duration(minutes: 8)),
    );
    return;
  }
  for (final count in [100, 1000, 5000]) {
    test(
      'synthetic two-way sync: $count chats',
      () async {
        SharedPreferences.setMockInitialValues({});
        final cloud = _PagedCloud();
        final world = fixture.SyncWorld(cloudAdapter: cloud);
        await world.characters.put(fixture.makeChar('char1'));
        for (var i = 0; i < count; i++) {
          final chat = fixture.makeChat('chat$i', index: i);
          world.chats.data[chat.id] = chat.copyWith(
            updatedAt: _startTime,
            messages: List.generate(_history, _message),
          );
        }

        Future<void> sync() async {
          await world.engine.pushEntities(onProgress: (_) {});
          await world.engine.pullEntities(
            onProgress: (_) {},
            onConflict: (conflict) =>
                fail('Unexpected conflict: ${conflict.key}'),
          );
        }

        await sync(); // Seed and warm up outside the measurement.
        final manifestPath = cloudPath(_manifestPathType, _manifestPathType);
        var messageIndex = _history;
        for (final mode in _Mode.values) {
          for (final changed in [false, true]) {
            final samples = <Map<String, int>>[];
            for (var trial = 0; trial < 3; trial++) {
              final chat = world.chats.data['chat0']!;
              if (changed) {
                world.chats.data[chat.id] = chat.copyWith(
                  updatedAt: _startTime + messageIndex,
                  messages: [...chat.messages, _message(messageIndex++)],
                );
              }
              var buildUs = 0;
              var builds = 0;
              world.manifestProvider.onBuildMeasured = (elapsed) {
                buildUs += elapsed.inMicroseconds;
                builds++;
              };
              final run = _Run(mode);
              cloud.run = run;
              await sync();
              run.clock.stop();
              cloud.run = null;

              // Byte counters track adapter bodies, not HTTP overhead or listings.
              final payloadWrites = run.uploads.keys.where(
                (path) => path != manifestPath,
              );
              expect(
                payloadWrites,
                changed ? [cloudPath('chat', chat.id)] : <String>[],
              );
              expect(run.downloads.keys, everyElement(manifestPath));
              final sent = run.uploads.values.fold(0, (a, b) => a + b);
              final received = run.downloads.values.fold(0, (a, b) => a + b);
              samples.add({
                'total_us': run.clock.elapsedMicroseconds,
                'build_us': buildUs,
                'builds': builds,
                'listing_us': run.listingEndUs - (run.listingStartUs ?? 0),
                'listed_folders': run.folders,
                'list_pages': run.pages,
                'listed_files': run.files,
                'sent_b': sent,
                'received_b': received,
                'sent_payload_b': sent - (run.uploads[manifestPath] ?? 0),
              });
            }
            final medians = {
              for (final key in samples.first.keys)
                key: (samples.map((sample) => sample[key]!).toList()
                  ..sort())[1],
            };
            stdout.writeln(
              'SYNC PERF $count ${mode.name} changed=$changed $medians',
            );
          }
        }
      },
      skip: !_enabled,
      timeout: const Timeout(Duration(minutes: 2)),
    );
  }
}

Future<void> _benchmarkSnapshot(String path) async {
  SharedPreferences.setMockInitialValues({});
  final file = File(path);
  if (file.uri.pathSegments.last != 'snapshot.db' || !file.existsSync()) {
    fail('Provide an existing disposable SQLite backup named snapshot.db.');
  }
  final marker = await File('${file.path}.image-stub').writeAsString('stub');
  final db = AppDatabase.forTesting(NativeDatabase.createInBackground(file));
  final ref = ProviderContainer(
    overrides: [appDbProvider.overrideWithValue(db)],
  );
  addTearDown(() async {
    ref.dispose();
    await db.close();
    await marker.delete();
  });
  final chats = ref.read(chatRepoProvider);
  final characters = ref.read(characterRepoProvider);
  final personas = ref.read(personaRepoProvider);
  final presets = ref.read(presetRepoProvider);
  final memoryBooks = ref.read(memoryBookRepoProvider);
  final lorebooks = ref.read(lorebookRepoProvider);
  final studio = ref.read(studioConfigRepoProvider);
  final studioPresets = ref.read(studioPresetRepoProvider);
  final extensions = ExtensionPresetSyncStore(
    ref.read(extensionPresetsRepoProvider),
  );
  final extensionSettings = ExtensionsSettingsSyncStore();
  final info = InfoBlockSyncStore(ref.read(infoBlocksRepoProvider));
  final snapshots = TrackerSnapshotSyncStore(
    ref.read(trackerSnapshotRepoProvider),
  );
  final trackers = TrackerValueSyncStore(ref.read(trackerRepoProvider));
  final summaries = ChatSummarySyncStore(ref.read(summaryRepoProvider));
  final folders = CharacterFolderSyncStore(
    ref.read(characterFolderRepoProvider),
  );
  final graph = MemoryGraphSyncStore(db);
  final knowledge = CharacterKnowledgeSyncStore(db);
  final overlays = SessionLorebookOverlaySyncStore(db);
  final journal = ReconciliationStateSyncStore(db);
  final history = RewriteJobHistorySyncRepo(db);
  final registry = MemoryEventRegistrySyncRepo(db);
  final api =
      fixture.FakeApiConfigStore(); // No vault or credentials in this run.
  final themes = fixture.FakeThemePresetStore();
  final images = _SnapshotImages(marker.path);
  final cloud = _PagedCloud();
  final phaseTimes = <String, String>{};
  ReconciliationManifestIndex? activeIndex;
  final manifest = fixture.InMemoryManifestProvider(
    characterRepo: characters,
    chatRepo: chats,
    personaRepo: personas,
    presetRepo: presets,
    apiRepo: api,
    memoryBookRepo: memoryBooks,
    lorebookRepo: lorebooks,
    themePresetRepo: themes,
    extensionPresetRepo: extensions,
    extensionsSettingsStore: extensionSettings,
    infoBlockStore: info,
    trackerSnapshotStore: snapshots,
    trackerValueStore: trackers,
    studioConfigStore: studio,
    studioPresetStore: studioPresets,
    chatSummaryStore: summaries,
    characterFolderStore: folders,
    memoryGraphStore: graph,
    characterKnowledgeStore: knowledge,
    sessionLorebookOverlayStore: overlays,
    reconciliationStateStore: journal,
    rewriteJobHistoryStore: history,
    memoryEventRegistryStore: registry,
    imageStore: images,
    onPhaseMeasured: (phase, elapsed) =>
        phaseTimes[phase.name] = _seconds(elapsed),
    readReconciliationIndex: () async => activeIndex?.readHashes(),
  );
  final engine = SyncEngine(
    cloud,
    manifest,
    characters,
    chats,
    personas,
    presets,
    api,
    memoryBooks,
    lorebooks,
    ref.read(embeddingRepoProvider),
    images,
    themes,
    extensions,
    extensionSettings,
    info,
    snapshots,
    trackers,
    studio,
    studioPresets,
    summaries,
    folders,
    graph,
    knowledge,
    ref.read(sessionDeletionRepoProvider),
    ref.read(characterDeletionRepoProvider),
    (_) async {},
    journal,
    overlays,
    SyncSessionConsistencyRepo(db).reconcile,
    300,
    Duration.zero,
    history,
    null,
    null,
    registry,
  );
  final manifestPath = cloudPath('manifest', 'manifest');
  final seedWatch = Stopwatch()..start();
  final sql = _ManifestSqlProbe();
  final seed = (await db.runWithInterceptor(
    () => manifest.buildLocalManifest(),
    interceptor: sql,
  )).copyWith(lastSync: DateTime.now().millisecondsSinceEpoch);
  stdout.writeln(
    'SNAPSHOT seed_s=${_seconds(seedWatch.elapsed)} entries=${seed.entries.length} chats=${seed.entries.values.where((e) => e.type == 'chat').length} phases_s=$phaseTimes sql_count=${sql.counts} sql_wait_s=${sql.elapsed.map((key, value) => MapEntry(key, _seconds(value)))}',
  );
  if (Platform.environment['ASTORIA_SYNC_BENCH_SHADOW_INDEX'] == '1') {
    final shadow = ReconciliationManifestIndex.forDatabase(db);
    final expected = {
      for (final entry in seed.entries.values)
        if (entry.type == 'reconciliation_state' && !entry.deleted)
          entry.id: entry.hash,
    };
    final watch = Stopwatch()..start();
    final cold = await shadow.readHashes();
    final coldElapsed = watch.elapsed;
    expect(cold, expected);
    final warmSql = _ManifestSqlProbe();
    watch.reset();
    final warm = await db.runWithInterceptor(
      shadow.readHashes,
      interceptor: warmSql,
    );
    watch.stop();
    expect(warm, expected);
    expect(warmSql.counts.keys, unorderedEquals(['other_select']));
    stdout.writeln(
      'SHADOW sessions=${expected.length} cold_s=${_seconds(coldElapsed)} warm_s=${_seconds(watch.elapsed)} warm_sql=${warmSql.counts}',
    );
    final reopened = AppDatabase.forTesting(
      NativeDatabase.createInBackground(file),
    );
    try {
      final reopenedSql = _ManifestSqlProbe();
      final reopenedWatch = Stopwatch()..start();
      final hashes = await reopened.runWithInterceptor(
        ReconciliationManifestIndex.forDatabase(reopened).readHashes,
        interceptor: reopenedSql,
      );
      reopenedWatch.stop();
      expect(hashes, expected);
      expect(reopenedSql.counts.keys, unorderedEquals(['other_select']));
      stdout.writeln(
        'REOPENED INDEX total_s=${_seconds(reopenedWatch.elapsed)} sql=${reopenedSql.counts}',
      );
    } finally {
      await reopened.close();
    }
    activeIndex = shadow;
    await manifest.writeLocalManifest(seed);
    final builderSql = _ManifestSqlProbe();
    watch
      ..reset()
      ..start();
    final indexed = await db.runWithInterceptor(
      () => manifest.buildLocalManifest(),
      interceptor: builderSql,
    );
    watch.stop();
    expect(
      indexed.entries.map((key, entry) => MapEntry(key, entry.toJson())),
      seed.entries.map((key, entry) => MapEntry(key, entry.toJson())),
    );
    expect(indexed.acceptedLocalHashes, seed.acceptedLocalHashes);
    expect(
      indexed.trackerSnapshotRestoreHashes,
      seed.trackerSnapshotRestoreHashes,
    );
    expect(
      builderSql.counts.keys.toSet().intersection({
        'paged_select',
        'effects',
        'paged_stage',
      }),
      isEmpty,
    );
    stdout.writeln(
      'INDEXED MANIFEST total_s=${_seconds(watch.elapsed)} entries=${indexed.entries.length} phases_s=$phaseTimes',
    );
  }
  if (activeIndex == null &&
      Platform.environment['ASTORIA_SYNC_BENCH_BUILD_ONLY'] == '1') {
    return;
  }
  await manifest.writeLocalManifest(seed);
  for (final entry in seed.entries.values.where((entry) => !entry.deleted)) {
    cloud.files[entry.path] =
        ''; // Existence only: do not export private payloads.
  }
  cloud.files[manifestPath] = jsonEncode(seed.toJson(includeLocalState: false));

  Future<void> measure(String label, {required bool push}) async {
    final run = _Run(_Mode.paged);
    cloud.run = run;
    final builds = <String>[];
    final phases = <String, String>{};
    manifest.onBuildMeasured = (elapsed) => builds.add(_seconds(elapsed));
    void progress(SyncProgress progress) {
      final message = progress.message;
      if (message == null) return;
      // Never print progress arguments containing real entity IDs or names.
      final phase = message.split(':').first.split(' ').take(2).join(' ');
      if (phase.startsWith('Pushing ') ||
          phase.startsWith('Pulling ') ||
          phase.startsWith('Pushed ') ||
          phase.startsWith('Pulled ') ||
          phase.startsWith('Deleting ') ||
          phase.startsWith('Deleted ')) {
        phases.putIfAbsent(
          phase.split(' ').first,
          () => _seconds(run.clock.elapsed),
        );
      } else if (const [
        'Building sync',
        'Checking cloud',
        'Publishing sync',
        'Nothing to',
        'Rebuilding local',
        'Verifying sync',
        'Finalizing sync',
        'Downloading cloud',
        'Preparing local',
        'Applying pulled',
      ].contains(phase)) {
        phases.putIfAbsent(phase, () => _seconds(run.clock.elapsed));
      }
    }

    if (push) {
      await engine.pushEntities(onProgress: progress, includeApiKeys: false);
    } else {
      await engine.pullEntities(
        onProgress: progress,
        onConflict: (_) => fail('Unexpected benchmark conflict'),
      );
    }
    run.clock.stop();
    cloud.run = null;
    final payloadWrites = run.uploads.keys
        .where((key) => key != manifestPath)
        .length;
    final payloadReads = run.downloads.keys
        .where((key) => key != manifestPath)
        .length;
    if (label.startsWith('unchanged_')) {
      expect(payloadWrites, 0);
      expect(payloadReads, 0);
    }
    stdout.writeln(
      'SNAPSHOT $label total_s=${_seconds(run.clock.elapsed)} builds_s=$builds list_pages=${run.pages} list_files=${run.files} list_s=${_seconds(Duration(microseconds: run.listingEndUs - (run.listingStartUs ?? 0)))} payload_writes=$payloadWrites payload_reads=$payloadReads manifest_b=${cloud.files[manifestPath]!.length} phase_starts_s=$phases',
    );
  }

  await measure('unchanged_push', push: true);
  await measure('unchanged_pull', push: false);
  final baseline = await manifest.readLocalManifest();
  final testChat = fixture
      .makeChat(
        'synthetic-sync-benchmark-${DateTime.now().microsecondsSinceEpoch}',
        charId: seed.entries.values
            .firstWhere((entry) => entry.type == 'character')
            .id,
        index: 1000000,
      )
      .copyWith(updatedAt: _startTime, messages: [_message(0)]);
  await chats.put(testChat);
  await measure('one_synthetic_chat_push', push: true);
  await chats.delete(testChat.id);
  await manifest.writeLocalManifest(baseline);
  await measure('one_synthetic_chat_pull', push: false);
  expect(
    (await chats.getById(testChat.id))?.messages.single.content,
    _message(0).content,
  );
}

String _seconds(Duration elapsed) =>
    (elapsed.inMicroseconds / 1000000).toStringAsFixed(3);

class _ManifestSqlProbe extends QueryInterceptor {
  final counts = <String, int>{};
  final elapsed = <String, Duration>{};

  Future<T> _measure<T>(String category, Future<T> Function() read) async {
    final watch = Stopwatch()..start();
    try {
      return await read();
    } finally {
      counts.update(category, (count) => count + 1, ifAbsent: () => 1);
      elapsed.update(
        category,
        (total) => total + watch.elapsed,
        ifAbsent: () => watch.elapsed,
      );
    }
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _measure(
    statement.contains('ledger_reconciliation_effects')
        ? 'effects'
        : statement.contains('__reconciliation_export_page_')
        ? 'paged_select'
        : 'other_select',
    () => super.runSelect(executor, statement, args),
  );

  @override
  Future<void> runCustom(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _measure(
    statement.contains('__reconciliation_export_page_')
        ? 'paged_stage'
        : 'other_custom',
    () => super.runCustom(executor, statement, args),
  );

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) => _measure('batch', () => super.runBatched(executor, statements));
}

class _SnapshotImages extends fixture.FakeImageStore {
  final String marker;

  _SnapshotImages(this.marker);

  @override
  String? absolutePath(String? relativePath) =>
      relativePath == null ? null : marker;
}

ChatMessage _message(int index) => ChatMessage(
  id: 'm$index',
  role: index.isEven ? 'user' : 'assistant',
  content: 'Synthetic message $index: ${'A quiet walk by the river. ' * 20}',
  timestamp: _startTime + index,
);

enum _Mode { local, paged, omitListing }

class _Run {
  final _Mode mode;
  final clock = Stopwatch()..start();
  final uploads = <String, int>{};
  final downloads = <String, int>{};
  int? listingStartUs;
  int listingEndUs = 0;
  int folders = 0;
  int pages = 0;
  int files = 0;

  _Run(this.mode);

  Future<void> wait() async {
    if (mode != _Mode.local) await Future<void>.delayed(_latency);
  }
}

class _PagedCloud extends fixture.FakeCloudAdapter {
  _Run? run;

  @override
  Future<List<CloudFileInfo>> listFolder(String path) async {
    final sample = run;
    // Healthy-fixture counterfactual only. Do not use this as a repair policy.
    if (sample?.mode == _Mode.omitListing) return [];
    if (sample != null) {
      sample.listingStartUs ??= sample.clock.elapsedMicroseconds;
      sample.folders++;
    }
    final children = <String, CloudFileInfo>{};
    for (final entry in files.keys.where(
      (entry) => entry.startsWith('$path/'),
    )) {
      final name = entry.substring(path.length + 1).split('/').first;
      final child = '$path/$name';
      children[child] = CloudFileInfo(
        path: child,
        name: name,
        isFolder: child != entry,
      );
    }
    if (sample != null) {
      final pages = max(1, (children.length + _pageSize - 1) ~/ _pageSize);
      sample.files += children.length;
      sample.pages += pages;
      for (var i = 0; i < pages; i++) {
        await sample.wait();
      }
      sample.listingEndUs = sample.clock.elapsedMicroseconds;
    }
    return children.values.toList();
  }

  @override
  Future<void> upload(String path, String data) async {
    final sample = run;
    await sample?.wait();
    await super.upload(path, data);
    sample?.uploads.update(
      path,
      (bytes) => bytes + utf8.encode(data).length,
      ifAbsent: () => utf8.encode(data).length,
    );
  }

  @override
  Future<String> download(String path) async {
    final sample = run;
    await sample?.wait();
    final data = await super.download(path);
    sample?.downloads.update(
      path,
      (bytes) => bytes + utf8.encode(data).length,
      ifAbsent: () => utf8.encode(data).length,
    );
    return data;
  }
}
