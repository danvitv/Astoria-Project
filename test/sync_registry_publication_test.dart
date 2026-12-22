import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:glaze_flutter/core/utils/sync_deletion_tracker.dart';
import 'package:glaze_flutter/features/cloud_sync/cloud_adapter.dart';
import 'package:glaze_flutter/features/cloud_sync/sync_models.dart';

import 'sync_lifecycle_test.dart' as f;

class _Unsupported implements CloudAdapter {
  final files = <String, String>{};

  @override
  Future<void> ensureFolder(String path) async {}

  @override
  Future<String> download(String path) async =>
      files[path] ?? (throw CloudFileNotFoundException(path));

  @override
  Future<void> upload(String path, String data) async {
    files[path] = data;
  }

  @override
  Future<List<CloudFileInfo>> listFolder(String path) async => [];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      fail('Unexpected ${invocation.memberName}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const id = 'registry-race';
  const type = 'memory_event_registry';
  final key = entryKey(type, id);
  final manifest = cloudPath('manifest', 'manifest');
  late f.SyncWorld world;
  late f.FakeMemoryEventRegistryStore registry;

  SyncManifest remote() => SyncManifest.fromJson(
    jsonDecode(world.cloud.files[manifest]!) as Map<String, dynamic>,
  );

  Future<void> push() => world.engine.pushEntities(onProgress: (_) {});

  Future<void> clear() async {
    registry.data.remove(id);
    await SyncDeletionTracker.record(type, id);
  }

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    registry = f.FakeMemoryEventRegistryStore();
    world = f.SyncWorld(memoryEventRegistryStore: registry);
    await world.chats.put(f.makeChat(id));
    registry.data[id] = f.fakeMemoryEventRegistry(id, ['a']);
  });

  test('unsupported provider refuses registry creation and clear', () async {
    final engine = world.engineWith(_Unsupported());
    await expectLater(
      engine.pushEntities(onProgress: (_) {}),
      throwsStateError,
    );
    await clear();
    await expectLater(
      engine.pushEntities(onProgress: (_) {}),
      throwsStateError,
    );
    expect(await world.manifestProvider.isDeleted(type, id), isTrue);
  });

  test(
    'Drive-style push omits synthetic child and publishes other chat',
    () async {
      final adapter = _Unsupported();
      final engine = world.engineWith(adapter);
      registry.data.clear();
      await engine.pushEntities(onProgress: (_) {});
      await world.sessionDeletions.deleteSession(id);
      await SyncDeletionTracker.record('chat', id);
      await clear();
      await world.chats.put(f.makeChat('survivor'));
      await engine.pushEntities(onProgress: (_) {});
      final published = SyncManifest.fromJson(
        jsonDecode(adapter.files[manifest]!) as Map<String, dynamic>,
      );
      expect(published.entries[entryKey('chat', id)]!.deleted, isTrue);
      expect(published.entries, isNot(contains(key)));
      expect(published.entries[entryKey('chat', 'survivor')]!.deleted, isFalse);
      expect(await world.manifestProvider.isDeleted(type, id), isFalse);
    },
  );

  test('Drive-style chat deletion refuses a real cloud registry', () async {
    await push();
    final adapter = _Unsupported()..files.addAll(world.cloud.files);
    final before = {...adapter.files};
    await world.sessionDeletions.deleteSession(id);
    await SyncDeletionTracker.record('chat', id);
    await clear();
    await expectLater(
      world.engineWith(adapter).pushEntities(onProgress: (_) {}),
      throwsStateError,
    );
    expect(adapter.files, before);
    expect(await world.manifestProvider.isDeleted(type, id), isTrue);
  });

  test('losing chat deletion preserves winning chat and child bytes', () async {
    await world.memoryBooks.put(f.makeMemoryBook(id));
    await push();
    final chat = cloudPath('chat', id);
    final book = cloudPath('memory_book', id);
    final registryPath = remote().entries[key]!.path;
    await world.sessionDeletions.deleteSession(id);
    await world.memoryBooks.deleteBySessionId(id);
    await SyncDeletionTracker.record('chat', id);
    await SyncDeletionTracker.record('memory_book', id);
    await clear();
    final winningChat = world.cloud.files[chat]!;
    final winningBook = world.cloud.files[book]!;
    final bytes = world.cloud.files[registryPath]!;
    world.cloud.beforeConditional = (path) {
      if (path == manifest) {
        world.cloud.files[path] = '${world.cloud.files[path]} ';
      }
    };
    await expectLater(push(), throwsStateError);
    expect(world.cloud.files[chat], winningChat);
    expect(world.cloud.files[book], winningBook);
    expect(world.cloud.files[registryPath], bytes);
    expect(remote().entries[key]!.deleted, isFalse);
    expect(await world.manifestProvider.isDeleted('chat', id), isTrue);
  });

  test('pull rebuild retains new clear and its accepted baseline', () async {
    await push();
    final baseline = remote().entries[key]!;
    world.manifestProvider.beforeBuild = (applyAcceptedHashes) async {
      if (!applyAcceptedHashes) await clear();
    };
    await world.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (conflict) => fail(conflict.key),
    );
    final saved = await world.manifestProvider.readLocalManifest();
    expect(saved.entries[key]!.toJson(), baseline.toJson());
    expect(saved.acceptedLocalHashes, isNot(contains(key)));
    expect(await world.manifestProvider.isDeleted(type, id), isTrue);
    world.manifestProvider.beforeBuild = null;
    await push();
    expect(remote().entries[key]!.deleted, isTrue);
    expect(await world.manifestProvider.isDeleted(type, id), isFalse);
  });

  test(
    'losing registry writer leaves committed bytes intact and retries',
    () async {
      await push();
      final first = remote().entries[key]!;
      final bytes = world.cloud.files[first.path];
      registry.data[id] = f.fakeMemoryEventRegistry(id, ['a', 'b']);
      world.cloud.beforeConditional = (path) {
        if (path == manifest) {
          world.cloud.files[path] = '${world.cloud.files[path]} ';
        }
      };
      await expectLater(push(), throwsStateError);
      expect(remote().entries[key]!.path, first.path);
      expect(world.cloud.files[first.path], bytes);
      expect(
        (await world.manifestProvider.readLocalManifest()).entries[key]!.hash,
        first.hash,
      );
      world.cloud.beforeConditional = null;
      await push();
      expect(remote().entries[key]!.path, isNot(first.path));
      expect(
        world.cloud.files[remote().entries[key]!.path],
        jsonEncode(registry.data[id]),
      );
    },
  );

  test('clear cannot retarget a concurrent same-content generation', () async {
    await push();
    final first = remote().entries[key]!;
    final next = first.copyWith(path: cloudPath(type, '$id.${'a' * 64}'));
    await clear();
    world.cloud.beforeConditional = (path) {
      if (path != manifest) return;
      world.cloud.files[next.path] = world.cloud.files[first.path]!;
      world.cloud.files[path] = jsonEncode(
        remote().copyWith(entries: {...remote().entries, key: next}).toJson(),
      );
    };
    await expectLater(push(), throwsStateError);
    world.cloud.beforeConditional = null;
    await expectLater(push(), throwsStateError);
    expect(remote().entries[key]!.path, next.path);
    expect(world.cloud.files[next.path], isNotNull);
    expect(await world.manifestProvider.isDeleted(type, id), isTrue);
  });

  test(
    'clear retry recognizes exact publication after local save failure',
    () async {
      await push();
      await clear();
      world.manifestProvider.beforeWrite = (_) async =>
          throw StateError('interrupted');
      await expectLater(push(), throwsStateError);
      final receipt = remote().entries[key]!;
      expect(receipt.deleted, isTrue);
      expect(receipt.registryClearId, isNotEmpty);
      world.manifestProvider.beforeWrite = null;
      await push();
      expect(remote().entries[key]!.toJson(), receipt.toJson());
      expect(await world.manifestProvider.isDeleted(type, id), isFalse);
    },
  );

  test('clear queued during publication survives acknowledgement', () async {
    world.cloud.beforeConditional = (path) {
      if (path == manifest) {
        registry.data.remove(id);
      }
    };
    world.manifestProvider.beforeWrite = (_) =>
        SyncDeletionTracker.record(type, id);
    await push();
    expect(await world.manifestProvider.isDeleted(type, id), isTrue);
    world.manifestProvider.beforeWrite = null;
    world.cloud.beforeConditional = null;
    await push();
    expect(remote().entries[key]!.deleted, isTrue);
  });
}
