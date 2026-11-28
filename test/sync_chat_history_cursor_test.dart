import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/credentials/credential_vault.dart';
import 'package:glaze_flutter/core/credentials/secret_redactor.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/character_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/embedding_repo.dart';
import 'package:glaze_flutter/core/db/repositories/history_source_index_repo.dart';
import 'package:glaze_flutter/core/db/repositories/session_deletion_repo.dart';
import 'package:glaze_flutter/core/db/repositories/support_source_text_repo.dart';
import 'package:glaze_flutter/core/llm/embedding_service.dart';
import 'package:glaze_flutter/core/llm/message_recall_service.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/support/source_navigation.dart' as nav;
import 'package:glaze_flutter/core/support/support_payload_cipher.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_engine.dart';
import 'package:glaze_flutter/features/cloud_sync/sync_models.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'credentials/fake_credential_storage.dart';
import 'sync_lifecycle_test.dart' as fixtures;

const _chat = ChatSession(
  id: 'synthetic-history-chat',
  characterId: 'synthetic-history-character',
  sessionIndex: 0,
  updatedAt: 1700000000,
  messages: [
    ChatMessage(id: 'opening', role: 'user', content: 'Opening 🐈'),
    ChatMessage(
      id: 'reply',
      role: 'assistant',
      content: 'Selected reply',
      swipes: ['Unselected reply', 'Selected reply'],
      swipeId: 1,
    ),
    ChatMessage(id: 'tail', role: 'user', content: 'Tail stays unchanged'),
  ],
);
const _sourceKey = nav.SourceKey(
  nav.SourceDomain.game,
  'synthetic-history-chat',
);
const _bound = nav.WorkBound(pageSize: 1);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'sync preserves native history pages across legacy and row storage',
    () async {
      final scratch = Directory(
        Platform.environment['OPENCODE_TEST_SCRATCH'] ??
            Directory.systemTemp.path,
      );
      final dir = await scratch.createTemp('sync-chat-history-');
      addTearDown(() => dir.delete(recursive: true));
      final cloud = _RecordingCloud();
      AppDatabase openDevice(String file) {
        final db = AppDatabase.fixedNativeFile(File(p.join(dir.path, file)));
        addTearDown(db.close);
        return db;
      }

      final sender = _Device(openDevice('sender.db'), cloud);
      final receiver = _Device(openDevice('receiver.db'), cloud);
      await sender.characters.put(fixtures.makeChar(_chat.characterId));
      await sender.chats.put(_chat);
      expect(
        await sender.storage.status(_chat.id),
        ChatMessageMigrationStatus.legacy,
      );
      // Pre-existing row-backed owner forces pull to replace rows, not create a
      // new legacy session through the compatibility import path.
      expect(
        await receiver.chats.insertIfAbsent(
          _chat.copyWith(
            updatedAt: _chat.updatedAt - 1,
            messages: const [
              ChatMessage(id: 'old', role: 'user', content: 'Old'),
            ],
          ),
        ),
        isTrue,
      );
      expect(
        await receiver.storage.status(_chat.id),
        ChatMessageMigrationStatus.rows,
      );

      final original = await sender.history();
      await sender.push();
      final emptyPeer = _Device(openDevice('empty.db'), cloud);
      await emptyPeer.pull();
      // An arriving chat is created in message rows on every device, so it is
      // not sent through the storage migration the first time it is opened.
      expect(
        await emptyPeer.storage.status(_chat.id),
        ChatMessageMigrationStatus.rows,
      );
      expect(
        await emptyPeer.chats.getById(_chat.id),
        await sender.chats.getById(_chat.id),
      );
      await receiver.pull();
      expect(
        await receiver.storage.status(_chat.id),
        ChatMessageMigrationStatus.rows,
      );
      expect(
        await receiver.chats.getById(_chat.id),
        await sender.chats.getById(_chat.id),
      );

      final projection = await original.readAll();
      expect(projection.map((record) => (record.$1, record.$2, record.$4)), [
        ('opening', 0, 'Opening 🐈'),
        ('reply', 1, 'Selected reply'),
        ('tail', 2, 'Tail stays unchanged'),
      ]);
      expect(projection[1].$3, '1');
      // Derived vectors are device-local. Seed the equivalent rebuilt index
      // on the receiver, then prove it against the actual pulled SQLite rows.
      final embeddings = EmbeddingRepo(receiver.db);
      const evidence = 'assistant: Selected reply';
      await embeddings.putEmbeddingVector(
        entryId: 'selected-reply',
        sourceType: 'chat_message',
        sourceId: _chat.id,
        vectors: [
          [1, 0],
        ],
        textHash: computeHash(evidence),
        retrievalMetadata: {
          'messageIds': ['reply'],
          'chunks': [
            {'index': 0, 'text': evidence},
          ],
        },
      );
      final rowStore = ChatMessageStorageRepo(receiver.db);
      Future<MessageRecallResult> recall() async {
        final state = (await rowStore.stateFor(_chat.id))!;
        return MessageRecallService(embeddings, _FixedEmbedder()).recall(
          sessionId: _chat.id,
          currentText: 'What was the selected reply?',
          config: const EmbeddingConfig(endpoint: 'test'),
          readIndexedSources: (ids) async {
            final rows = await rowStore.readByIds(state, ids);
            return rows == null
                ? null
                : {for (final row in rows) row.message.id: row.message};
          },
          indexedSourcesCurrent: () async =>
              await rowStore.stateFor(_chat.id) == state,
        );
      }

      final recalled = (await recall()).matches.single;
      expect(recalled.messageIds, ['reply']);
      expect(recalled.text, contains('Selected reply'));
      final restored = await receiver.history();
      expect(await restored.readAll(), projection);
      final first = await restored.contents();
      expect(first.next, isNotNull);

      // An unchanged push/pull must not transfer or rewrite chat rows. The exact
      // same cursor (not one from a fresh observation) must still resume.
      final path = cloudPath('chat', _chat.id);
      final key = entryKey('chat', _chat.id);
      final manifestPath = cloudPath('manifest', 'manifest');
      SyncManifest remoteManifest(_RecordingCloud target) =>
          SyncManifest.fromJson(
            jsonDecode(target.files[manifestPath]!) as Map<String, dynamic>,
          );
      final rowCloud = _RecordingCloud();
      await _Device(receiver.db, rowCloud).push();
      expect(rowCloud.files[path], cloud.files[path]);
      expect(
        remoteManifest(rowCloud).entries[key]!.hash,
        remoteManifest(cloud).entries[key]!.hash,
      );
      cloud.uploads.clear();
      cloud.downloadCalls.clear();
      await sender.push();
      await receiver.pull();
      expect(cloud.uploads, isNot(contains(path)));
      expect(cloud.downloadCalls, isNot(contains(path)));
      final resumed = await restored.contents(first.next);
      expect(resumed.items.single.selection.range!.start.messageId, 'reply');

      // Edit the selected swipe at the first continuation without changing the
      // count, message identity, selected swipe index or tail.
      const editedBody = 'Edited selected reply';
      final edited = await sender.chats.mutateMessage(
        sessionId: _chat.id,
        messageId: 'reply',
        updatedAt: _chat.updatedAt + 1,
        mutate: (message) => message.copyWith(
          content: editedBody,
          swipes: ['Unselected reply', editedBody],
        ),
      );
      expect(edited, isNotNull);
      await sender.push();
      await receiver.pull();
      expect(
        await receiver.storage.status(_chat.id),
        ChatMessageMigrationStatus.rows,
      );
      expect(await receiver.chats.getById(_chat.id), edited);
      expect(
        (await recall()).matches,
        isEmpty,
        reason: 'stale vector cannot prove edited source text',
      );
      expect(
        (await receiver.db.historySourceIndex.observe(_chat.id))['status'],
        'incomplete',
      );
      await expectLater(restored.contents(first.next), throwsA(_changed));

      final fresh = await receiver.history();
      expect(await fresh.readAll(), [
        projection[0],
        ('reply', 1, '1', editedBody),
        projection[2],
      ]);

      // Exercise the reverse direction against a peer whose local chat never
      // migrated. The wire remains compatible after a real row-backed edit.
      const rowEdit = 'Edited on the row-backed peer';
      final rowEdited = await receiver.chats.mutateMessage(
        sessionId: _chat.id,
        messageId: 'reply',
        updatedAt: _chat.updatedAt + 2,
        mutate: (message) => message.copyWith(
          content: rowEdit,
          swipes: ['Unselected reply', rowEdit],
        ),
      );
      expect(rowEdited, isNotNull);
      await receiver.push();
      await sender.pull();
      expect(
        await sender.storage.status(_chat.id),
        ChatMessageMigrationStatus.legacy,
      );
      expect(await sender.chats.getById(_chat.id), rowEdited);
      expect(await (await sender.history()).readAll(), [
        projection[0],
        ('reply', 1, '1', rowEdit),
        projection[2],
      ]);

      final beforeDeleteHistory = await receiver.history();
      final beforeDelete = await beforeDeleteHistory.contents();
      expect(beforeDelete.next, isNotNull);

      // Ordinary outgoing chat deletions remove the entry from the manifest.
      // Inject an explicit incoming tombstone to exercise the pull cascade.
      final manifest = remoteManifest(cloud);
      final tombstone = manifest.entries[key]!.copyWith(
        deleted: true,
        hash: '',
        updatedAt: manifest.entries[key]!.updatedAt + 1000,
      );
      cloud.files[manifestPath] = jsonEncode(
        manifest
            .copyWith(entries: {...manifest.entries, key: tombstone})
            .toJson(includeLocalState: false),
      );
      cloud.files.remove(path);
      await receiver.pull();
      expect(await receiver.chats.getById(_chat.id), isNull);
      expect(await embeddings.getBySource('chat_message', _chat.id), isEmpty);
      expect(
        await receiver.db.select(receiver.db.chatMessageStorageRows).get(),
        isEmpty,
      );
      expect(
        await receiver.db.select(receiver.db.chatMessageRows).get(),
        isEmpty,
      );
      expect(
        (await receiver.manifest.readLocalManifest()).entries[key]?.deleted,
        isTrue,
      );
      await expectLater(
        beforeDeleteHistory.contents(beforeDelete.next),
        throwsA(_changed),
      );
      expect(await receiver.navigation().observe(_sourceKey, _bound), isNull);
    },
  );
}

class _FixedEmbedder extends EmbeddingService {
  @override
  Future<List<EmbeddingChunk>> getEmbeddingsWithChunks(
    List<String> texts,
    EmbeddingConfig config, {
    cancelToken,
    captureContext,
  }) async => [
    EmbeddingChunk(text: texts.single, vector: [1, 0]),
  ];
}

final _changed = isA<SupportSourceReadException>().having(
  (error) => error.failure,
  'failure',
  SupportSourceReadFailure.changed,
);

class _RecordingCloud extends fixtures.FakeCloudAdapter {
  final uploads = <String>[];

  @override
  Future<void> upload(String path, String data) {
    uploads.add(path);
    return super.upload(path, data);
  }
}

class _Device {
  _Device(this.db, this.cloud);

  final AppDatabase db;
  final _RecordingCloud cloud;
  late final chats = ChatRepo(db);
  late final characters = CharacterRepo(db);
  late final storage = ChatMessageMigrationRepo(db);
  final _ports = fixtures.SyncWorld();
  final _redactor = SecretRedactor();
  final _cipher = SupportPayloadCipher(
    vault: CredentialVault(
      storage: FakeCredentialStorage(),
      buildChannel: 'synthetic_sync_history',
    ),
  );

  late final manifest = fixtures.InMemoryManifestProvider(
    characterRepo: characters,
    chatRepo: chats,
    personaRepo: _ports.personas,
    presetRepo: _ports.presets,
    apiRepo: _ports.apiConfigs,
    memoryBookRepo: _ports.memoryBooks,
    lorebookRepo: _ports.lorebooks,
    themePresetRepo: _ports.uiThemes,
    studioConfigStore: _ports.studioConfigs,
    studioPresetStore: _ports.studioPresets,
  );
  late final _engine = SyncEngine(
    cloud,
    manifest,
    characters,
    chats,
    _ports.personas,
    _ports.presets,
    _ports.apiConfigs,
    _ports.memoryBooks,
    _ports.lorebooks,
    _ports.embeddings,
    _ports.images,
    _ports.uiThemes,
    fixtures.FakeExtensionPresetStore(),
    fixtures.FakeExtensionsSettingsStore(),
    fixtures.FakeInfoBlockStore(),
    fixtures.FakeTrackerSnapshotStore(),
    fixtures.FakeTrackerValueStore(),
    _ports.studioConfigs,
    _ports.studioPresets,
    null,
    null,
    null,
    null,
    SessionDeletionRepo(db),
    _ports.characterDeletions,
    (_) async {},
    null,
    null,
    null,
    0,
    Duration.zero,
  );

  Future<void> push() => _engine.pushEntities(onProgress: (_) {});
  Future<void> pull() => _engine.pullEntities(
    onProgress: (_) {},
    onConflict: (conflict) => fail('Unexpected conflict: ${conflict.key}'),
  );

  SupportSourceNavigationRepo navigation() => SupportSourceNavigationRepo(
    boundary: SupportSourceTextRepo(
      db: db,
      cipher: _cipher,
      currentRedactor: () => _redactor,
    ),
    isCurrent: () => true,
  );

  Future<_History> history() async {
    final built = await db.historySourceIndex.maintain(
      sessionId: _chat.id,
      isCurrent: () => true,
    );
    expect(built.state, HistoryIndexMaintenanceState.ready);
    final repository = navigation();
    final observation = await repository.observe(_sourceKey, _bound);
    expect(observation, isNotNull);
    final scope = repository.approvalScope(observation!);
    expect(scope, isNotNull);
    return _History(repository, observation, scope!);
  }
}

class _History {
  _History(this.repository, this.source, this.scope);

  final SupportSourceNavigationRepo repository;
  final nav.SourceObservation source;
  final nav.FrozenScope scope;

  Future<nav.Page<nav.SectionDescriptor>> contents([Object? cursor]) =>
      repository.contents(source, scope, null, cursor, _bound);

  Future<List<(String, int, String?, Object?)>> readAll() async {
    final records = <(String, int, String?, Object?)>[];
    Object? cursor;
    for (var i = 0; i < _chat.messages.length; i++) {
      final page = await contents(cursor);
      final selection = page.items.single.selection;
      expect(page.complete, i == _chat.messages.length - 1);
      expect(page.next, page.complete ? isNull : isNotNull);
      final read = await repository.read(
        source,
        scope,
        nav.ReadQuery(selection, 0, 0),
        _bound,
      );
      final anchor = read.items.single.selection.range!.start;
      records.add((
        anchor.messageId,
        anchor.ordinal,
        anchor.swipe,
        read.items.single.payload,
      ));
      cursor = page.next;
    }
    return records;
  }
}
