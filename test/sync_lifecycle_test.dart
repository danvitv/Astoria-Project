import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/gallery_entry.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/session_branch_identity.dart';
import 'package:glaze_flutter/core/models/lorebook.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/persona.dart';
import 'package:glaze_flutter/core/models/preset.dart';
import 'package:glaze_flutter/core/models/studio_config.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/core/utils/sync_deletion_tracker.dart';
import 'package:glaze_flutter/core/utils/time_helpers.dart';
import 'package:glaze_flutter/core/application/session_deletion_store.dart';
import 'package:glaze_flutter/core/application/character_deletion_store.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/ext_blocks_sync_stores.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_ledger_migration.dart';
import 'package:glaze_flutter/features/cloud_sync/sync_repo_interfaces.dart';
import 'package:glaze_flutter/shared/theme/theme_preset.dart';
import 'package:glaze_flutter/features/cloud_sync/cloud_adapter.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_conflict.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_engine.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_manifest.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_queue.dart';
import 'package:glaze_flutter/features/cloud_sync/services/sync_serialization.dart';
import 'package:glaze_flutter/features/cloud_sync/sync_models.dart';
import 'package:glaze_flutter/features/extensions/models/extension_preset.dart';
import 'package:glaze_flutter/features/extensions/models/extensions_settings.dart';
import 'package:glaze_flutter/features/extensions/models/info_block.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path/path.dart' as p;

// ─── In-memory fakes ────────────────────────────────────────────────

class FakeCharacterStore implements SyncCharacterStore {
  final Map<String, Character> data = {};

  @override
  Future<List<Character>> getAll() async => data.values.toList();

  @override
  Future<Character?> getById(String id) async => data[id];

  @override
  Future<void> put(Character c) async {
    data[c.id] = c;
  }

  @override
  Future<void> updateAvatarPath(String id, String path) async {
    data[id] = data[id]!.copyWith(avatarPath: path);
  }

  @override
  Future<void> updateMatchingGalleryPaths(
    String id,
    Map<GalleryEntry, String> paths,
  ) async {
    final character = data[id];
    if (character == null) return;
    data[id] = character.copyWith(
      gallery: [
        for (final entry in character.gallery)
          if (paths[entry] case final path?)
            entry.copyWith(imagePath: path)
          else
            entry,
      ],
    );
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeChatStore implements SyncChatStore {
  final Map<String, ChatSession> data = {};
  Duration putDelay = Duration.zero;

  @override
  Future<List<SessionMetadata>> getAllSessionMetadata() async {
    return data.values
        .map(
          (s) => SessionMetadata(
            sessionId: s.id,
            characterId: s.characterId,
            sessionIndex: s.sessionIndex,
            updatedAt: s.updatedAt,
            messageCount: s.messages.length,
            lastMessageContent: '',
            lastMessageTimestamp: 0,
          ),
        )
        .toList();
  }

  @override
  Future<ChatSession?> getById(String id) async => data[id];

  @override
  Future<void> put(ChatSession s) async {
    if (putDelay > Duration.zero) await Future<void>.delayed(putDelay);
    data[s.id] = s;
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeSessionDeletionStore implements SessionDeletionStore {
  final FakeChatStore chats;
  final FakeReconciliationStateStore? reconciliation;
  final List<String> deletedSessionIds = [];
  bool failDeletion = false;

  FakeSessionDeletionStore(this.chats, [this.reconciliation]);

  @override
  Future<void> deleteSession(String sessionId) async {
    if (failDeletion) throw StateError('Synthetic deletion failure');
    deletedSessionIds.add(sessionId);
    await chats.delete(sessionId);
    await reconciliation?.deleteBySessionId(sessionId);
  }
}

class NoopSessionDeletionStore implements SessionDeletionStore {
  const NoopSessionDeletionStore();

  @override
  Future<void> deleteSession(String sessionId) async {}
}

class FakeCharacterDeletionStore implements CharacterDeletionStore {
  final FakeCharacterStore characters;
  final List<Set<String>> deletedCharacterIds = [];

  FakeCharacterDeletionStore(this.characters);

  @override
  Future<CharacterDeletionResult> deleteCharacters(
    Set<String> characterIds,
  ) async {
    deletedCharacterIds.add(Set.of(characterIds));
    for (final id in characterIds) {
      await characters.delete(id);
    }
    return CharacterDeletionResult(
      characterIds: characterIds,
      sessionIds: const {},
      studioConfigSessionIds: const {},
      detachedLorebookIds: const {},
    );
  }
}

class FakePersonaStore implements SyncPersonaStore {
  final Map<String, Persona> data = {};

  @override
  Future<List<Persona>> getAll() async => data.values.toList();

  @override
  Future<Persona?> getById(String id) async => data[id];

  @override
  Future<void> put(Persona p) async {
    data[p.id] = p;
  }

  @override
  Future<void> updateAvatarPath(String id, String path) async {
    data[id] = data[id]!.copyWith(avatarPath: path);
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakePresetStore implements SyncPresetStore {
  final Map<String, Preset> data = {};

  @override
  Future<List<Preset>> getAll() async => data.values.toList();

  @override
  Future<Preset?> getById(String id) async => data[id];

  @override
  Future<void> put(Preset p) async {
    data[p.id] = p;
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeApiConfigStore implements SyncApiConfigStore {
  final Map<String, ApiConfig> data = {};

  @override
  Future<List<ApiConfig>> getAll() async => data.values.toList();

  @override
  Future<ApiConfig?> getById(String id) async => data[id];

  @override
  Future<void> put(ApiConfig c) async {
    data[c.id] = c;
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeThemePresetStore implements SyncThemePresetStore {
  List<ThemePreset> data = [];

  @override
  Future<List<ThemePreset>> getAll() async => data;

  @override
  Future<void> putAll(List<ThemePreset> presets) async {
    data = List.from(presets);
  }
}

class FakeLorebookStore implements SyncLorebookStore {
  final Map<String, Lorebook> data = {};

  @override
  Future<List<Lorebook>> getAll() async => data.values.toList();

  @override
  Future<Lorebook?> getById(String id) async => data[id];

  @override
  Future<void> put(Lorebook l) async {
    data[l.id] = l;
  }

  @override
  Future<void> putAll(List<Lorebook> lorebooks) async {
    for (final lorebook in lorebooks) {
      data[lorebook.id] = lorebook;
    }
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeMemoryBookStore implements SyncMemoryBookStore {
  final Map<String, MemoryBook> data = {};

  @override
  Future<List<MemoryBook>> getAll() async => data.values.toList();

  @override
  Future<MemoryBook?> getBySessionId(String sessionId) async => data[sessionId];

  @override
  Future<void> put(MemoryBook book) async {
    data[book.sessionId] = book;
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    data.remove(sessionId);
  }
}

class FakeEmbeddingStore implements SyncEmbeddingStore {
  final List<String> deletedIds = [];

  @override
  Future<void> deleteBySourceId(String sourceId) async {
    deletedIds.add(sourceId);
  }
}

class FakeExtensionPresetStore implements SyncExtensionPresetStore {
  final Map<String, ExtensionPreset> data = {};
  @override
  Future<List<ExtensionPreset>> getAll() async => data.values.toList();
  @override
  Future<ExtensionPreset?> getById(String id) async => data[id];
  @override
  Future<void> put(ExtensionPreset p) async {
    data[p.id] = p;
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeExtensionsSettingsStore implements SyncExtensionsSettingsStore {
  ExtensionsSettings _value = const ExtensionsSettings();
  @override
  Future<ExtensionsSettings> get() async => _value;
  @override
  Future<void> put(ExtensionsSettings s) async {
    _value = s;
  }
}

class FakeInfoBlockStore implements SyncInfoBlockStore {
  final Map<String, List<InfoBlock>> data = {};
  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList();
  @override
  Future<List<InfoBlock>> getBySessionId(String sid) async => data[sid] ?? [];
  @override
  Future<void> deleteBySessionId(String sid) async {
    data.remove(sid);
  }

  @override
  Future<void> insert(InfoBlock block) async {
    data.putIfAbsent(block.sessionId, () => []).add(block);
  }
}

class FakeTrackerSnapshotStore implements SyncTrackerSnapshotStore {
  final Map<String, List<Map<String, dynamic>>> data = {};
  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList();
  @override
  Future<List<Map<String, dynamic>>> getBySessionId(String sid) async =>
      data[sid] ?? [];
  @override
  Future<void> deleteBySessionId(String sid) async {
    data.remove(sid);
  }

  @override
  Future<void> insertRaw(Map<String, dynamic> snapshot) async {
    final sid = snapshot['sessionId'] as String? ?? '';
    data.putIfAbsent(sid, () => []).add(snapshot);
  }
}

class FakeTrackerValueStore implements SyncTrackerValueStore {
  final Map<String, List<Map<String, dynamic>>> data = {};
  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList();
  @override
  Future<List<Map<String, dynamic>>> getBySessionId(String sid) async =>
      data[sid] ?? [];
  @override
  Future<void> deleteBySessionId(String sid) async {
    data.remove(sid);
  }

  @override
  Future<void> insertRaw(Map<String, dynamic> tracker) async {
    final sid = tracker['sessionId'] as String? ?? '';
    data.putIfAbsent(sid, () => []).add(tracker);
  }
}

class FakeStudioConfigStore implements SyncStudioConfigStore {
  final Map<String, StudioConfig> data = {};
  @override
  Future<List<StudioConfig>> getAll() async => data.values.toList();
  @override
  Future<StudioConfig?> getById(String id) async => data[id];
  @override
  Future<void> put(StudioConfig config) async {
    data[config.sessionId] = config;
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeStudioPresetStore implements SyncStudioPresetStore {
  final Map<String, StudioPreset> data = {};
  @override
  Future<List<StudioPreset>> getAll() async => data.values.toList();
  @override
  Future<StudioPreset?> getById(String id) async => data[id];
  @override
  Future<void> put(StudioPreset preset) async {
    data[preset.id] = preset;
  }

  @override
  Future<void> delete(String id) async {
    data.remove(id);
  }
}

class FakeImageStore implements SyncImageStore {
  final Map<String, Uint8List> saved = {};
  final Directory? directory;

  FakeImageStore([this.directory]);

  @override
  String? absolutePath(String? relativePath) {
    if (relativePath == null ||
        directory == null ||
        p.isAbsolute(relativePath)) {
      return relativePath;
    }
    return p.join(directory!.path, relativePath);
  }

  @override
  Future<String> saveBytes(
    Uint8List bytes,
    String subfolder,
    String filename,
    String ext,
  ) async {
    final key = '$subfolder/$filename.$ext';
    saved[key] = bytes;
    if (directory != null) {
      final file = File(absolutePath(key)!);
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes);
    }
    return key;
  }
}

class FakeReconciliationStateStore implements SyncReconciliationStateStore {
  final Map<String, Map<String, dynamic>> data = {};
  bool discardCollectors = false;
  bool discardAll = false;
  Future<void> Function(String sessionId)? beforeMerge;

  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList();

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async =>
      data[sessionId];

  @override
  Future<Map<String, dynamic>> mergeBySessionId(
    String sessionId,
    Map<String, dynamic> incoming,
  ) async {
    await beforeMerge?.call(sessionId);
    if (discardAll) {
      data.remove(sessionId);
      return {};
    }
    final merged = {...?data[sessionId], ...incoming};
    if (discardCollectors) merged['collectors'] = <dynamic>[];
    data[sessionId] = merged;
    return merged;
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    data.remove(sessionId);
  }
}

class FakeRewriteJobHistoryStore implements SyncRewriteJobHistoryStore {
  final Map<String, Map<String, dynamic>> data = {};
  Future<void> Function(String sessionId)? beforeMerge;

  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList()..sort();

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async =>
      data[sessionId];

  @override
  Future<Map<String, dynamic>> mergeBySessionId(
    String sessionId,
    Map<String, dynamic> incoming,
  ) async {
    await beforeMerge?.call(sessionId);
    if (incoming['__rewriteJobHistory'] != true ||
        incoming['sessionId'] != sessionId) {
      throw const FormatException('Invalid rewrite history');
    }
    final jobs = <String, Map<String, dynamic>>{};
    for (final payload in [data[sessionId], incoming]) {
      for (final raw in (payload?['jobs'] as List?) ?? const []) {
        final job = Map<String, dynamic>.from(raw as Map);
        jobs[job['id'] as String] = job;
      }
    }
    final sorted = jobs.keys.toList()..sort();
    return data[sessionId] = {
      '__rewriteJobHistory': true,
      'schemaVersion': 1,
      'sessionId': sessionId,
      'jobs': [for (final id in sorted) jobs[id]!],
      'operations': <dynamic>[],
      'revisions': <dynamic>[],
      'evidence': <dynamic>[],
    };
  }
}

class FakeMemoryEventRegistryStore implements SyncMemoryEventRegistryStore {
  final Map<String, Map<String, dynamic>> data = {};
  Future<void> Function(String sessionId)? beforeMerge;
  bool failDelete = false;

  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList()..sort();

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async =>
      data[sessionId];

  @override
  Future<Map<String, dynamic>> mergeBySessionId(
    String sessionId,
    Map<String, dynamic> incoming,
  ) async {
    await beforeMerge?.call(sessionId);
    if (incoming['__memoryEventRegistry'] != true ||
        incoming['sessionId'] != sessionId) {
      throw const FormatException('Invalid memory event registry');
    }
    final events = <String, Map<String, dynamic>>{};
    for (final payload in [data[sessionId], incoming]) {
      for (final raw in (payload?['events'] as List?) ?? const []) {
        final event = Map<String, dynamic>.from(raw as Map);
        events[event['id'] as String] = event;
      }
    }
    final sorted = events.keys.toList()..sort();
    return data[sessionId] = {
      '__memoryEventRegistry': true,
      'schemaVersion': 1,
      'sessionId': sessionId,
      'events': [for (final id in sorted) events[id]!],
      'sources': <dynamic>[],
      'links': <dynamic>[],
      'invalidations': <dynamic>[],
    };
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    if (failDelete) throw StateError('Registry delete failed');
    data.remove(sessionId);
  }
}

Map<String, dynamic> fakeMemoryEventRegistry(
  String sessionId,
  List<String> ids,
) => {
  '__memoryEventRegistry': true,
  'schemaVersion': 1,
  'sessionId': sessionId,
  'events': [
    for (final id in ids) {'id': id},
  ],
  'sources': <dynamic>[],
  'links': <dynamic>[],
  'invalidations': <dynamic>[],
};

Map<String, dynamic> fakeRewriteHistory(String sessionId, List<String> ids) => {
  '__rewriteJobHistory': true,
  'schemaVersion': 1,
  'sessionId': sessionId,
  'jobs': [
    for (final id in ids) {'id': id},
  ],
  'operations': <dynamic>[],
  'revisions': <dynamic>[],
  'evidence': <dynamic>[],
};

class FakeSessionLorebookOverlayStore
    implements SyncSessionLorebookOverlayStore {
  final Map<String, Map<String, dynamic>> data = {};
  Future<void> Function(String sessionId)? beforeApply;
  int reads = 0;

  @override
  Future<List<String>> getAllSessionIds() async => data.keys.toList()..sort();

  @override
  Future<bool> hasBySessionId(String sessionId) async =>
      data.containsKey(sessionId);

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async {
    reads++;
    return data[sessionId];
  }

  @override
  Future<void> applyBySessionId(
    String sessionId,
    Map<String, dynamic> incoming,
  ) async {
    await beforeApply?.call(sessionId);
    data[sessionId] = Map<String, dynamic>.from(incoming);
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    data.remove(sessionId);
  }
}

class FakeCloudAdapter implements ConditionalCloudAdapter {
  void Function(String path)? beforeConditional;

  @override
  Future<({String data, String revision})> downloadVersioned(
    String path,
  ) async {
    final data = await download(path);
    return (data: data, revision: data);
  }

  @override
  Future<void> uploadConditional(
    String path,
    String data, {
    required String? expectedRevision,
  }) async {
    beforeConditional?.call(path);
    if (files[path] != expectedRevision) throw StateError('Revision changed');
    await upload(path, data);
  }

  final Map<String, String> files = {};
  final List<String> downloadCalls = [];
  final List<String> uploadCalls = [];
  final List<String> listFolderCalls = [];

  /// Cloud modification time per path; null when the provider reports none.
  final Map<String, DateTime?> modifiedAt = {};
  final List<String> ensureFolderCalls = [];
  final Set<String> ensuredFolders = {};
  final Set<String> downloadFailures = {};

  /// When true, [listFolder] returns paths without the `/Glaze` prefix (Dropbox-style).
  bool stripGlazePrefixInList = false;
  bool omitFilesFromList = false;
  bool listFolderThrows = false;
  final Set<String> listFolderFailures = {};
  Duration listFolderDelay = Duration.zero;
  int activeFolderListings = 0;
  int maxActiveFolderListings = 0;
  bool requireEnsuredParentForUpload = false;
  final uploadFailures = <String>{};
  final binaryUploadFailures = <String>{};

  @override
  Future<bool> isConnected() async => true;

  @override
  Future<void> ensureFolder(String path) async {
    ensureFolderCalls.add(path);
    ensuredFolders.add(path);
  }

  void _checkUploadParent(String path) {
    if (!requireEnsuredParentForUpload) return;
    final slash = path.lastIndexOf('/');
    if (slash <= 0) return;
    final parent = path.substring(0, slash);
    if (!ensuredFolders.contains(parent)) {
      throw Exception('Parent folder not ensured: $parent');
    }
  }

  @override
  Future<void> upload(String path, String data) async {
    _checkUploadParent(path);
    uploadCalls.add(path);
    if (uploadFailures.contains(path)) {
      throw Exception('Upload failed: $path');
    }
    files[path] = data;
  }

  @override
  Future<void> uploadBinary(String path, Uint8List data) async {
    _checkUploadParent(path);
    if (binaryUploadFailures.contains(path)) {
      throw Exception('Binary upload failed: $path');
    }
    files[path] = String.fromCharCodes(data);
  }

  @override
  Future<String> download(String path) async {
    downloadCalls.add(path);
    if (downloadFailures.contains(path)) {
      throw Exception('Download failed: $path');
    }
    final data = files[path];
    if (data == null) throw CloudFileNotFoundException(path);
    return data;
  }

  @override
  Future<Uint8List> downloadBinary(String path) async {
    final data = files[path];
    if (data == null) throw CloudFileNotFoundException(path);
    return Uint8List.fromList(data.codeUnits);
  }

  @override
  Future<void> deleteFile(String path) async {
    files.remove(path);
  }

  @override
  Future<void> deleteFolder(String path) async {
    files.removeWhere((k, _) => k.startsWith(path));
  }

  @override
  Future<List<CloudFileInfo>> listFolder(String path) async {
    listFolderCalls.add(path);
    activeFolderListings++;
    if (activeFolderListings > maxActiveFolderListings) {
      maxActiveFolderListings = activeFolderListings;
    }
    try {
      if (listFolderDelay > Duration.zero) {
        await Future<void>.delayed(listFolderDelay);
      }
      if (listFolderThrows || listFolderFailures.contains(path)) {
        throw Exception('listFolder failed: $path');
      }
      if (omitFilesFromList) return [];
      return files.keys
          .where((k) => k.startsWith(path) && !k.endsWith('/'))
          .map((k) {
            final listedPath =
                stripGlazePrefixInList && k.startsWith('$cloudBase/')
                ? k.substring(cloudBase.length)
                : k;
            return CloudFileInfo(
              path: listedPath,
              name: k.split('/').last,
              isFolder: false,
              modifiedAt: modifiedAt[k],
            );
          })
          .toList();
    } finally {
      activeFolderListings--;
    }
  }

  @override
  Future<Map<String, dynamic>?> getAccountInfo() async => {};

  @override
  Future<void> invalidateFolderCache() async {}
}

// ─── In-memory manifest provider (no SharedPreferences needed) ──────

class InMemoryManifestProvider implements SyncManifestProvider {
  final SyncManifestBuilder _builder;
  SyncManifest _cached = const SyncManifest(deviceId: '', createdAt: 0);
  final Map<String, String> _storage = {};
  Future<void> Function(bool applyAcceptedHashes)? beforeBuild;
  void Function(Duration elapsed)? onBuildMeasured;
  Future<void> Function(SyncManifest manifest)? beforeWrite;

  InMemoryManifestProvider({
    required SyncCharacterStore characterRepo,
    required SyncChatStore chatRepo,
    required SyncPersonaStore personaRepo,
    required SyncPresetStore presetRepo,
    required SyncApiConfigStore apiRepo,
    required SyncMemoryBookStore memoryBookRepo,
    required SyncLorebookStore lorebookRepo,
    required SyncThemePresetStore themePresetRepo,
    SyncExtensionPresetStore? extensionPresetRepo,
    SyncExtensionsSettingsStore? extensionsSettingsStore,
    SyncInfoBlockStore? infoBlockStore,
    SyncTrackerSnapshotStore? trackerSnapshotStore,
    SyncTrackerValueStore? trackerValueStore,
    SyncStudioConfigStore? studioConfigStore,
    SyncStudioPresetStore? studioPresetStore,
    SyncChatSummaryStore? chatSummaryStore,
    SyncCharacterFolderStore? characterFolderStore,
    SyncMemoryGraphStore? memoryGraphStore,
    SyncCharacterKnowledgeStore? characterKnowledgeStore,
    SyncSessionLorebookOverlayStore? sessionLorebookOverlayStore,
    SyncReconciliationStateStore? reconciliationStateStore,
    SyncRewriteJobHistoryStore? rewriteJobHistoryStore,
    SyncMemoryEventRegistryStore? memoryEventRegistryStore,
    SyncImageStore? imageStore,
    void Function(SyncManifestBuildPhase, Duration)? onPhaseMeasured,
    Future<Map<String, String>?> Function()? readReconciliationIndex,
  }) : _builder = SyncManifestBuilder(
         characterRepo: characterRepo,
         chatRepo: chatRepo,
         personaRepo: personaRepo,
         presetRepo: presetRepo,
         apiRepo: apiRepo,
         memoryBookRepo: memoryBookRepo,
         lorebookRepo: lorebookRepo,
         themePresetRepo: themePresetRepo,
         extensionPresetRepo: extensionPresetRepo ?? FakeExtensionPresetStore(),
         extensionsSettingsStore:
             extensionsSettingsStore ?? FakeExtensionsSettingsStore(),
         infoBlockStore: infoBlockStore ?? FakeInfoBlockStore(),
         trackerSnapshotStore:
             trackerSnapshotStore ?? FakeTrackerSnapshotStore(),
         trackerValueStore: trackerValueStore ?? FakeTrackerValueStore(),
         studioConfigStore: studioConfigStore ?? FakeStudioConfigStore(),
         studioPresetStore: studioPresetStore,
         chatSummaryStore: chatSummaryStore,
         characterFolderStore: characterFolderStore,
         memoryGraphStore: memoryGraphStore,
         characterKnowledgeStore: characterKnowledgeStore,
         sessionLorebookOverlayStore: sessionLorebookOverlayStore,
         reconciliationStateStore: reconciliationStateStore,
         rewriteJobHistoryStore: rewriteJobHistoryStore,
         memoryEventRegistryStore: memoryEventRegistryStore,
         imageStore: imageStore,
         onPhaseMeasured: onPhaseMeasured,
         readReconciliationIndex: readReconciliationIndex,
       );

  @override
  Future<SyncManifest> buildLocalManifest({
    SyncManifest? cloudManifest,
    bool applyAcceptedHashes = true,
  }) async {
    await beforeBuild?.call(applyAcceptedHashes);
    // Sync in-memory storage → SharedPreferences so the builder's
    // readLocalManifest() sees the same manifest the tests wrote.
    final raw = _storage['manifest'];
    final prefs = await SharedPreferences.getInstance();
    if (raw != null) {
      await prefs.setString('gz_sync_manifest_v2', raw);
    } else {
      await prefs.remove('gz_sync_manifest_v2');
    }
    final onMeasured = onBuildMeasured;
    if (onMeasured == null) {
      return _builder.buildLocalManifest(
        cloudManifest: cloudManifest,
        applyAcceptedHashes: applyAcceptedHashes,
      );
    }
    final watch = Stopwatch()..start();
    final manifest = await _builder.buildLocalManifest(
      cloudManifest: cloudManifest,
      applyAcceptedHashes: applyAcceptedHashes,
    );
    onMeasured(watch.elapsed);
    return manifest;
  }

  @override
  Future<SyncManifest> readLocalManifest() async {
    final raw = _storage['manifest'];
    if (raw == null) return _cached;
    return SyncManifest.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  @override
  Future<void> writeLocalManifest(SyncManifest manifest) async {
    await beforeWrite?.call(manifest);
    _cached = manifest;
    _storage['manifest'] = jsonEncode(manifest.toJson());
  }

  @override
  Future<void> clearLocalManifest() async {
    _cached = const SyncManifest(deviceId: '', createdAt: 0);
    _storage.remove('manifest');
  }

  @override
  Future<void> clearDeleted() => _builder.clearDeleted();

  @override
  Future<bool> isDeleted(String type, String id) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('gz_sync_deleted_entries');
    if (raw == null) return false;
    final entries = jsonDecode(raw) as List;
    return entries.any(
      (entry) => entry is Map && entry['type'] == type && entry['id'] == id,
    );
  }

  @override
  Future<String> getDeviceId() => _builder.getDeviceId();
}

// ─── Helper: build a complete in-memory environment ─────────────────

class SyncWorld {
  late final FakeCharacterStore characters;
  late final FakeChatStore chats;
  late final FakePersonaStore personas;
  late final FakePresetStore presets;
  late final FakeApiConfigStore apiConfigs;
  late final FakeMemoryBookStore memoryBooks;
  late final FakeLorebookStore lorebooks;
  late final FakeEmbeddingStore embeddings;
  late final FakeImageStore images;
  late final FakeCloudAdapter cloud;
  late final FakeThemePresetStore uiThemes;
  late final InMemoryManifestProvider manifestProvider;
  late final FakeStudioConfigStore studioConfigs;
  late final FakeStudioPresetStore studioPresets;
  late final FakeSessionDeletionStore sessionDeletions;
  late final FakeCharacterDeletionStore characterDeletions;
  late final FakeReconciliationStateStore? reconciliationStates;
  late final FakeRewriteJobHistoryStore? rewriteJobHistory;
  late final FakeMemoryEventRegistryStore? memoryEventRegistry;
  late final FakeSessionLorebookOverlayStore? sessionLorebookOverlays;

  SyncWorld({
    Directory? imageDirectory,
    FakeCloudAdapter? cloudAdapter,
    FakeReconciliationStateStore? reconciliationStateStore,
    FakeRewriteJobHistoryStore? rewriteJobHistoryStore,
    FakeMemoryEventRegistryStore? memoryEventRegistryStore,
    FakeSessionLorebookOverlayStore? sessionLorebookOverlayStore,
    Future<void> Function(Set<String>)? reconcilePulledSessions,
    Future<void> Function(Map<String, Set<String>>)?
    reconcileMemoryConsolidationJobs,
  }) {
    characters = FakeCharacterStore();
    chats = FakeChatStore();
    personas = FakePersonaStore();
    presets = FakePresetStore();
    apiConfigs = FakeApiConfigStore();
    memoryBooks = FakeMemoryBookStore();
    lorebooks = FakeLorebookStore();
    embeddings = FakeEmbeddingStore();
    images = FakeImageStore(imageDirectory);
    cloud = cloudAdapter ?? FakeCloudAdapter();
    uiThemes = FakeThemePresetStore();
    studioConfigs = FakeStudioConfigStore();
    studioPresets = FakeStudioPresetStore();
    sessionDeletions = FakeSessionDeletionStore(
      chats,
      reconciliationStateStore,
    );
    characterDeletions = FakeCharacterDeletionStore(characters);
    reconciliationStates = reconciliationStateStore;
    rewriteJobHistory = rewriteJobHistoryStore;
    memoryEventRegistry = memoryEventRegistryStore;
    sessionLorebookOverlays = sessionLorebookOverlayStore;
    _reconcilePulledSessions = reconcilePulledSessions;
    _reconcileMemoryConsolidationJobs = reconcileMemoryConsolidationJobs;
    manifestProvider = InMemoryManifestProvider(
      characterRepo: characters,
      chatRepo: chats,
      personaRepo: personas,
      presetRepo: presets,
      apiRepo: apiConfigs,
      memoryBookRepo: memoryBooks,
      lorebookRepo: lorebooks,
      themePresetRepo: uiThemes,
      studioConfigStore: studioConfigs,
      studioPresetStore: studioPresets,
      sessionLorebookOverlayStore: sessionLorebookOverlays,
      reconciliationStateStore: reconciliationStates,
      rewriteJobHistoryStore: rewriteJobHistory,
      memoryEventRegistryStore: memoryEventRegistry,
      imageStore: images,
    );
  }

  Future<void> Function(Set<String>)? _reconcilePulledSessions;
  Future<void> Function(Map<String, Set<String>>)?
  _reconcileMemoryConsolidationJobs;

  SyncEngine get engine => engineWith(cloud);

  SyncEngine engineWith(CloudAdapter adapter) => SyncEngine(
    adapter,
    manifestProvider,
    characters,
    chats,
    personas,
    presets,
    apiConfigs,
    memoryBooks,
    lorebooks,
    embeddings,
    images,
    uiThemes,
    FakeExtensionPresetStore(),
    FakeExtensionsSettingsStore(),
    FakeInfoBlockStore(),
    FakeTrackerSnapshotStore(),
    FakeTrackerValueStore(),
    studioConfigs,
    studioPresets,
    null,
    null,
    null,
    null,
    sessionDeletions,
    characterDeletions,
    (_) async {},
    reconciliationStates,
    sessionLorebookOverlays,
    _reconcilePulledSessions,
    0,
    Duration.zero,
    rewriteJobHistory,
    null,
    null,
    memoryEventRegistry,
    _reconcileMemoryConsolidationJobs,
  );
}

SyncEngine _realStoreEngine({
  required SyncChatStore chatStore,
  required SyncReconciliationStateStore reconciliationStore,
  required FakeCloudAdapter cloud,
  void Function(InMemoryManifestProvider)? onManifestProvider,
}) {
  final characters = FakeCharacterStore();
  final personas = FakePersonaStore();
  final presets = FakePresetStore();
  final apiConfigs = FakeApiConfigStore();
  final memoryBooks = FakeMemoryBookStore();
  final lorebooks = FakeLorebookStore();
  final uiThemes = FakeThemePresetStore();
  final studioConfigs = FakeStudioConfigStore();
  final studioPresets = FakeStudioPresetStore();
  final manifestProvider = InMemoryManifestProvider(
    characterRepo: characters,
    chatRepo: chatStore,
    personaRepo: personas,
    presetRepo: presets,
    apiRepo: apiConfigs,
    memoryBookRepo: memoryBooks,
    lorebookRepo: lorebooks,
    themePresetRepo: uiThemes,
    studioConfigStore: studioConfigs,
    studioPresetStore: studioPresets,
    reconciliationStateStore: reconciliationStore,
  );
  onManifestProvider?.call(manifestProvider);
  return SyncEngine(
    cloud,
    manifestProvider,
    characters,
    chatStore,
    personas,
    presets,
    apiConfigs,
    memoryBooks,
    lorebooks,
    FakeEmbeddingStore(),
    FakeImageStore(),
    uiThemes,
    FakeExtensionPresetStore(),
    FakeExtensionsSettingsStore(),
    FakeInfoBlockStore(),
    FakeTrackerSnapshotStore(),
    FakeTrackerValueStore(),
    studioConfigs,
    studioPresets,
    null,
    null,
    null,
    null,
    const NoopSessionDeletionStore(),
    FakeCharacterDeletionStore(characters),
    (_) async {},
    reconciliationStore,
    null,
    null,
    0,
    Duration.zero,
  );
}

// ─── Fixtures ───────────────────────────────────────────────────────

Character makeChar(String id, {String name = 'Test', String? avatarPath}) =>
    Character(id: id, name: name, avatarPath: avatarPath);

Persona makePersona(String id, {String name = 'Persona'}) =>
    Persona(id: id, name: name);

ChatSession makeChat(String id, {String charId = 'char1', int index = 0}) =>
    ChatSession(id: id, characterId: charId, sessionIndex: index);

ApiConfig makeApiConfig(String id, {String name = 'Default'}) =>
    ApiConfig(id: id, name: name);

Preset makePreset(String id, {String name = 'Preset'}) =>
    Preset(id: id, name: name);

Lorebook makeLorebook(String id, {String name = 'Lorebook'}) =>
    Lorebook(id: id, name: name);

MemoryBook makeMemoryBook(String sessionId, {int updatedAt = 1000}) =>
    MemoryBook(
      id: 'memorybook_$sessionId',
      sessionId: sessionId,
      updatedAt: updatedAt,
    );

// ─── Tests ──────────────────────────────────────────────────────────

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test(
    'API key switch affects automatic pushes, rotates keys and cloud flag describes uploaded bytes',
    () async {
      final world = SyncWorld();
      await world.apiConfigs.put(
        const ApiConfig(id: 'api', apiKey: 'one', embeddingApiKey: 'embed'),
      );
      Map<String, dynamic> api() =>
          ((jsonDecode(
                            world.cloud.files[cloudPath(
                              'api_presets',
                              'api_presets',
                            )]!,
                          )
                          as Map)['items']
                      as List)
                  .first
              as Map<String, dynamic>;
      SyncManifest manifest() => SyncManifest.fromJson(
        jsonDecode(world.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      await world.engine.pushEntities(onProgress: (_) {});
      expect(api()['apiKey'], '');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(SyncSerialization.syncIncludeApiKeysPrefKey, true);
      await world.engine.pushEntities(onProgress: (_) {});
      expect(api()['apiKey'], 'one');
      expect(manifest().apiKeysIncluded, isTrue);
      final firstHash = manifest().entries['api_presets:api_presets']!.hash;
      await world.apiConfigs.put(
        world.apiConfigs.data['api']!.copyWith(apiKey: 'two'),
      );
      await world.engine.pushEntities(onProgress: (_) {});
      expect(api()['apiKey'], 'two');
      expect(
        manifest().entries['api_presets:api_presets']!.hash,
        isNot(firstHash),
      );
      await prefs.setBool(SyncSerialization.syncIncludeApiKeysPrefKey, false);
      await world.engine.pushEntities(onProgress: (_) {});
      final cloud = manifest();
      expect(cloud.apiKeysIncluded, api()['apiKey'] != '');
    },
  );

  test(
    'chat layout sync uses an audited whitelist and preserves unrelated preferences',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('composer_pins_v1', ['continue']);
      await prefs.setString('quick_replies_list_v1', '["hello"]');
      await prefs.setString('unrelated', 'keep');
      final layout = SyncSerialization.readChatLayout(prefs)!;
      expect(
        layout.keys,
        containsAll(['composer_pins_v1', 'quick_replies_list_v1']),
      );
      await SyncSerialization.applyChatLayout(prefs, {
        'composer_pins_v1': ['send'],
      });
      expect(prefs.getStringList('composer_pins_v1'), ['send']);
      expect(prefs.containsKey('quick_replies_list_v1'), isFalse);
      expect(prefs.getString('unrelated'), 'keep');
    },
  );

  SyncProgress firstTaskProgress(List<SyncProgress> progressList) =>
      progressList.firstWhere(
        (p) => p.total > 0 || p.message?.contains('Nothing to push') == true,
      );

  test('chat seconds are converted to manifest milliseconds', () async {
    final world = SyncWorld();
    world.chats.data['chat'] = const ChatSession(
      id: 'chat',
      characterId: 'character',
      sessionIndex: 0,
      updatedAt: 1787088360,
    );

    final manifest = await world.manifestProvider.buildLocalManifest();

    expect(manifest.entries['chat:chat']!.updatedAt, 1787088360000);
  });

  test('lorebook singleton hash is independent of repository order', () async {
    final first = SyncWorld();
    first.lorebooks.data['b'] = makeLorebook('b');
    first.lorebooks.data['a'] = makeLorebook('a');
    final second = SyncWorld();
    second.lorebooks.data['a'] = makeLorebook('a');
    second.lorebooks.data['b'] = makeLorebook('b');

    final firstManifest = await first.manifestProvider.buildLocalManifest();
    final secondManifest = await second.manifestProvider.buildLocalManifest();

    expect(
      firstManifest.entries[entryKey('lorebooks', 'lorebooks')]?.hash,
      secondManifest.entries[entryKey('lorebooks', 'lorebooks')]?.hash,
    );
  });

  test('legacy lorebook defaults do not repeat on the next pull', () async {
    final source = SyncWorld();
    source.lorebooks.data['book'] = makeLorebook(
      'book',
    ).copyWith(settings: const LorebookSettings());
    await source.engine.pushEntities(onProgress: (_) {});

    final lorebookPath = cloudPath('lorebooks', 'lorebooks');
    final cloudData =
        jsonDecode(source.cloud.files[lorebookPath]!) as Map<String, dynamic>;
    final items = (cloudData['items'] as List).cast<Map<String, dynamic>>();
    final settings = items.single['settings'] as Map<String, dynamic>;
    settings.remove('vectorizeAllEntries');
    final manifestPath = cloudPath('manifest', 'manifest');
    final manifest = SyncManifest.fromJson(
      jsonDecode(source.cloud.files[manifestPath]!) as Map<String, dynamic>,
    );
    final key = entryKey('lorebooks', 'lorebooks');
    source.cloud.files[lorebookPath] = jsonEncode(cloudData);
    source.cloud.files[manifestPath] = jsonEncode(
      manifest
          .copyWith(
            entries: {
              ...manifest.entries,
              key: manifest.entries[key]!.copyWith(
                hash: SyncSerialization.computeSyncHash(items),
              ),
            },
          )
          .toJson(includeLocalState: false),
    );

    final target = SyncWorld();
    target.cloud.files.addAll(source.cloud.files);
    await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
    target.cloud.downloadCalls.clear();
    final conflicts = <SyncConflict>[];
    final progress = <SyncProgress>[];
    await target.engine.pullEntities(
      onProgress: progress.add,
      onConflict: conflicts.add,
    );

    expect(conflicts, isEmpty);
    expect(progress.any((item) => item.message == 'Nothing to pull'), isTrue);
    expect(target.cloud.downloadCalls, [manifestPath]);
  });

  test('pull applies chat before its reconciliation state', () async {
    final reconciliationStates = FakeReconciliationStateStore();
    final world = SyncWorld(reconciliationStateStore: reconciliationStates);
    const sessionId = 'ordered-pull-session';
    const oldChat = ChatSession(
      id: sessionId,
      characterId: 'character',
      sessionIndex: 0,
      updatedAt: 1000,
      messages: [ChatMessage(id: 'a1', role: 'assistant', content: 'Opening')],
    );
    const cloudChat = ChatSession(
      id: sessionId,
      characterId: 'character',
      sessionIndex: 0,
      updatedAt: 2000,
      messages: [
        ChatMessage(id: 'a1', role: 'assistant', content: 'Opening'),
        ChatMessage(id: 'u1', role: 'user', content: 'Question'),
        ChatMessage(id: 'a2', role: 'assistant', content: 'Answer'),
      ],
    );
    await world.chats.put(oldChat);
    reconciliationStates.data[sessionId] = {
      'runs': [
        {'id': 'local-run', 'ordinal': 1},
      ],
      'collectors': <dynamic>[],
    };
    await world.engine.pushEntities(onProgress: (_) {});
    world.chats.putDelay = const Duration(milliseconds: 50);
    reconciliationStates.beforeMerge = (_) async {
      if (world.chats.data[sessionId]?.messages.length != 3) {
        throw StateError('Reconciliation saw a stale chat transcript');
      }
    };
    final statePayload = <String, dynamic>{
      'runs': [
        {'id': 'cloud-run', 'ordinal': 1},
      ],
      'collectors': <dynamic>[],
    };
    final chatEntry = SyncManifestEntry(
      type: 'chat',
      id: sessionId,
      path: cloudPath('chat', sessionId),
      // Chats keep seconds; the manifest carries them as milliseconds.
      updatedAt: timestampSecondsToMilliseconds(2000),
      hash: SyncSerialization.computeChatMetadataHash(
        const SessionMetadata(
          sessionId: sessionId,
          characterId: 'character',
          sessionIndex: 0,
          updatedAt: 2000,
          messageCount: 3,
          lastMessageContent: 'Answer',
          lastMessageTimestamp: 0,
        ),
      ),
    );
    final stateEntry = SyncManifestEntry(
      type: 'reconciliation_state',
      id: sessionId,
      path: cloudPath('reconciliation_state', sessionId),
      updatedAt: 2000,
      hash: SyncSerialization.computeSyncHash(statePayload),
    );
    final cloudManifest = SyncManifest(
      deviceId: 'cloud-device',
      createdAt: 1,
      lastSync: 2000,
      entries: {stateEntry.key: stateEntry, chatEntry.key: chatEntry},
    );
    world.cloud.files[stateEntry.path] = jsonEncode(statePayload);
    world.cloud.files[chatEntry.path] = jsonEncode(cloudChat.toJson());
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      cloudManifest.toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    expect(world.chats.data[sessionId], cloudChat);
    expect(reconciliationStates.data[sessionId], statePayload);
  });

  test('pull imports applied rewrite history after its owning chat', () async {
    final history = FakeRewriteJobHistoryStore();
    final world = SyncWorld(rewriteJobHistoryStore: history);
    const sessionId = 'rewrite-pull-session';
    final chat = makeChat(sessionId);
    final payload = fakeRewriteHistory(sessionId, ['applied-job']);
    history.beforeMerge = (id) async {
      if (world.chats.data[id] == null) {
        throw StateError('History imported before its owning chat');
      }
    };
    final chatEntry = SyncManifestEntry(
      type: 'chat',
      id: sessionId,
      path: cloudPath('chat', sessionId),
      updatedAt: 1000,
      hash: SyncSerialization.computeChatMetadataHash(
        SessionMetadata(
          sessionId: sessionId,
          characterId: chat.characterId,
          sessionIndex: chat.sessionIndex,
          updatedAt: chat.updatedAt,
          messageCount: 0,
          lastMessageContent: '',
          lastMessageTimestamp: 0,
        ),
      ),
    );
    final historyEntry = SyncManifestEntry(
      type: 'rewrite_job_history',
      id: sessionId,
      path: cloudPath('rewrite_job_history', sessionId),
      updatedAt: 1000,
      hash: SyncSerialization.computeSyncHash(payload),
    );
    world.cloud.files[chatEntry.path] = jsonEncode(chat.toJson());
    world.cloud.files[historyEntry.path] = jsonEncode(payload);
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        entries: {chatEntry.key: chatEntry, historyEntry.key: historyEntry},
      ).toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
    expect(
      (history.data[sessionId]!['jobs'] as List).single['id'],
      'applied-job',
    );
    final accepted = await world.manifestProvider.readLocalManifest();
    expect(accepted.entries[historyEntry.key]?.hash, historyEntry.hash);
    world.cloud.downloadCalls.clear();
    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
    expect(world.cloud.downloadCalls, [cloudPath('manifest', 'manifest')]);
  });

  test(
    'pull restores a deleted chat and its rewrite history together',
    () async {
      const sessionId = 'deleted-then-restored-rewrite-session';
      final sourceHistory = FakeRewriteJobHistoryStore();
      final source = SyncWorld(rewriteJobHistoryStore: sourceHistory);
      await source.chats.put(makeChat(sessionId));
      sourceHistory.data[sessionId] = fakeRewriteHistory(sessionId, [
        'applied-job',
      ]);
      await source.engine.pushEntities(onProgress: (_) {});

      final targetHistory = FakeRewriteJobHistoryStore();
      final target = SyncWorld(rewriteJobHistoryStore: targetHistory);
      target.cloud.files.addAll(source.cloud.files);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'gz_sync_deleted_entries',
        jsonEncode([
          {'type': 'chat', 'id': sessionId},
        ]),
      );
      expect(
        await target.manifestProvider.isDeleted('chat', sessionId),
        isTrue,
      );

      await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(target.chats.data, contains(sessionId));
      expect((targetHistory.data[sessionId]!['jobs'] as List), hasLength(1));
      expect(
        await target.manifestProvider.isDeleted('chat', sessionId),
        isFalse,
      );
    },
  );

  test(
    'pull restores previously accepted reconciliation after chat deletion',
    () async {
      const sessionId = 'deleted-then-restored-reconciliation-session';
      final state = FakeReconciliationStateStore();
      final world = SyncWorld(reconciliationStateStore: state);
      await world.chats.put(makeChat(sessionId));
      final payload = <String, dynamic>{
        'runs': [
          {'id': 'accepted-run', 'ordinal': 1},
        ],
        'collectors': <dynamic>[],
      };
      state.data[sessionId] = payload;
      await world.engine.pushEntities(onProgress: (_) {});
      await world.chats.delete(sessionId);
      state.data.remove(sessionId);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'gz_sync_deleted_entries',
        jsonEncode([
          {'type': 'chat', 'id': sessionId},
        ]),
      );

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(world.chats.data, contains(sessionId));
      expect(state.data[sessionId], payload);
      expect(
        await world.manifestProvider.isDeleted('chat', sessionId),
        isFalse,
      );
    },
  );

  test(
    'pull repairs reconciliation missing after an earlier chat restoration',
    () async {
      const sessionId = 'previously-skipped-reconciliation-session';
      final state = FakeReconciliationStateStore();
      final world = SyncWorld(reconciliationStateStore: state);
      await world.chats.put(makeChat(sessionId));
      final payload = <String, dynamic>{
        'runs': [
          {'id': 'cloud-run', 'ordinal': 1},
        ],
        'collectors': <dynamic>[],
      };
      state.data[sessionId] = payload;
      await world.engine.pushEntities(onProgress: (_) {});
      state.data.remove(sessionId);

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(state.data[sessionId], payload);
      final repaired = await world.manifestProvider.readLocalManifest();
      expect(
        repaired.acceptedLocalHashes,
        isNot(contains(entryKey('reconciliation_state', sessionId))),
      );
    },
  );

  test(
    'push repairs reconciliation missing after an earlier chat restoration',
    () async {
      const sessionId = 'push-repairs-previously-skipped-state';
      final state = FakeReconciliationStateStore();
      final world = SyncWorld(reconciliationStateStore: state);
      await world.chats.put(makeChat(sessionId));
      final payload = <String, dynamic>{
        'runs': [
          {'id': 'cloud-run', 'ordinal': 1},
        ],
        'collectors': <dynamic>[],
      };
      state.data[sessionId] = payload;
      await world.engine.pushEntities(onProgress: (_) {});
      state.data.remove(sessionId);

      await world.engine.pushEntities(onProgress: (_) {});

      expect(state.data[sessionId], payload);
      final cloudManifest = SyncManifest.fromJson(
        jsonDecode(world.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(
        cloudManifest
            .entries[entryKey('reconciliation_state', sessionId)]
            ?.hash,
        SyncSerialization.computeSyncHash(payload),
      );
    },
  );

  test(
    'pull restores previously accepted lorebook overlays after chat deletion',
    () async {
      const sessionId = 'deleted-then-restored-overlay-session';
      final overlays = FakeSessionLorebookOverlayStore();
      final world = SyncWorld(sessionLorebookOverlayStore: overlays);
      await world.chats.put(makeChat(sessionId));
      final payload = <String, dynamic>{
        '__sessionLorebookOverlays': true,
        'schemaVersion': 1,
        'sessionId': sessionId,
        'overlays': <dynamic>[],
      };
      overlays.data[sessionId] = payload;
      await world.engine.pushEntities(onProgress: (_) {});
      await world.chats.delete(sessionId);
      overlays.data.remove(sessionId);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'gz_sync_deleted_entries',
        jsonEncode([
          {'type': 'chat', 'id': sessionId},
        ]),
      );

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(world.chats.data, contains(sessionId));
      expect(overlays.data[sessionId], payload);
      final repaired = await world.manifestProvider.readLocalManifest();
      expect(
        repaired.acceptedLocalHashes,
        isNot(contains(entryKey('session_lorebook_overlays', sessionId))),
      );
    },
  );

  test(
    'pull repairs lorebook overlays missing after an earlier chat restoration',
    () async {
      const sessionId = 'previously-skipped-overlay-session';
      final overlays = FakeSessionLorebookOverlayStore();
      final world = SyncWorld(sessionLorebookOverlayStore: overlays);
      await world.chats.put(makeChat(sessionId));
      final payload = <String, dynamic>{
        '__sessionLorebookOverlays': true,
        'schemaVersion': 1,
        'sessionId': sessionId,
        'overlays': <dynamic>[],
      };
      overlays.data[sessionId] = payload;
      await world.engine.pushEntities(onProgress: (_) {});
      overlays.data.remove(sessionId);

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(overlays.data[sessionId], payload);
    },
  );

  for (final pending in [false, true]) {
    test(
      '${pending ? 'pending pull' : 'pull'} skips an extra read of current overlays',
      () async {
        const sessionId = 'current-overlay-session';
        final overlays = FakeSessionLorebookOverlayStore();
        final world = SyncWorld(sessionLorebookOverlayStore: overlays);
        await world.chats.put(makeChat(sessionId));
        const payload = <String, dynamic>{
          '__sessionLorebookOverlays': true,
          'schemaVersion': 1,
          'sessionId': sessionId,
          'overlays': <dynamic>[],
        };
        overlays.data[sessionId] = payload;
        await world.engine.pushEntities(onProgress: (_) {});
        overlays.reads = 0;
        world.cloud.downloadCalls.clear();
        if (pending) {
          await world.engine.applyPendingPull(onProgress: (_) {});
        } else {
          await world.engine.pullEntities(
            onProgress: (_) {},
            onConflict: (conflict) => fail('Unexpected conflict: $conflict'),
          );
        }

        // Both manifest builds still read live data. Comparison itself does not
        // need a third payload read solely to check whether the row exists.
        expect(overlays.reads, 2);
        expect(overlays.data[sessionId], payload);
        expect(world.cloud.downloadCalls, [cloudPath('manifest', 'manifest')]);
      },
    );
  }

  test('nothing-to-pull finalization sees a late edit and deletion', () async {
    const keptId = 'edited-overlay-session';
    const removedId = 'removed-overlay-session';
    final overlays = FakeSessionLorebookOverlayStore();
    final world = SyncWorld(sessionLorebookOverlayStore: overlays);
    for (final id in [keptId, removedId]) {
      await world.chats.put(makeChat(id));
      overlays.data[id] = {
        '__sessionLorebookOverlays': true,
        'schemaVersion': 1,
        'sessionId': id,
        'overlays': <dynamic>[],
      };
    }
    await world.engine.pushEntities(onProgress: (_) {});
    final edited = {
      ...overlays.data[keptId]!,
      'overlays': [
        {'content': 'local edit'},
      ],
    };
    final prefs = await SharedPreferences.getInstance();
    world.manifestProvider.beforeBuild = (applyAcceptedHashes) async {
      if (applyAcceptedHashes) return;
      overlays.data[keptId] = edited;
      overlays.data.remove(removedId);
      await prefs.setString(
        'gz_sync_deleted_entries',
        jsonEncode([
          {'type': 'session_lorebook_overlays', 'id': removedId},
        ]),
      );
    };

    await world.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (conflict) => fail('Unexpected conflict: $conflict'),
    );

    final finalManifest = await world.manifestProvider.readLocalManifest();
    final keptKey = entryKey('session_lorebook_overlays', keptId);
    final removedKey = entryKey('session_lorebook_overlays', removedId);
    expect(
      finalManifest.entries[keptKey]!.hash,
      SyncSerialization.computeSyncHash(edited),
    );
    expect(finalManifest.entries[removedKey]!.deleted, isTrue);
    expect(finalManifest.acceptedLocalHashes, isNot(contains(keptKey)));
  });

  test('push-first unions cloud and local rewrite history', () async {
    const sessionId = 'rewrite-union-session';
    final sourceHistory = FakeRewriteJobHistoryStore();
    final source = SyncWorld(rewriteJobHistoryStore: sourceHistory);
    await source.chats.put(makeChat(sessionId));
    sourceHistory.data[sessionId] = fakeRewriteHistory(sessionId, [
      'cloud-job',
    ]);
    await source.engine.pushEntities(onProgress: (_) {});

    final targetHistory = FakeRewriteJobHistoryStore();
    final target = SyncWorld(rewriteJobHistoryStore: targetHistory);
    target.cloud.files.addAll(source.cloud.files);
    await target.chats.put(makeChat(sessionId));
    targetHistory.data[sessionId] = fakeRewriteHistory(sessionId, [
      'local-job',
    ]);
    await target.engine.pushEntities(onProgress: (_) {});

    final path = cloudPath('rewrite_job_history', sessionId);
    expect(
      (jsonDecode(target.cloud.files[path]!)['jobs'] as List).map(
        (job) => job['id'],
      ),
      ['cloud-job', 'local-job'],
    );
    expect((targetHistory.data[sessionId]!['jobs'] as List), hasLength(2));
    expect(
      target.cloud.downloadCalls.where((call) => call == path),
      hasLength(1),
    );
  });

  test(
    'push-first refuses cloud-only rewrite history of a different fork',
    () async {
      const id = 'legacy_1';
      final cloud = FakeCloudAdapter();
      final sourceHistory = FakeRewriteJobHistoryStore();
      final source = SyncWorld(
        cloudAdapter: cloud,
        rewriteJobHistoryStore: sourceHistory,
      );
      final ordinary = makeChat(id, index: 1);
      await source.chats.put(
        ordinary.copyWith(
          sessionVars: {SessionBranchIdentity.forkInstanceKey: 'a' * 32},
        ),
      );
      sourceHistory.data[id] = fakeRewriteHistory(id, ['cloud-job']);
      await source.engine.pushEntities(onProgress: (_) {});

      final targetHistory = FakeRewriteJobHistoryStore();
      final target = SyncWorld(
        cloudAdapter: cloud,
        rewriteJobHistoryStore: targetHistory,
      );
      await target.chats.put(ordinary);
      await expectLater(
        target.engine.pushEntities(onProgress: (_) {}),
        throwsStateError,
      );
      expect(targetHistory.data, isEmpty);
      expect(target.chats.data[id], ordinary);
    },
  );

  /// One chat whose published history is one job behind the local one and
  /// whose published file is already the local copy: a push uploaded the
  /// file and stopped before the manifest that describes it.
  Future<({SyncWorld world, FakeRewriteJobHistoryStore history, String path})>
  interruptedHistoryPublication() async {
    const sessionId = 'rewrite-interrupted-session';
    final history = FakeRewriteJobHistoryStore();
    final world = SyncWorld(rewriteJobHistoryStore: history);
    await world.chats.put(makeChat(sessionId));
    history.data[sessionId] = fakeRewriteHistory(sessionId, ['first-job']);
    await world.engine.pushEntities(onProgress: (_) {});

    final manifestPath = cloudPath('manifest', 'manifest');
    final path = cloudPath('rewrite_job_history', sessionId);
    history.data[sessionId] = fakeRewriteHistory(sessionId, [
      'first-job',
      'next-job',
    ]);
    world.cloud.uploadFailures.add(manifestPath);
    await expectLater(
      world.engine.pushEntities(onProgress: (_) {}),
      throwsA(anything),
    );
    world.cloud.uploadFailures.clear();
    final published = SyncManifest.fromJson(
      jsonDecode(world.cloud.files[manifestPath]!) as Map<String, dynamic>,
    );
    final stale =
        published.entries[entryKey('rewrite_job_history', sessionId)]!;
    expect(
      (jsonDecode(world.cloud.files[path]!)['jobs'] as List),
      hasLength(2),
    );
    expect(
      stale.hash,
      isNot(SyncSerialization.computeSyncHash(history.data[sessionId])),
    );
    return (world: world, history: history, path: path);
  }

  test(
    'a push stopped before its manifest does not block the next push',
    () async {
      final setup = await interruptedHistoryPublication();
      await setup.world.engine.pushEntities(onProgress: (_) {});

      final published = SyncManifest.fromJson(
        jsonDecode(setup.world.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(
        published
            .entries[entryKey(
              'rewrite_job_history',
              'rewrite-interrupted-session',
            )]!
            .hash,
        SyncSerialization.computeSyncHash(
          setup.history.data['rewrite-interrupted-session'],
        ),
      );
      expect(
        setup.history.data['rewrite-interrupted-session']!['jobs'],
        hasLength(2),
      );
    },
  );

  test(
    'a pull over a push stopped before its manifest keeps the local jobs',
    () async {
      final setup = await interruptedHistoryPublication();
      await setup.world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (_) {},
      );
      expect(
        setup.history.data['rewrite-interrupted-session']!['jobs'],
        hasLength(2),
      );
      await setup.world.engine.pushEntities(onProgress: (_) {});
      final published = SyncManifest.fromJson(
        jsonDecode(setup.world.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(
        published
            .entries[entryKey(
              'rewrite_job_history',
              'rewrite-interrupted-session',
            )]!
            .hash,
        SyncSerialization.computeSyncHash(
          setup.history.data['rewrite-interrupted-session'],
        ),
      );
    },
  );

  test('a published history equal to neither side is still refused', () async {
    final setup = await interruptedHistoryPublication();
    setup.world.cloud.files[setup.path] = jsonEncode(
      fakeRewriteHistory('rewrite-interrupted-session', ['stranger-job']),
    );
    await expectLater(
      setup.world.engine.pushEntities(onProgress: (_) {}),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'Rewrite history cloud hash mismatch: '
              'rewrite_job_history:rewrite-interrupted-session',
        ),
      ),
    );
    expect(
      setup.history.data['rewrite-interrupted-session']!['jobs'],
      hasLength(2),
    );
  });

  test('pull unions local history and next push publishes both jobs', () async {
    const sessionId = 'rewrite-pull-union-session';
    final sourceHistory = FakeRewriteJobHistoryStore();
    final source = SyncWorld(rewriteJobHistoryStore: sourceHistory);
    await source.chats.put(makeChat(sessionId));
    sourceHistory.data[sessionId] = fakeRewriteHistory(sessionId, [
      'cloud-job',
    ]);
    await source.engine.pushEntities(onProgress: (_) {});

    final targetHistory = FakeRewriteJobHistoryStore();
    final target = SyncWorld(rewriteJobHistoryStore: targetHistory);
    target.cloud.files.addAll(source.cloud.files);
    await target.chats.put(makeChat(sessionId));
    targetHistory.data[sessionId] = fakeRewriteHistory(sessionId, [
      'local-job',
    ]);
    final conflicts = <SyncConflict>[];
    await target.engine.pullEntities(
      onProgress: (_) {},
      onConflict: conflicts.add,
    );
    expect(conflicts, isEmpty);
    expect((targetHistory.data[sessionId]!['jobs'] as List), hasLength(2));
    await target.engine.pushEntities(onProgress: (_) {});
    expect(
      (jsonDecode(
                target.cloud.files[cloudPath(
                  'rewrite_job_history',
                  sessionId,
                )]!,
              )['jobs']
              as List)
          .map((job) => job['id']),
      ['cloud-job', 'local-job'],
    );
  });

  test(
    'deleted chat is not resurrected by orphaned cloud rewrite history',
    () async {
      const sessionId = 'removed-rewrite-session';
      final history = FakeRewriteJobHistoryStore();
      final world = SyncWorld(rewriteJobHistoryStore: history);
      final payload = fakeRewriteHistory(sessionId, ['old-job']);
      final historyEntry = SyncManifestEntry(
        type: 'rewrite_job_history',
        id: sessionId,
        path: cloudPath('rewrite_job_history', sessionId),
        updatedAt: 1000,
        hash: SyncSerialization.computeSyncHash(payload),
      );
      final chatEntry = SyncManifestEntry(
        type: 'chat',
        id: sessionId,
        path: cloudPath('chat', sessionId),
        updatedAt: 2000,
        hash: '',
        deleted: true,
      );
      world.cloud.files[historyEntry.path] = jsonEncode(payload);
      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        SyncManifest(
          deviceId: 'cloud',
          createdAt: 1,
          entries: {chatEntry.key: chatEntry, historyEntry.key: historyEntry},
        ).toJson(),
      );

      await world.engine.pushEntities(onProgress: (_) {});
      expect(world.chats.data, isEmpty);
      expect(history.data, isEmpty);
      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
      expect(world.chats.data, isEmpty);
      expect(history.data, isEmpty);
    },
  );

  test('push rejects a tampered rewrite history payload', () async {
    const sessionId = 'tampered-rewrite-session';
    final sourceHistory = FakeRewriteJobHistoryStore();
    final source = SyncWorld(rewriteJobHistoryStore: sourceHistory);
    await source.chats.put(makeChat(sessionId));
    sourceHistory.data[sessionId] = fakeRewriteHistory(sessionId, ['original']);
    await source.engine.pushEntities(onProgress: (_) {});

    final targetHistory = FakeRewriteJobHistoryStore();
    final target = SyncWorld(rewriteJobHistoryStore: targetHistory);
    target.cloud.files.addAll(source.cloud.files);
    target.cloud.files[cloudPath('rewrite_job_history', sessionId)] =
        jsonEncode(fakeRewriteHistory(sessionId, ['tampered']));
    await target.chats.put(makeChat(sessionId));
    await expectLater(
      target.engine.pushEntities(onProgress: (_) {}),
      throwsStateError,
    );
    expect(targetHistory.data, isEmpty);
  });

  test(
    'push does not restore a missing local chat from cloud history',
    () async {
      const sessionId = 'cloud-only-rewrite-session';
      final sourceHistory = FakeRewriteJobHistoryStore();
      final source = SyncWorld(rewriteJobHistoryStore: sourceHistory);
      await source.chats.put(makeChat(sessionId));
      sourceHistory.data[sessionId] = fakeRewriteHistory(sessionId, [
        'old-job',
      ]);
      await source.engine.pushEntities(onProgress: (_) {});

      final targetHistory = FakeRewriteJobHistoryStore();
      final target = SyncWorld(rewriteJobHistoryStore: targetHistory);
      target.cloud.files.addAll(source.cloud.files);
      await target.engine.pushEntities(onProgress: (_) {});

      expect(target.chats.data, isEmpty);
      expect(targetHistory.data, isEmpty);
      final pushedManifest = SyncManifest.fromJson(
        jsonDecode(target.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(pushedManifest.entries, contains(entryKey('chat', sessionId)));
      expect(
        pushedManifest.entries,
        contains(entryKey('rewrite_job_history', sessionId)),
      );
      await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
      expect(target.chats.data, contains(sessionId));
      expect((targetHistory.data[sessionId]!['jobs'] as List), hasLength(1));
    },
  );

  test('push-first unions cloud and local memory event registries', () async {
    const sessionId = 'registry-union-session';
    final sourceRegistry = FakeMemoryEventRegistryStore();
    final source = SyncWorld(memoryEventRegistryStore: sourceRegistry);
    await source.chats.put(makeChat(sessionId));
    sourceRegistry.data[sessionId] = fakeMemoryEventRegistry(sessionId, [
      'cloud-event',
    ]);
    await source.engine.pushEntities(onProgress: (_) {});

    final targetRegistry = FakeMemoryEventRegistryStore();
    final target = SyncWorld(memoryEventRegistryStore: targetRegistry);
    target.cloud.files.addAll(source.cloud.files);
    await target.chats.put(makeChat(sessionId));
    targetRegistry.data[sessionId] = fakeMemoryEventRegistry(sessionId, [
      'local-event',
    ]);

    await target.engine.pushEntities(onProgress: (_) {});

    final path = (await target.manifestProvider.readLocalManifest())
        .entries[entryKey('memory_event_registry', sessionId)]!
        .path;
    expect(
      (jsonDecode(target.cloud.files[path]!)['events'] as List).map(
        (event) => event['id'],
      ),
      ['cloud-event', 'local-event'],
    );
    expect(
      target.cloud.ensuredFolders,
      contains('$cloudBase/memory_event_registry'),
    );
  });

  test(
    'independent canonical forks sync and delete by ID without registries',
    () async {
      const first = 'fork-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const second = 'fork-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final cloud = FakeCloudAdapter();
      final a = SyncWorld(cloudAdapter: cloud);
      final b = SyncWorld(cloudAdapter: cloud);
      final firstBook = makeMemoryBook(first);
      final secondBook = makeMemoryBook(second);
      await a.chats.put(makeChat(first, index: 2));
      await a.memoryBooks.put(firstBook);
      await b.chats.put(makeChat(second, index: 2));
      await b.memoryBooks.put(secondBook);
      await a.engine.pushEntities(onProgress: (_) {});
      final before = SyncManifest.fromJson(
        jsonDecode(cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      await b.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => fail(c.key),
      );
      expect(b.chats.data.values.map((chat) => chat.sessionIndex), [2, 2]);
      expect(b.memoryBooks.data, {first: firstBook, second: secondBook});
      await b.engine.pushEntities(onProgress: (_) {});
      await a.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => fail(c.key),
      );
      final after = SyncManifest.fromJson(
        jsonDecode(cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(
        after.entries[entryKey('chat', first)]!.hash,
        before.entries[entryKey('chat', first)]!.hash,
      );
      expect(
        after.entries[entryKey('chat', second)]!.hash,
        isNot(after.entries[entryKey('chat', first)]!.hash),
      );

      await b.sessionDeletions.deleteSession(first);
      await b.memoryBooks.deleteBySessionId(first);
      await SyncDeletionTracker.record('chat', first);
      await SyncDeletionTracker.record('memory_book', first);
      await b.engine.pushEntities(onProgress: (_) {});
      await a.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => fail(c.key),
      );
      expect(a.chats.data.keys, [second]);
      expect(a.memoryBooks.data[second], secondBook);
      expect(cloud.files, contains(cloudPath('chat', first)));
      expect(cloud.files, contains(cloudPath('memory_book', first)));
      final deleted = await b.manifestProvider.readLocalManifest();
      expect(deleted.entries[entryKey('chat', first)]!.deleted, isTrue);
      expect(deleted.entries, isNot(contains(entryKey('memory_book', first))));
      expect(cloud.files, contains(cloudPath('chat', second)));
      expect(cloud.files, contains(cloudPath('memory_book', second)));
    },
  );

  test(
    'push and pull refuse a colliding registry owner without replacing data',
    () async {
      const id = 'fork-collision';
      final chat = makeChat(id);
      final key = SessionBranchIdentity.forkInstanceKey;
      final source = SyncWorld(
        memoryEventRegistryStore: FakeMemoryEventRegistryStore(),
      );
      await source.chats.put(
        chat.copyWith(sessionVars: {key: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'}),
      );
      await source.engine.pushEntities(onProgress: (_) {});

      final registry = FakeMemoryEventRegistryStore();
      final target = SyncWorld(memoryEventRegistryStore: registry);
      final local = chat.copyWith(
        sessionVars: {key: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'},
      );
      await target.chats.put(local);
      final localRegistry = fakeMemoryEventRegistry(id, ['local-only']);
      registry.data[id] = localRegistry;
      target.cloud.files.addAll(source.cloud.files);
      final chatPath = cloudPath('chat', id);
      final cloudBefore = target.cloud.files[chatPath];
      await expectLater(
        target.engine.pushEntities(onProgress: (_) {}),
        throwsStateError,
      );
      expect(target.cloud.files[chatPath], cloudBefore);

      // The source now has its own registry, and both chats still share their
      // routing ID and metadata hash despite different fork instances.
      final chatEntry = (SyncManifest.fromJson(
        jsonDecode(source.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      )).entries[entryKey('chat', id)]!;
      final remoteRegistry = fakeMemoryEventRegistry(id, ['remote-only']);
      final registryEntry = SyncManifestEntry(
        type: 'memory_event_registry',
        id: id,
        path: cloudPath('memory_event_registry', id),
        updatedAt: 1000,
        hash: SyncSerialization.computeSyncHash(remoteRegistry),
      );
      target.cloud.files[registryEntry.path] = jsonEncode(remoteRegistry);
      target.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        SyncManifest(
          deviceId: 'other',
          createdAt: 1,
          entries: {chatEntry.key: chatEntry, registryEntry.key: registryEntry},
        ).toJson(),
      );
      await expectLater(
        target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {}),
        throwsStateError,
      );
      expect(target.chats.data[id], local);
      expect(registry.data[id], localRegistry);
    },
  );

  test(
    'draft owners without registries cannot mix books or apply an ambiguous tombstone',
    () async {
      const id = 'legacy_1';
      const marker = SessionBranchIdentity.forkInstanceKey;
      final cloud = FakeCloudAdapter();
      final a = SyncWorld(cloudAdapter: cloud);
      final b = SyncWorld(cloudAdapter: cloud);
      final initial = makeChat(id, index: 1);
      final local = initial.copyWith(sessionVars: {marker: 'b' * 32});
      await a.chats.put(initial.copyWith(sessionVars: {marker: 'a' * 32}));
      await a.memoryBooks.put(makeMemoryBook(id));
      await b.chats.put(local);
      await a.engine.pushEntities(onProgress: (_) {});
      await expectLater(
        b.engine.pushEntities(onProgress: (_) {}),
        throwsStateError,
      );
      await expectLater(
        b.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {}),
        throwsStateError,
      );
      expect(b.memoryBooks.data, isEmpty);

      final manifestPath = cloudPath('manifest', 'manifest');
      final manifest = SyncManifest.fromJson(
        jsonDecode(cloud.files[manifestPath]!) as Map<String, dynamic>,
      );
      final key = entryKey('chat', id);
      cloud.files[manifestPath] = jsonEncode(
        manifest
            .copyWith(
              entries: {
                ...manifest.entries,
                key: manifest.entries[key]!.copyWith(deleted: true),
              },
            )
            .toJson(),
      );
      await expectLater(
        b.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {}),
        throwsStateError,
      );
      expect(b.chats.data[id], local);
    },
  );

  test(
    'unmarked local chat cannot overwrite or import a marked cloud book',
    () async {
      const id = 'legacy_1';
      final cloud = FakeCloudAdapter();
      final a = SyncWorld(cloudAdapter: cloud);
      final b = SyncWorld(cloudAdapter: cloud);
      final ordinary = makeChat(id, index: 1);
      await a.chats.put(
        ordinary.copyWith(
          sessionVars: {SessionBranchIdentity.forkInstanceKey: 'a' * 32},
        ),
      );
      final cloudBook = makeMemoryBook(id).copyWith(
        entries: [const MemoryEntry(id: 'a', title: 'A', content: 'Cloud')],
      );
      await a.memoryBooks.put(cloudBook);
      await a.engine.pushEntities(onProgress: (_) {});
      await b.chats.put(ordinary);
      final localBook = makeMemoryBook(id);
      await b.memoryBooks.put(localBook);
      await expectLater(
        b.engine.pushEntities(onProgress: (_) {}),
        throwsStateError,
      );
      await expectLater(
        b.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {}),
        throwsStateError,
      );
      expect(b.memoryBooks.data[id], localBook);
      expect(b.chats.data[id], ordinary);
      expect(
        jsonDecode(cloud.files[cloudPath('memory_book', id)]!)['entries'],
        hasLength(1),
      );
    },
  );

  test(
    'unchanged ordinary chats and books need only the cloud manifest',
    () async {
      const id = 'ordinary_1';
      final world = SyncWorld();
      await world.chats.put(makeChat(id, index: 1));
      await world.memoryBooks.put(makeMemoryBook(id));
      await world.engine.pushEntities(onProgress: (_) {});
      world.cloud.downloadCalls.clear();
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => fail(c.key),
      );
      await world.engine.pushEntities(onProgress: (_) {});
      final manifestPath = cloudPath('manifest', 'manifest');
      expect(world.cloud.downloadCalls, [manifestPath, manifestPath]);
    },
  );

  for (final change in [
    'entry',
    'manifest missing',
    'owner missing',
    'owner payload',
    'book payload',
    'none',
  ]) {
    test('fork MemoryBook conflict rechecks $change', () async {
      const id = 'fork-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      final cloud = FakeCloudAdapter();
      final source = SyncWorld(cloudAdapter: cloud);
      final target = SyncWorld(cloudAdapter: cloud);
      final chat = makeChat(id, index: 1);
      final book = makeMemoryBook(id).copyWith(
        entries: [const MemoryEntry(id: 'a', title: 'A', content: 'Cloud')],
      );
      await source.chats.put(chat);
      await source.memoryBooks.put(book);
      await source.engine.pushEntities(onProgress: (_) {});
      await target.chats.put(chat);
      final localBook = makeMemoryBook(id, updatedAt: 2000000000);
      await target.memoryBooks.put(localBook);
      final baseline = await target.manifestProvider.buildLocalManifest();
      await target.manifestProvider.writeLocalManifest(
        baseline.copyWith(lastSync: 1),
      );
      final conflicts = <SyncConflict>[];
      await target.engine.pullEntities(
        onProgress: (_) {},
        onConflict: conflicts.add,
      );
      final conflict = conflicts.singleWhere((c) => c.type == 'memory_book');
      final manifestPath = cloudPath('manifest', 'manifest');
      final manifest = SyncManifest.fromJson(
        jsonDecode(cloud.files[manifestPath]!) as Map<String, dynamic>,
      );
      final ownerPath = cloudPath('chat', id);
      switch (change) {
        case 'entry':
          cloud.files[manifestPath] = jsonEncode(
            manifest
                .copyWith(
                  entries: {
                    ...manifest.entries,
                    conflict.key: conflict.cloudEntry.copyWith(
                      hash: 'different',
                    ),
                  },
                )
                .toJson(),
          );
        case 'manifest missing':
          cloud.files.remove(manifestPath);
        case 'owner missing':
          cloud.files.remove(ownerPath);
        case 'owner payload':
          cloud.files[ownerPath] = jsonEncode(
            chat.copyWith(sessionVars: {'hiddenChange': 'new'}).toJson(),
          );
        case 'book payload':
          cloud.files[conflict.cloudEntry.path] = jsonEncode(
            localBook.toJson(),
          );
      }
      if (change == 'none') {
        await target.engine.resolveConflict(conflict, 'cloud');
        final imported = target.memoryBooks.data[id]!.entries.single;
        expect(imported.id, book.entries.single.id);
        expect(imported.content, book.entries.single.content);
      } else {
        final before = (await target.manifestProvider.readLocalManifest())
            .toJson();
        await expectLater(
          target.engine.resolveConflict(conflict, 'cloud'),
          throwsA(anything),
        );
        await expectLater(
          target.engine.resolveConflict(conflict, 'local'),
          throwsA(anything),
        );
        await expectLater(
          target.engine.applyPendingPull(
            onProgress: (_) {},
            resolvedAsCloud: [conflict.key],
          ),
          throwsA(anything),
        );
        expect(target.memoryBooks.data[id], localBook);
        expect(
          (await target.manifestProvider.readLocalManifest()).toJson(),
          before,
        );
      }
    });
  }

  test('same-number fork labels distinguish identities without chat text', () {
    const first = 'fork-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const second = 'fork-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab';
    String label(String id) => SyncConflictDetector.getConflictName(
      'chat',
      {
        'sessionIndex': 1,
        'messages': ['Private transcript'],
        'sessionVars': {'sessionName': 'Private title'},
      },
      null,
      id,
      characterName: 'Character',
    );
    expect(label(first), contains(first));
    expect(label(second), contains(second));
    expect(label(first), isNot(label(second)));
    expect(label(first), isNot(contains('Private')));
  });

  test('pull imports a memory event registry after its owning chat', () async {
    const sessionId = 'registry-pull-session';
    final registry = FakeMemoryEventRegistryStore();
    Map<String, Set<String>>? reconciliation;
    final world = SyncWorld(
      memoryEventRegistryStore: registry,
      reconcileMemoryConsolidationJobs: (changes) async {
        reconciliation = changes;
      },
    );
    final chat = makeChat(sessionId);
    final payload = fakeMemoryEventRegistry(sessionId, ['cloud-event']);
    registry.beforeMerge = (id) async {
      if (world.chats.data[id] == null) {
        throw StateError('Registry imported before its owning chat');
      }
    };
    final chatEntry = SyncManifestEntry(
      type: 'chat',
      id: sessionId,
      path: cloudPath('chat', sessionId),
      updatedAt: 1000,
      hash: SyncSerialization.computeChatMetadataHash(
        SessionMetadata(
          sessionId: sessionId,
          characterId: chat.characterId,
          sessionIndex: chat.sessionIndex,
          updatedAt: chat.updatedAt,
          messageCount: 0,
          lastMessageContent: '',
          lastMessageTimestamp: 0,
        ),
      ),
    );
    final registryEntry = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: cloudPath('memory_event_registry', sessionId),
      updatedAt: 1000,
      hash: SyncSerialization.computeSyncHash(payload),
    );
    world.cloud.files[chatEntry.path] = jsonEncode(chat.toJson());
    world.cloud.files[registryEntry.path] = jsonEncode(payload);
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        entries: {chatEntry.key: chatEntry, registryEntry.key: registryEntry},
      ).toJson(),
    );
    final conflicts = <SyncConflict>[];

    await world.engine.pullEntities(
      onProgress: (_) {},
      onConflict: conflicts.add,
    );

    expect(conflicts, isEmpty);
    expect(world.chats.data, contains(sessionId));
    expect(
      (registry.data[sessionId]!['events'] as List).single['id'],
      'cloud-event',
    );
    expect(reconciliation?[sessionId], {'chat', 'memory_event_registry'});
  });

  test(
    'registry tombstone survives push and blocks stale resurrection',
    () async {
      const sessionId = 'registry-cleared-session';
      final oldPayload = fakeMemoryEventRegistry(sessionId, ['old-event']);
      final sourceRegistry = FakeMemoryEventRegistryStore();
      final source = SyncWorld(memoryEventRegistryStore: sourceRegistry);
      await source.chats.put(makeChat(sessionId));
      sourceRegistry.data[sessionId] = oldPayload;
      await source.engine.pushEntities(onProgress: (_) {});

      sourceRegistry.data.remove(sessionId);
      await SyncDeletionTracker.record('memory_event_registry', sessionId);
      await source.engine.pushEntities(onProgress: (_) {});
      final key = entryKey('memory_event_registry', sessionId);
      var cloudManifest = SyncManifest.fromJson(
        jsonDecode(source.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(cloudManifest.entries[key]?.deleted, isTrue);
      expect(
        source.cloud.files,
        isNot(contains(cloudPath('memory_event_registry', sessionId))),
      );

      final staleRegistry = FakeMemoryEventRegistryStore();
      final stale = SyncWorld(memoryEventRegistryStore: staleRegistry);
      stale.cloud.files.addAll(source.cloud.files);
      await stale.chats.put(makeChat(sessionId));
      staleRegistry.data[sessionId] = oldPayload;
      final oldEntry = SyncManifestEntry(
        type: 'memory_event_registry',
        id: sessionId,
        path: cloudPath('memory_event_registry', sessionId),
        updatedAt: 1,
        hash: SyncSerialization.computeSyncHash(oldPayload),
      );
      await stale.manifestProvider.writeLocalManifest(
        SyncManifest(
          deviceId: 'stale',
          createdAt: 1,
          entries: {oldEntry.key: oldEntry},
        ),
      );

      await stale.engine.pushEntities(onProgress: (_) {});

      expect(staleRegistry.data, isEmpty);
      cloudManifest = SyncManifest.fromJson(
        jsonDecode(stale.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(cloudManifest.entries[key]?.deleted, isTrue);
    },
  );

  test('first pull does not erase an unbased local registry', () async {
    const sessionId = 'unbased-registry-session';
    final registry = FakeMemoryEventRegistryStore();
    final world = SyncWorld(memoryEventRegistryStore: registry);
    await world.chats.put(makeChat(sessionId));
    registry.data[sessionId] = fakeMemoryEventRegistry(sessionId, [
      'local-event',
    ]);
    expect(
      (await world.manifestProvider.buildLocalManifest()).entries,
      contains(entryKey('memory_event_registry', sessionId)),
    );
    final tombstone = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: cloudPath('memory_event_registry', sessionId),
      updatedAt: 1000,
      hash: '',
      deleted: true,
    );
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        entries: {tombstone.key: tombstone},
      ).toJson(),
    );
    final conflicts = <SyncConflict>[];

    await world.engine.pullEntities(
      onProgress: (_) {},
      onConflict: conflicts.add,
    );

    expect(conflicts.map((conflict) => conflict.key), [tombstone.key]);
    expect(registry.data[sessionId], isNotNull);

    await world.engine.applyPendingPull(
      onProgress: (_) {},
      resolvedAsCloud: [tombstone.key],
    );

    expect(registry.data[sessionId], isNull);
    expect(
      (await world.manifestProvider.readLocalManifest())
          .entries[tombstone.key]
          ?.deleted,
      isTrue,
    );
  });

  test('divergent registry tombstone requires pull conflict', () async {
    const sessionId = 'divergent-registry-session';
    final previousPayload = fakeMemoryEventRegistry(sessionId, ['old-event']);
    final currentPayload = fakeMemoryEventRegistry(sessionId, ['new-event']);
    final registry = FakeMemoryEventRegistryStore();
    final world = SyncWorld(memoryEventRegistryStore: registry);
    await world.chats.put(makeChat(sessionId));
    registry.data[sessionId] = currentPayload;
    final previous = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: cloudPath('memory_event_registry', sessionId),
      updatedAt: 1,
      hash: SyncSerialization.computeSyncHash(previousPayload),
    );
    await world.manifestProvider.writeLocalManifest(
      SyncManifest(
        deviceId: 'local',
        createdAt: 1,
        lastSync: 1,
        entries: {previous.key: previous},
      ),
    );
    final tombstone = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: previous.path,
      updatedAt: 2000,
      hash: '',
      deleted: true,
    );
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        entries: {tombstone.key: tombstone},
      ).toJson(),
    );

    await expectLater(
      world.engine.pushEntities(onProgress: (_) {}),
      throwsA(isA<SyncPullRequiredBeforePush>()),
    );
    final conflicts = <SyncConflict>[];
    await world.engine.pullEntities(
      onProgress: (_) {},
      onConflict: conflicts.add,
    );

    expect(conflicts.map((conflict) => conflict.key), [tombstone.key]);
    expect(registry.data[sessionId], currentPayload);
  });

  test('failed registry tombstone deletion is not accepted', () async {
    const sessionId = 'registry-delete-failure-session';
    final payload = fakeMemoryEventRegistry(sessionId, ['local-event']);
    final registry = FakeMemoryEventRegistryStore()..failDelete = true;
    final world = SyncWorld(memoryEventRegistryStore: registry);
    await world.chats.put(makeChat(sessionId));
    registry.data[sessionId] = payload;
    final active = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: cloudPath('memory_event_registry', sessionId),
      updatedAt: 1,
      hash: SyncSerialization.computeSyncHash(payload),
    );
    await world.manifestProvider.writeLocalManifest(
      SyncManifest(
        deviceId: 'local',
        createdAt: 1,
        lastSync: 1,
        entries: {active.key: active},
      ),
    );
    final tombstone = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: active.path,
      updatedAt: 1000,
      hash: '',
      deleted: true,
    );
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        entries: {tombstone.key: tombstone},
      ).toJson(),
    );

    await expectLater(
      world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {}),
      throwsA(isA<SyncQueueAggregateError>()),
    );

    expect(registry.data[sessionId], payload);
    final retained =
        (await world.manifestProvider.readLocalManifest()).entries[active.key];
    expect(retained?.hash, active.hash);
    expect(retained?.deleted, isFalse);
  });

  test('local resolution replaces an unbased registry tombstone', () async {
    const sessionId = 'registry-local-winner-session';
    final payload = fakeMemoryEventRegistry(sessionId, ['local-event']);
    final registry = FakeMemoryEventRegistryStore();
    final world = SyncWorld(memoryEventRegistryStore: registry);
    await world.chats.put(makeChat(sessionId));
    registry.data[sessionId] = payload;
    final tombstone = SyncManifestEntry(
      type: 'memory_event_registry',
      id: sessionId,
      path: cloudPath('memory_event_registry', sessionId),
      updatedAt: 1000,
      hash: '',
      deleted: true,
    );
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        entries: {tombstone.key: tombstone},
      ).toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
    var failManifestWrite = true;
    world.manifestProvider.beforeWrite = (_) async {
      if (failManifestWrite) throw StateError('Manifest write interrupted');
    };
    await expectLater(
      world.engine.applyPendingPull(
        onProgress: (_) {},
        resolvedAsCloud: const [],
      ),
      throwsStateError,
    );
    expect(
      (await world.manifestProvider.readLocalManifest()).entries[tombstone.key],
      isNull,
    );
    failManifestWrite = false;
    await world.engine.applyPendingPull(
      onProgress: (_) {},
      resolvedAsCloud: const [],
      pushLocalChanges: true,
    );

    expect(registry.data[sessionId], payload);
    final cloudManifest = SyncManifest.fromJson(
      jsonDecode(world.cloud.files[cloudPath('manifest', 'manifest')]!)
          as Map<String, dynamic>,
    );
    final published = cloudManifest.entries[tombstone.key];
    expect(published?.deleted, isFalse);
    expect(published?.hash, SyncSerialization.computeSyncHash(payload));
    expect(world.cloud.files[published!.path], jsonEncode(payload));
  });

  test('runtime clear records a memory event registry tombstone', () async {
    await SyncDeletionTracker.recordSessionRuntimeClear('cleared-session');
    final prefs = await SharedPreferences.getInstance();
    final deleted =
        (jsonDecode(prefs.getString('gz_sync_deleted_entries')!) as List)
            .cast<Map<String, dynamic>>();

    expect(
      deleted,
      contains(
        predicate<Map<String, dynamic>>(
          (row) =>
              row['type'] == 'memory_event_registry' &&
              row['id'] == 'cleared-session',
        ),
      ),
    );
  });

  test('pull reconciles touched sessions after primary entities', () async {
    final seen = <Set<String>>[];
    late final SyncWorld world;
    world = SyncWorld(
      reconcilePulledSessions: (ids) async {
        seen.add(Set.of(ids));
        if (!world.chats.data.containsKey('session')) {
          throw StateError('Reconciliation ran before chat apply');
        }
      },
    );
    const chat = ChatSession(
      id: 'session',
      characterId: 'character',
      sessionIndex: 0,
      updatedAt: 2000,
    );
    final entry = SyncManifestEntry(
      type: 'chat',
      id: chat.id,
      path: cloudPath('chat', chat.id),
      updatedAt: chat.updatedAt,
      hash: SyncSerialization.computeChatMetadataHash(
        const SessionMetadata(
          sessionId: 'session',
          characterId: 'character',
          sessionIndex: 0,
          updatedAt: 2000,
          messageCount: 0,
          lastMessageContent: '',
          lastMessageTimestamp: 0,
        ),
      ),
    );
    final manifest = SyncManifest(
      deviceId: 'cloud',
      createdAt: 1,
      entries: {entry.key: entry},
    );
    world.cloud.files[entry.path] = jsonEncode(chat.toJson());
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      manifest.toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    expect(seen, [
      {'session'},
    ]);
  });

  test('pull applies chat before session lorebook overlays', () async {
    final overlays = FakeSessionLorebookOverlayStore();
    final world = SyncWorld(sessionLorebookOverlayStore: overlays);
    const sessionId = 'overlay-pull-session';
    const cloudChat = ChatSession(
      id: sessionId,
      characterId: 'character',
      sessionIndex: 0,
      updatedAt: 2000,
    );
    final overlayPayload = <String, dynamic>{
      '__sessionLorebookOverlays': true,
      'schemaVersion': 1,
      'sessionId': sessionId,
      'overlays': <dynamic>[],
    };
    overlays.beforeApply = (_) async {
      if (world.chats.data[sessionId] != cloudChat) {
        throw StateError('Lorebook overlay saw a stale owning chat');
      }
    };
    final chatEntry = SyncManifestEntry(
      type: 'chat',
      id: sessionId,
      path: cloudPath('chat', sessionId),
      updatedAt: 2000,
      hash: SyncSerialization.computeChatMetadataHash(
        const SessionMetadata(
          sessionId: sessionId,
          characterId: 'character',
          sessionIndex: 0,
          updatedAt: 2000,
          messageCount: 0,
          lastMessageContent: '',
          lastMessageTimestamp: 0,
        ),
      ),
    );
    final overlayEntry = SyncManifestEntry(
      type: 'session_lorebook_overlays',
      id: sessionId,
      path: cloudPath('session_lorebook_overlays', sessionId),
      updatedAt: 2000,
      hash: SyncSerialization.computeSyncHash(overlayPayload),
    );
    final cloudManifest = SyncManifest(
      deviceId: 'cloud-device',
      createdAt: 1,
      lastSync: 2000,
      entries: {overlayEntry.key: overlayEntry, chatEntry.key: chatEntry},
    );
    world.cloud.files[overlayEntry.path] = jsonEncode(overlayPayload);
    world.cloud.files[chatEntry.path] = jsonEncode(cloudChat.toJson());
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      cloudManifest.toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    expect(overlays.data[sessionId], overlayPayload);
  });

  test(
    'Push pre-merges cloud-only reconciliation state before rebuilding manifest',
    () async {
      final reconciliationStates = FakeReconciliationStateStore();
      final world = SyncWorld(reconciliationStateStore: reconciliationStates);
      const sessionId = 'cloud-only-session';
      const chat = ChatSession(
        id: sessionId,
        characterId: 'cloud-character',
        sessionIndex: 0,
        updatedAt: 1000,
      );
      final payload = <String, dynamic>{
        'runs': [
          {'id': 'cloud-run', 'ordinal': 1},
        ],
        'collectors': <dynamic>[],
      };
      final entry = SyncManifestEntry(
        type: 'reconciliation_state',
        id: sessionId,
        path: cloudPath('reconciliation_state', sessionId),
        updatedAt: 1000,
        hash: SyncSerialization.computeSyncHash(payload),
      );
      final chatEntry = SyncManifestEntry(
        type: 'chat',
        id: sessionId,
        path: cloudPath('chat', sessionId),
        updatedAt: 1000,
        hash: SyncSerialization.computeChatMetadataHash(
          const SessionMetadata(
            sessionId: sessionId,
            characterId: 'cloud-character',
            sessionIndex: 0,
            updatedAt: 1000,
            messageCount: 0,
            lastMessageContent: '',
            lastMessageTimestamp: 0,
          ),
        ),
      );
      final cloudManifest = SyncManifest(
        deviceId: 'cloud-device',
        createdAt: 1,
        lastSync: 1000,
        entries: {chatEntry.key: chatEntry, entry.key: entry},
      );
      world.cloud.files[chatEntry.path] = jsonEncode(chat.toJson());
      world.cloud.files[entry.path] = jsonEncode(payload);
      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );

      expect(await reconciliationStates.getAllSessionIds(), isEmpty);

      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        await reconciliationStates.getBySessionId(sessionId),
        equals(payload),
      );
      expect(jsonDecode(world.cloud.files[entry.path]!), equals(payload));
      final uploadedManifest = SyncManifest.fromJson(
        jsonDecode(world.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(uploadedManifest.entries[entry.key]?.hash, entry.hash);
    },
  );

  test(
    'normalized reconciliation state does not repeat on the next pull',
    () async {
      final reconciliationStates = FakeReconciliationStateStore()
        ..discardCollectors = true;
      final world = SyncWorld(reconciliationStateStore: reconciliationStates);
      const sessionId = 'normalized-session';
      final payload = <String, dynamic>{
        'runs': [
          {'id': 'cloud-run', 'ordinal': 1},
        ],
        'collectors': [
          {'id': 'stale-collector'},
        ],
      };
      final entry = SyncManifestEntry(
        type: 'reconciliation_state',
        id: sessionId,
        path: cloudPath('reconciliation_state', sessionId),
        updatedAt: 1000,
        hash: SyncSerialization.computeSyncHash(payload),
      );
      final cloudManifest = SyncManifest(
        deviceId: 'cloud-device',
        createdAt: 1,
        lastSync: 1000,
        entries: {entry.key: entry},
      );
      world.cloud.files[entry.path] = jsonEncode(payload);
      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
      final acceptedManifest = await world.manifestProvider.readLocalManifest();
      expect(acceptedManifest.entries[entry.key]?.hash, entry.hash);
      final progress = <SyncProgress>[];
      await world.engine.pullEntities(
        onProgress: progress.add,
        onConflict: (_) {},
      );

      expect(progress.any((item) => item.message == 'Nothing to pull'), isTrue);
      expect(reconciliationStates.data[sessionId]!['collectors'], isEmpty);
    },
  );

  for (final operation in ['pull', 'pending pull', 'push']) {
    test(
      '$operation retries reconciliation accepted by the old importer',
      () async {
        const sessionId = 'partially-restored-session';
        final states = FakeReconciliationStateStore()..discardCollectors = true;
        final world = SyncWorld(reconciliationStateStore: states);
        await world.chats.put(makeChat(sessionId, charId: 'character'));
        final payload = <String, dynamic>{
          'runs': [
            {'id': 'cloud-run', 'ordinal': 1},
          ],
          'collectors': [
            {'id': 'cloud-collector'},
          ],
        };
        final entry = SyncManifestEntry(
          type: 'reconciliation_state',
          id: sessionId,
          path: cloudPath('reconciliation_state', sessionId),
          updatedAt: 1000,
          hash: SyncSerialization.computeSyncHash(payload),
        );
        final manifest = SyncManifest(
          deviceId: 'cloud-device',
          createdAt: 1,
          lastSync: 1000,
          entries: {entry.key: entry},
        );
        world.cloud.files[entry.path] = jsonEncode(payload);
        world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
          manifest.toJson(),
        );
        await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
        final accepted = await world.manifestProvider.readLocalManifest();
        expect(accepted.acceptedLocalHashes[entry.key], isNotEmpty);
        await world.manifestProvider.writeLocalManifest(
          accepted.copyWith(version: 15),
        );
        states.discardCollectors = false;

        Future<void> sync() => switch (operation) {
          'push' => world.engine.pushEntities(onProgress: (_) {}),
          'pending pull' => world.engine.applyPendingPull(onProgress: (_) {}),
          _ => world.engine.pullEntities(
            onProgress: (_) {},
            onConflict: (_) {},
          ),
        };
        await sync();

        expect(states.data[sessionId]!['collectors'], payload['collectors']);
        final repaired = await world.manifestProvider.readLocalManifest();
        expect(repaired.version, SyncManifest.currentVersion);
        world.cloud.downloadCalls.clear();
        await sync();
        expect(world.cloud.downloadCalls, isNot(contains(entry.path)));
      },
    );
  }

  test(
    'reconciliation state normalized to empty does not repeat on next pull',
    () async {
      final reconciliationStates = FakeReconciliationStateStore()
        ..discardAll = true;
      final world = SyncWorld(reconciliationStateStore: reconciliationStates);
      const sessionId = 'discarded-session';
      const chat = ChatSession(
        id: sessionId,
        characterId: 'character',
        sessionIndex: 0,
        updatedAt: 1000,
      );
      await world.chats.put(chat);
      final payload = <String, dynamic>{
        'runs': [
          {'id': 'malformed-cloud-run', 'ordinal': 1},
        ],
      };
      final entry = SyncManifestEntry(
        type: 'reconciliation_state',
        id: sessionId,
        path: cloudPath('reconciliation_state', sessionId),
        updatedAt: 1000,
        hash: SyncSerialization.computeSyncHash(payload),
      );
      final cloudManifest = SyncManifest(
        deviceId: 'cloud-device',
        createdAt: 1,
        lastSync: 1000,
        entries: {entry.key: entry},
      );
      world.cloud.files[entry.path] = jsonEncode(payload);
      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
      final accepted = await world.manifestProvider.readLocalManifest();
      expect(accepted.acceptedLocalHashes[entry.key], '');
      final progress = <SyncProgress>[];
      await world.engine.pullEntities(
        onProgress: progress.add,
        onConflict: (_) {},
      );

      expect(progress.any((item) => item.message == 'Nothing to pull'), isTrue);
      expect(reconciliationStates.data[sessionId], isNull);
    },
  );

  test(
    'push-first premerge materializes cloud chat before real reconciliation state',
    () async {
      final sourceDb = AppDatabase.forTesting(NativeDatabase.memory());
      final targetDb = AppDatabase.forTesting(NativeDatabase.memory());
      try {
        const sessionId = 'fresh-device-session';
        const openingContent = 'Welcome to the fresh device.';
        const chat = ChatSession(
          id: sessionId,
          characterId: 'character',
          sessionIndex: 0,
          updatedAt: 1000,
          messages: [
            ChatMessage(
              id: 'opening-assistant',
              role: 'assistant',
              content: openingContent,
              swipes: [openingContent],
            ),
          ],
        );
        final sourceChats = ChatRepo(sourceDb);
        await sourceChats.put(chat);
        final run = LedgerReconciliationRun(
          id: 'source-run',
          sessionId: sessionId,
          ordinal: 1,
          anchors: [
            ReconciliationAnchor(
              messageId: 'opening-assistant',
              swipeId: 0,
              agentSwipeId: 0,
              role: 'assistant',
              contentHash: computeHash(openingContent),
            ),
          ],
          acceptedManifestRefs: const [],
          effectiveCanonStamp: 'source-stamp',
          effectiveCanonRevision: 1,
          effectiveCanonHash: 'source-canon',
          canonicalResult: const {
            'facts': ['fresh-device-fact'],
          },
          predecessorChainHash: '',
          contractVersion: 1,
          opsApplied: const [],
          createdAt: 1,
        );
        expect(
          await LedgerReconciliationRunRepo(sourceDb).append(run),
          isA<ReconciliationRunAppended>(),
        );
        final sourceStore = ReconciliationStateSyncStore(sourceDb);
        final payload = (await sourceStore.getBySessionId(sessionId))!;
        final sourceChat = (await sourceChats.getById(sessionId))!;
        final sourceMetadata =
            (await sourceChats.getAllSessionMetadata()).single;

        final cloud = FakeCloudAdapter();
        final chatEntry = SyncManifestEntry(
          type: 'chat',
          id: sessionId,
          path: cloudPath('chat', sessionId),
          updatedAt: 1000,
          hash: SyncSerialization.computeChatMetadataHash(sourceMetadata),
        );
        final stateEntry = SyncManifestEntry(
          type: 'reconciliation_state',
          id: sessionId,
          path: cloudPath('reconciliation_state', sessionId),
          updatedAt: 1000,
          hash: SyncSerialization.computeSyncHash(payload),
        );
        final cloudManifest = SyncManifest(
          deviceId: 'source-device',
          createdAt: 1,
          lastSync: 1000,
          entries: {chatEntry.key: chatEntry, stateEntry.key: stateEntry},
        );
        cloud.files[chatEntry.path] = jsonEncode(sourceChat.toJson());
        cloud.files[stateEntry.path] = jsonEncode(payload);
        cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
          cloudManifest.toJson(),
        );

        final targetChats = ChatRepo(targetDb);
        final targetStore = ReconciliationStateSyncStore(targetDb);
        expect(await targetChats.getById(sessionId), isNull);
        expect(
          await LedgerReconciliationRunRepo(targetDb).getHead(sessionId),
          isNull,
        );

        final engine = _realStoreEngine(
          chatStore: targetChats,
          reconciliationStore: targetStore,
          cloud: cloud,
        );
        await engine.pushEntities(onProgress: (_) {});

        expect(await targetChats.getById(sessionId), equals(sourceChat));
        final importedHead = await LedgerReconciliationRunRepo(
          targetDb,
        ).getHead(sessionId);
        expect(importedHead?.id, run.id);
        expect(importedHead?.chainHash, run.chainHash);
        final upgraded = {...payload, 'schemaVersion': 3};
        final upgradedFingerprint = (await sourceStore.fingerprintBySessionId(
          sessionId,
        ))!;
        expect(jsonDecode(cloud.files[stateEntry.path]!), equals(upgraded));

        final uploadedManifest = SyncManifest.fromJson(
          jsonDecode(cloud.files[cloudPath('manifest', 'manifest')]!)
              as Map<String, dynamic>,
        );
        expect(uploadedManifest.entries[chatEntry.key]?.hash, chatEntry.hash);
        expect(upgradedFingerprint.hash, isNot(stateEntry.hash));
        expect(
          uploadedManifest.entries[stateEntry.key]?.hash,
          upgradedFingerprint.hash,
        );
        cloud.uploadFailures.add(stateEntry.path);
        await engine.pushEntities(onProgress: (_) {});
        expect(jsonDecode(cloud.files[stateEntry.path]!), equals(upgraded));
      } finally {
        await sourceDb.close();
        await targetDb.close();
      }
    },
  );

  for (final scenario in [
    'same hash',
    'accepted hash',
    'accepted hash missing file',
  ]) {
    test('compacted journal push with $scenario', () async {
      SharedPreferences.setMockInitialValues({});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      const sessionId = 'compacted-session';
      const content = 'Welcome to the compact device.';
      await ChatRepo(db).put(
        const ChatSession(
          id: sessionId,
          characterId: 'character',
          sessionIndex: 0,
          updatedAt: 1000,
          messages: [
            ChatMessage(
              id: 'opening-assistant',
              role: 'assistant',
              content: content,
              swipes: [content],
            ),
          ],
        ),
      );
      final repo = LedgerReconciliationRunRepo(db);
      LedgerReconciliationRun? previous;
      for (var ordinal = 1; ordinal <= 2; ordinal++) {
        final run = LedgerReconciliationRun(
          id: 'compact-run-$ordinal',
          sessionId: sessionId,
          ordinal: ordinal,
          anchors: [
            ReconciliationAnchor(
              messageId: 'opening-assistant',
              swipeId: 0,
              agentSwipeId: 0,
              role: 'assistant',
              contentHash: computeHash(content),
            ),
          ],
          acceptedManifestRefs: const [],
          effectiveCanonStamp: 'stamp',
          effectiveCanonRevision: ordinal,
          effectiveCanonHash: 'canon-$ordinal',
          canonicalResult: const {
            'facts': ['fact'],
          },
          predecessorChainHash: previous?.chainHash ?? '',
          contractVersion: 1,
          opsApplied: const [],
          createdAt: ordinal,
        );
        expect(await repo.append(run), isA<ReconciliationRunAppended>());
        await repo.recordEffect(
          runId: run.id,
          sessionId: sessionId,
          before: const ReconciliationStateSnapshot(
            ledgerJson: '[]',
            knowledgeJson: '[]',
          ),
          after: ReconciliationStateSnapshot(
            ledgerJson: '[]',
            knowledgeJson: '[{"id":"kept-$ordinal","text":"${'x' * 2048}"}]',
          ),
          createdAt: ordinal,
        );
        previous = run;
      }

      final store = ReconciliationStateSyncStore(db);
      final cloud = FakeCloudAdapter();
      late InMemoryManifestProvider manifestProvider;
      final engine = _realStoreEngine(
        chatStore: ChatRepo(db),
        reconciliationStore: store,
        cloud: cloud,
        onManifestProvider: (value) => manifestProvider = value,
      );
      final path = cloudPath('reconciliation_state', sessionId);
      await engine.pushEntities(onProgress: (_) {});
      expect(cloud.uploadCalls, contains(path));
      expect(cloud.files[path], contains('"afterKnowledgeJson":"[{'));
      expect(await store.hasCompactStorage(sessionId), isFalse);
      final before = (await store.fingerprintBySessionId(sessionId))!;

      expect(
        await ChatOpenLedgerMigration(
          db,
          freeBytes: () async => 1 << 30,
        ).migrateOnOpen(sessionId, shouldPause: () => false),
        ChatOpenLedgerMigrationStatus.published,
      );
      expect(
        (await store.fingerprintBySessionId(sessionId))!.hash,
        before.hash,
      );
      expect(await store.hasCompactStorage(sessionId), isTrue);

      if (scenario != 'same hash') {
        final baseline = await manifestProvider.readLocalManifest();
        final key = entryKey('reconciliation_state', sessionId);
        final previousEntry = baseline.entries[key]!;
        final legacyPayload =
            jsonDecode(cloud.files[path]!) as Map<String, dynamic>;
        legacyPayload['schemaVersion'] = 2;
        legacyPayload['effects'] = (legacyPayload['effects'] as List)
            .map((effect) => (effect as Map)['row'])
            .toList();
        final cloudEntry = SyncManifestEntry(
          type: previousEntry.type,
          id: previousEntry.id,
          path: path,
          updatedAt: previousEntry.updatedAt,
          hash: SyncSerialization.computeSyncHash(legacyPayload),
        );
        final accepted = baseline.copyWith(
          entries: {...baseline.entries, key: cloudEntry},
          acceptedLocalHashes: {key: before.hash},
        );
        await manifestProvider.writeLocalManifest(accepted);
        final manifestPath = cloudPath('manifest', 'manifest');
        cloud.files[manifestPath] = jsonEncode(
          accepted.toJson(includeLocalState: false),
        );
        final present = scenario == 'accepted hash';
        if (present) {
          cloud.files[path] = jsonEncode(legacyPayload);
        } else {
          cloud.files.remove(path);
          cloud.files[cloudPath('reconciliation_state', 'other')] = '{}';
        }
        cloud.uploadCalls.clear();
        if (present) {
          await engine.pushEntities(onProgress: (_) {});
          expect(cloud.uploadCalls, isNot(contains(path)));
        } else {
          await expectLater(
            engine.pushEntities(onProgress: (_) {}),
            throwsA(
              isA<StateError>().having(
                (error) => error.message,
                'message',
                contains('Cloud reconciliation journal is missing'),
              ),
            ),
          );
          expect(cloud.uploadCalls, isEmpty);
        }
        expect(cloud.files[path], present ? jsonEncode(legacyPayload) : isNull);
        final saved = await manifestProvider.readLocalManifest();
        expect(saved.entries[key]!.hash, cloudEntry.hash);
        expect(saved.acceptedLocalHashes[key], before.hash);
        return;
      }

      // The same evidence now travels in the smaller form, once.
      cloud.uploadCalls.clear();
      await engine.pushEntities(onProgress: (_) {});
      expect(cloud.uploadCalls.where((call) => call == path), hasLength(1));
      expect(cloud.files[path], contains('"kind":"transition"'));
      expect(cloud.files[path], isNot(contains('"afterKnowledgeJson":"[{')));

      cloud.uploadCalls.clear();
      await engine.pushEntities(onProgress: (_) {});
      expect(cloud.uploadCalls, isNot(contains(path)));

      // The cloud still advertises this hash, but the file disappeared.
      // Once the listing confirms it, repair from the matching local journal.
      final published = cloud.files.remove(path);
      cloud.files[cloudPath('reconciliation_state', 'other')] = '{}';
      cloud.uploadCalls.clear();
      await engine.pushEntities(onProgress: (_) {});
      expect(cloud.uploadCalls.where((call) => call == path), hasLength(1));
      expect(cloud.files[path], published);
    });
  }

  test('push skips reconciliation state already accepted by hash', () async {
    const sessionId = 'accepted-session';
    final reconciliationStates = FakeReconciliationStateStore();
    final world = SyncWorld(reconciliationStateStore: reconciliationStates);
    final payload = <String, dynamic>{
      '__reconciliationState': true,
      'schemaVersion': 2,
      'sessionId': sessionId,
      'runs': const <Map<String, dynamic>>[],
    };
    final stateEntry = SyncManifestEntry(
      type: 'reconciliation_state',
      id: sessionId,
      path: cloudPath('reconciliation_state', sessionId),
      updatedAt: 1000,
      hash: SyncSerialization.computeSyncHash(payload),
    );
    final cloudManifest = SyncManifest(
      deviceId: 'cloud-device',
      createdAt: 1,
      lastSync: 1000,
      entries: {stateEntry.key: stateEntry},
      acceptedLocalHashes: {stateEntry.key: ''},
    );
    await world.manifestProvider.writeLocalManifest(cloudManifest);
    world.cloud.files[stateEntry.path] = jsonEncode(payload);
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      cloudManifest.toJson(),
    );

    await world.engine.pushEntities(onProgress: (_) {});

    expect(world.cloud.downloadCalls, [cloudPath('manifest', 'manifest')]);
    expect(reconciliationStates.data[sessionId], isNull);
  });

  for (final action in ['pull', 'push', 'push after legacy deletion']) {
    test('chat deletion across devices: $action', () async {
      SharedPreferences.setMockInitialValues({});
      const sessionId = 'deleted-on-another-device';
      final journal = <String, dynamic>{
        '__reconciliationState': true,
        'schemaVersion': 2,
        'sessionId': sessionId,
        'runs': [
          {'id': 'original-run'},
        ],
      };
      final cloud = FakeCloudAdapter();
      final sourceJournal = FakeReconciliationStateStore();
      final otherJournal = FakeReconciliationStateStore();
      final source = SyncWorld(
        cloudAdapter: cloud,
        reconciliationStateStore: sourceJournal,
      );
      final other = SyncWorld(
        cloudAdapter: cloud,
        reconciliationStateStore: otherJournal,
      );
      final chatPath = cloudPath('chat', sessionId);
      final journalPath = cloudPath('reconciliation_state', sessionId);
      SyncManifest cloudManifest() => SyncManifest.fromJson(
        jsonDecode(cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );

      await source.chats.put(makeChat(sessionId));
      sourceJournal.data[sessionId] = journal;
      await source.engine.pushEntities(onProgress: (_) {});
      await other.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (conflict) => fail(conflict.key),
      );
      expect(otherJournal.data[sessionId], journal);

      await source.sessionDeletions.deleteSession(sessionId);
      await SyncDeletionTracker.record('chat', sessionId);
      await SyncDeletionTracker.record('reconciliation_state', sessionId);
      await source.engine.pushEntities(onProgress: (_) {});
      await source.engine.pushEntities(onProgress: (_) {});
      expect(cloud.files, contains(chatPath));
      expect(cloud.files, contains(journalPath));
      expect(
        cloudManifest().entries,
        isNot(contains(entryKey('reconciliation_state', sessionId))),
      );
      final chatKey = entryKey('chat', sessionId);
      expect(cloudManifest().entries[chatKey]!.deleted, isTrue);

      if (action != 'pull') {
        // A previous pull may have accepted a different wire fingerprint
        // for the same local journal. Restoration must send the local hash.
        final journalKey = entryKey('reconciliation_state', sessionId);
        final baseline = await other.manifestProvider.readLocalManifest();
        final localJournal = baseline.entries[journalKey]!;
        await other.manifestProvider.writeLocalManifest(
          baseline.copyWith(
            entries: {
              ...baseline.entries,
              journalKey: localJournal.copyWith(hash: 'old-cloud-hash'),
            },
            acceptedLocalHashes: {journalKey: localJournal.hash},
          ),
        );
        if (action == 'push after legacy deletion') {
          final manifest = cloudManifest();
          cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
            manifest
                .copyWith(entries: {...manifest.entries}..remove(chatKey))
                .toJson(includeLocalState: false),
          );
        }
        await other.engine.pushEntities(onProgress: (_) {});
        expect(cloudManifest().entries[chatKey]!.deleted, isFalse);
        expect(cloudManifest().entries[journalKey]!.hash, localJournal.hash);
        expect(jsonDecode(cloud.files[journalPath]!), journal);
        await source.engine.pullEntities(
          onProgress: (_) {},
          onConflict: (conflict) => fail(conflict.key),
        );
        expect(source.chats.data[sessionId], isNotNull);
        expect(sourceJournal.data[sessionId], journal);
      } else {
        other.sessionDeletions.failDeletion = true;
        await expectLater(
          other.engine.pullEntities(
            onProgress: (_) {},
            onConflict: (conflict) => fail(conflict.key),
          ),
          throwsA(isA<SyncQueueAggregateError>()),
        );
        expect(
          (await other.manifestProvider.readLocalManifest())
              .entries[chatKey]!
              .deleted,
          isFalse,
        );
        expect(otherJournal.data[sessionId], journal);
        other.sessionDeletions.failDeletion = false;
        await other.engine.pullEntities(
          onProgress: (_) {},
          onConflict: (conflict) => fail(conflict.key),
        );
        expect(other.chats.data[sessionId], isNull);
        expect(otherJournal.data[sessionId], isNull);
        await other.engine.pushEntities(onProgress: (_) {});
        expect(cloudManifest().entries[chatKey]!.deleted, isTrue);
      }
    });
  }

  test('Full sync lifecycle: push → pull → conflict → resolve', () async {
    // ── SCENE 1: Device A pushes to empty cloud ──
    final deviceA = SyncWorld();
    final char1 = makeChar('char1', name: 'Alice');
    final persona1 = makePersona('p1', name: 'Bob');
    final chat1 = makeChat('s1', charId: 'char1');

    await deviceA.characters.put(char1);
    await deviceA.personas.put(persona1);
    await deviceA.chats.put(chat1);

    final localManifest = await deviceA.manifestProvider.buildLocalManifest();
    await deviceA.manifestProvider.writeLocalManifest(localManifest);

    await deviceA.engine.pushEntities(onProgress: (_) {});

    expect(
      deviceA.cloud.files.containsKey(cloudPath('character', 'char1')),
      isTrue,
      reason: 'Push should upload character to cloud',
    );
    expect(
      deviceA.cloud.files.containsKey(cloudPath('persona', 'p1')),
      isTrue,
      reason: 'Push should upload persona to cloud',
    );
    expect(
      deviceA.cloud.files.containsKey(cloudPath('chat', 's1')),
      isTrue,
      reason: 'Push should upload chat to cloud',
    );
    expect(
      deviceA.cloud.files.containsKey(cloudPath('manifest', 'manifest')),
      isTrue,
      reason: 'Push should upload manifest',
    );

    // ── SCENE 2: Device B (empty) pulls from cloud ──
    final deviceB = SyncWorld();

    deviceB.cloud.files.addAll(deviceA.cloud.files);

    final conflicts = <SyncConflict>[];
    await deviceB.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (c) => conflicts.add(c),
    );

    // BUG 1: False conflicts on empty device
    expect(
      conflicts,
      isEmpty,
      reason:
          'BUG: Empty device should have NO conflicts when pulling. '
          'The manifest builder creates singleton entries (lorebooks, api_presets, '
          'theme_presets) with updatedAt=now even for empty data. Since now > '
          'cloud.updatedAt, needsConflict returns true → false conflicts.',
    );

    expect(
      deviceB.characters.data['char1'],
      isNotNull,
      reason: 'Pull should download character from cloud',
    );
    expect(
      deviceB.personas.data['p1'],
      isNotNull,
      reason: 'Pull should download persona from cloud',
    );
    expect(
      deviceB.chats.data['s1'],
      isNotNull,
      reason: 'Pull should download chat from cloud',
    );

    // ── SCENE 3: Both modify same entity → conflict ──
    final deviceX = SyncWorld();
    final sharedChar = makeChar('shared1', name: 'Original');
    await deviceX.characters.put(sharedChar);

    final xLocalManifest = await deviceX.manifestProvider.buildLocalManifest();
    await deviceX.manifestProvider.writeLocalManifest(xLocalManifest);
    await deviceX.engine.pushEntities(onProgress: (_) {});

    // Simulate: another device also has this character but modified locally
    // after the push. Its local updatedAt > cloud updatedAt.
    final deviceY = SyncWorld();
    deviceY.cloud.files.addAll(deviceX.cloud.files);

    final modifiedChar = makeChar('shared1', name: 'Device Y Edit');
    await deviceY.characters.put(modifiedChar);

    // Force local manifest to show updatedAt newer than cloud.
    // Set lastSync > 0 so isFirstSync is false (simulates a second sync).
    final yManifest = await deviceY.manifestProvider.buildLocalManifest();
    final patchedEntries = Map<String, SyncManifestEntry>.from(
      yManifest.entries,
    );
    final charEntry = patchedEntries['character:shared1'];
    if (charEntry != null) {
      patchedEntries['character:shared1'] = charEntry.copyWith(
        updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
        hash: 'y_local_hash',
      );
    }
    await deviceY.manifestProvider.writeLocalManifest(
      yManifest.copyWith(lastSync: 5000, entries: patchedEntries),
    );

    final yConflicts = <SyncConflict>[];
    await deviceY.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (c) => yConflicts.add(c),
    );

    expect(
      yConflicts.any((c) => c.type == 'character' && c.id == 'shared1'),
      isTrue,
      reason:
          'Conflict should be detected when local entity is newer than cloud',
    );

    // ── SCENE 4: Resolve conflict — choose cloud ──
    await deviceY.engine.resolveConflict(
      yConflicts.firstWhere((c) => c.id == 'shared1'),
      'cloud',
    );

    expect(
      deviceY.characters.data['shared1']?.name,
      equals('Original'),
      reason:
          'After resolving conflict with "cloud", local should have cloud data',
    );

    // ── SCENE 5: Second pull after resolution → no duplicate conflict ──
    final yConflicts2 = <SyncConflict>[];
    await deviceY.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (c) => yConflicts2.add(c),
    );

    expect(
      yConflicts2.any((c) => c.id == 'shared1'),
      isFalse,
      reason:
          'BUG: After resolving a conflict, the next pull should not '
          're-trigger the same conflict. But resolveConflict only calls '
          '_pullEntry (which applies the data) without updating the '
          'manifest. The old hash/timestamp remains in the manifest, '
          'so the next pull sees a mismatch again → infinite conflict loop.',
    );
  });

  test(
    'Pull preserves a local entity absent from an older cloud manifest',
    () async {
      final source = SyncWorld();
      await source.characters.put(makeChar('cloud-char', name: 'Cloud'));
      await source.engine.pushEntities(onProgress: (_) {});

      final target = SyncWorld();
      target.cloud.files.addAll(source.cloud.files);
      await target.characters.put(makeChar('local-new', name: 'Local new'));

      await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(target.characters.data['cloud-char'], isNotNull);
      expect(
        target.characters.data['local-new'],
        isNotNull,
        reason:
            'Manifest absence is not a deletion. Only an explicit tombstone may '
            'remove a local entity during pull.',
      );
    },
  );

  test('Pull routes a chat tombstone through the session cascade', () async {
    final world = SyncWorld();
    await world.chats.put(makeChat('deleted-session'));

    final cloudManifest = SyncManifest(
      deviceId: 'cloud-device',
      createdAt: 1,
      entries: {
        'chat:deleted-session': SyncManifestEntry(
          type: 'chat',
          id: 'deleted-session',
          path: cloudPath('chat', 'deleted-session'),
          updatedAt: 2,
          hash: '',
          deleted: true,
        ),
      },
    );
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      cloudManifest.toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    expect(world.chats.data['deleted-session'], isNull);
    expect(world.sessionDeletions.deletedSessionIds, ['deleted-session']);
  });

  test(
    'Pull routes a character tombstone through the character cascade',
    () async {
      final world = SyncWorld();
      await world.characters.put(makeChar('deleted-character'));

      final cloudManifest = SyncManifest(
        deviceId: 'cloud-device',
        createdAt: 1,
        entries: {
          'character:deleted-character': SyncManifestEntry(
            type: 'character',
            id: 'deleted-character',
            path: cloudPath('character', 'deleted-character'),
            updatedAt: 2,
            hash: '',
            deleted: true,
          ),
        },
      );
      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(world.characters.data['deleted-character'], isNull);
      expect(world.characterDeletions.deletedCharacterIds, [
        {'deleted-character'},
      ]);
    },
  );

  test('Cloud round-trip restores the active Studio preset', () async {
    const activePreset = 'studio_loom_causal_direct_v1';
    final source = SyncWorld();
    final sourcePrefs = await SharedPreferences.getInstance();
    await sourcePrefs.setString(
      SyncSerialization.activeStudioPresetKey,
      activePreset,
    );
    await source.engine.pushEntities(onProgress: (_) {});

    final cloudPayload =
        jsonDecode(
              source.cloud.files[cloudPath('local_storage', 'local_storage')]!,
            )
            as Map<String, dynamic>;
    expect(cloudPayload[SyncSerialization.activeStudioPresetKey], activePreset);

    SharedPreferences.setMockInitialValues({});
    final target = SyncWorld();
    target.cloud.files.addAll(source.cloud.files);
    await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    final targetPrefs = await SharedPreferences.getInstance();
    expect(
      targetPrefs.getString(SyncSerialization.activeStudioPresetKey),
      activePreset,
    );
  });

  test(
    'Singleton push: lorebooks/api_presets/theme_presets upload as list',
    () async {
      final world = SyncWorld();
      await world.lorebooks.put(makeLorebook('lb1', name: 'World Lore'));
      await world.apiConfigs.put(makeApiConfig('api1', name: 'My API'));
      await world.presets.put(makePreset('pr1', name: 'My Preset'));

      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);

      await world.engine.pushEntities(onProgress: (_) {});

      // BUG: _readLocalEntity('lorebooks', 'lorebooks') calls
      // _lorebookRepo.getById('lorebooks') which returns null because
      // no lorebook has id='lorebooks'. The manifest entry has
      // type='lorebooks', id='lorebooks' (singleton pattern).
      // But _readLocalEntity tries to fetch a single entity by that id,
      // not the full list. Same for api_presets and theme_presets.
      expect(
        world.cloud.files.containsKey(cloudPath('lorebooks', 'lorebooks')),
        isTrue,
        reason:
            'Singleton types should push the entire list wrapped in '
            '{"__singleton": true, "items": [...]} format',
      );

      expect(
        world.cloud.files.containsKey(cloudPath('api_presets', 'api_presets')),
        isTrue,
        reason: 'Same for api_presets singleton',
      );

      expect(
        world.cloud.files.containsKey(
          cloudPath('theme_presets', 'theme_presets'),
        ),
        isTrue,
        reason: 'Same for theme_presets singleton',
      );
    },
  );

  test(
    'Singleton pull: lorebooks/api_presets deserialize items array correctly',
    () async {
      final world = SyncWorld();

      // Simulate cloud having lorebooks in singleton format
      final cloudLorebooks = [
        makeLorebook('lb1', name: 'World').toJson(),
        makeLorebook('lb2', name: 'Characters').toJson(),
      ];

      final manifest = SyncManifest(
        deviceId: 'cloud',
        createdAt: 1000,
        entries: {
          'lorebooks:lorebooks': SyncManifestEntry(
            type: 'lorebooks',
            id: 'lorebooks',
            path: cloudPath('lorebooks', 'lorebooks'),
            updatedAt: 1000,
            hash: 'abc',
          ),
        },
      );

      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        manifest.toJson(),
      );
      world.cloud.files[cloudPath('lorebooks', 'lorebooks')] = jsonEncode({
        '__singleton': true,
        'items': cloudLorebooks,
      });

      // Device has no lorebooks locally
      final conflicts = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      // BUG: _applyCloudEntity('lorebooks', 'lorebooks', data) does:
      //   Lorebook.fromJson(data)
      // But data is a List, not a Map. fromJson throws, catch(_){} swallows.
      // The lorebooks are never saved locally.
      expect(
        world.lorebooks.data.length,
        greaterThan(0),
        reason:
            'Cloud lorebooks stored in singleton format should be applied '
            'locally. _applyCloudEntity iterates the items array and '
            'puts each lorebook individually.',
      );
    },
  );

  test('Push includes pipelineSettings in local_storage singleton', () async {
    final world = SyncWorld();
    const settingsJson = '{"studioControllerModelOverride":"gemini-pro"}';
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pipelineSettings', settingsJson);

    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);

    await world.engine.pushEntities(onProgress: (_) {});

    final raw = world.cloud.files[cloudPath('local_storage', 'local_storage')];
    expect(raw, isNotNull);
    final payload = jsonDecode(raw!) as Map<String, dynamic>;
    expect(payload['__localStorage'], isTrue);
    expect(payload['pipelineSettings'], settingsJson);

    final cloudManifest = SyncManifest.fromJson(
      jsonDecode(world.cloud.files[cloudPath('manifest', 'manifest')]!)
          as Map<String, dynamic>,
    );
    expect(
      cloudManifest.entries.containsKey('local_storage:local_storage'),
      isTrue,
    );
  });

  test('Pull applies pipelineSettings from local_storage singleton', () async {
    final world = SyncWorld();
    const settingsJson = '{"postCleanerModel":"claude-sonnet"}';
    final payload = {'__localStorage': true, 'pipelineSettings': settingsJson};
    final entry = SyncManifestEntry(
      type: 'local_storage',
      id: 'local_storage',
      path: cloudPath('local_storage', 'local_storage'),
      updatedAt: 1000,
      hash: SyncSerialization.computeSyncHash(payload),
    );
    final cloudManifest = SyncManifest(
      deviceId: 'cloud',
      createdAt: 1,
      lastSync: 1000,
      entries: {entry.key: entry},
    );
    world.cloud.files[entry.path] = jsonEncode(payload);
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      cloudManifest.toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getString('pipelineSettings'), settingsJson);
  });

  test('Cloud round-trip restores both global regex collections', () async {
    const globalRegex = '[{"id":"global-regex","regex":"foo"}]';
    const studioRegex =
        '[{"script":{"id":"studio-regex","regex":"bar"},"stages":["final"]}]';
    final source = SyncWorld();
    final sourcePrefs = await SharedPreferences.getInstance();
    await sourcePrefs.setString(
      SyncSerialization.globalRegexScriptsKey,
      globalRegex,
    );
    await sourcePrefs.setString(
      SyncSerialization.studioRegexScriptsKey,
      studioRegex,
    );

    await source.engine.pushEntities(onProgress: (_) {});

    final cloudPayload =
        jsonDecode(
              source.cloud.files[cloudPath('local_storage', 'local_storage')]!,
            )
            as Map<String, dynamic>;
    expect(cloudPayload[SyncSerialization.globalRegexScriptsKey], globalRegex);
    expect(cloudPayload[SyncSerialization.studioRegexScriptsKey], studioRegex);

    SharedPreferences.setMockInitialValues({});
    final target = SyncWorld();
    target.cloud.files.addAll(source.cloud.files);
    await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    final targetPrefs = await SharedPreferences.getInstance();
    expect(
      targetPrefs.getString(SyncSerialization.globalRegexScriptsKey),
      globalRegex,
    );
    expect(
      targetPrefs.getString(SyncSerialization.studioRegexScriptsKey),
      studioRegex,
    );
  });

  test('Cloud round-trip restores app settings', () async {
    final source = SyncWorld();
    final sourcePrefs = await SharedPreferences.getInstance();
    await sourcePrefs.setBool('enterToSend', false);
    await sourcePrefs.setBool('hideMessageId', true);
    await sourcePrefs.setString('language', 'ru');

    await source.engine.pushEntities(onProgress: (_) {});

    final cloudPayload =
        jsonDecode(
              source.cloud.files[cloudPath('local_storage', 'local_storage')]!,
            )
            as Map<String, dynamic>;
    expect(
      (cloudPayload[SyncSerialization.appSettingsKey] as Map)['hideMessageId'],
      isTrue,
    );

    SharedPreferences.setMockInitialValues({
      'enterToSend': true,
      'hideMessageId': false,
      'language': 'en',
    });
    final target = SyncWorld();
    target.cloud.files.addAll(source.cloud.files);
    await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    final targetPrefs = await SharedPreferences.getInstance();
    expect(targetPrefs.getBool('enterToSend'), isFalse);
    expect(targetPrefs.getBool('hideMessageId'), isTrue);
    expect(targetPrefs.getString('language'), 'ru');
  });

  test('Legacy local_storage payload preserves local app settings', () async {
    final world = SyncWorld();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('hideMessageId', true);
    const payload = {
      '__localStorage': true,
      'pipelineSettings': '{"legacy":true}',
    };
    final entry = SyncManifestEntry(
      type: 'local_storage',
      id: 'local_storage',
      path: cloudPath('local_storage', 'local_storage'),
      updatedAt: 1000,
      hash: SyncSerialization.computeSyncHash(payload),
    );
    world.cloud.files[entry.path] = jsonEncode(payload);
    world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
      SyncManifest(
        deviceId: 'cloud',
        createdAt: 1,
        lastSync: 1000,
        entries: {entry.key: entry},
      ).toJson(),
    );

    await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    expect(prefs.getBool('hideMessageId'), isTrue);
  });

  test(
    'Legacy local_storage payload preserves local regex collections',
    () async {
      const globalRegex = '[{"id":"local-global"}]';
      const studioRegex = '[{"script":{"id":"local-studio"}}]';
      final world = SyncWorld();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        SyncSerialization.globalRegexScriptsKey,
        globalRegex,
      );
      await prefs.setString(
        SyncSerialization.studioRegexScriptsKey,
        studioRegex,
      );
      const payload = {
        '__localStorage': true,
        'pipelineSettings': '{"legacy":true}',
      };
      final entry = SyncManifestEntry(
        type: 'local_storage',
        id: 'local_storage',
        path: cloudPath('local_storage', 'local_storage'),
        updatedAt: 1000,
        hash: SyncSerialization.computeSyncHash(payload),
      );
      world.cloud.files[entry.path] = jsonEncode(payload);
      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        SyncManifest(
          deviceId: 'cloud',
          createdAt: 1,
          lastSync: 1000,
          entries: {entry.key: entry},
        ).toJson(),
      );

      await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(
        prefs.getString(SyncSerialization.globalRegexScriptsKey),
        globalRegex,
      );
      expect(
        prefs.getString(SyncSerialization.studioRegexScriptsKey),
        studioRegex,
      );
    },
  );

  test(
    'Empty device with no API presets should not conflict with cloud',
    () async {
      final world = SyncWorld();

      // Device has NO API configs — completely empty
      final cloudApi = makeApiConfig('default', name: 'Default');
      final cloudManifest = SyncManifest(
        deviceId: 'cloud',
        createdAt: 1000,
        entries: {
          'api_presets:api_presets': SyncManifestEntry(
            type: 'api_presets',
            id: 'api_presets',
            path: cloudPath('api_presets', 'api_presets'),
            updatedAt: 500,
            hash: 'cloud_hash',
          ),
        },
      );

      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );
      world.cloud.files[cloudPath('api_presets', 'api_presets')] = jsonEncode({
        '__singleton': true,
        'items': [cloudApi.toJson()],
      });

      // Build local manifest — empty singleton should get updatedAt=0
      final localManifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(localManifest);

      // Verify: empty singletons have updatedAt=0
      final apiEntry = localManifest.entries['api_presets:api_presets'];
      expect(
        apiEntry?.updatedAt,
        equals(0),
        reason:
            'Empty singleton entries should have updatedAt=0 so they '
            'never appear "newer" than cloud data',
      );

      final conflicts = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        conflicts,
        isEmpty,
        reason:
            'Empty device with no API presets should NOT conflict with '
            'cloud. Empty singletons get updatedAt=0 which is always <= '
            'cloud updatedAt, so needsConflict returns false.',
      );

      expect(
        world.apiConfigs.data['default'],
        isNotNull,
        reason: 'Cloud API config should be pulled to local',
      );
    },
  );

  test(
    'resolveConflict("cloud") updates manifest — next pull does not re-trigger conflict',
    () async {
      final world = SyncWorld();

      final localChar = makeChar('c1', name: 'Local Version');
      await world.characters.put(localChar);

      final cloudChar = makeChar('c1', name: 'Cloud Version');
      final cloudHash = SyncSerialization.computeSyncHash(cloudChar.toJson());
      final cloudManifest = SyncManifest(
        deviceId: 'cloud',
        createdAt: 1000,
        entries: {
          'character:c1': SyncManifestEntry(
            type: 'character',
            id: 'c1',
            path: cloudPath('character', 'c1'),
            updatedAt: 500,
            hash: cloudHash,
          ),
        },
      );

      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );
      world.cloud.files[cloudPath('character', 'c1')] = jsonEncode(
        cloudChar.toJson(),
      );

      // Build a real local manifest from data, then write it
      final localManifest = await world.manifestProvider.buildLocalManifest();
      // Patch: make the character entry appear newer than cloud
      final patchedEntries = Map<String, SyncManifestEntry>.from(
        localManifest.entries,
      );
      final charEntry = patchedEntries['character:c1'];
      if (charEntry != null) {
        patchedEntries['character:c1'] = charEntry.copyWith(
          updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
        );
      }
      await world.manifestProvider.writeLocalManifest(
        localManifest.copyWith(lastSync: 5000, entries: patchedEntries),
      );

      // First pull — detects conflict
      final conflicts1 = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts1.add(c),
      );

      expect(conflicts1.length, 1, reason: 'Should detect one conflict');

      // Resolve: choose cloud
      await world.engine.resolveConflict(conflicts1.first, 'cloud');

      expect(
        world.characters.data['c1']?.name,
        equals('Cloud Version'),
        reason:
            'After resolving conflict with "cloud", local should have cloud data',
      );

      // Rebuild manifest from current data (now cloud version)
      final resolvedManifest = await world.manifestProvider
          .buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(resolvedManifest);

      // Second pull — should NOT conflict because hashes now match
      final conflicts2 = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts2.add(c),
      );

      expect(
        conflicts2,
        isEmpty,
        reason:
            'After resolving a conflict and rebuilding the manifest, '
            'the next pull should not re-trigger the same conflict. '
            'The rebuilt manifest should have the same hash as cloud.',
      );
    },
  );

  test(
    'Wipe resets status to idle — subsequent push does not show wipe state',
    () async {
      final world = SyncWorld();

      // Push some data first
      await world.characters.put(makeChar('c1', name: 'Alice'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.isNotEmpty,
        isTrue,
        reason: 'Cloud should have data before wipe',
      );

      // Wipe cloud data — engine resets to idle after wipe
      await world.engine.wipeCloudData(onProgress: (_) {});

      expect(
        world.cloud.files.isEmpty,
        isTrue,
        reason: 'Cloud should be empty after wipe',
      );

      // Simulate the SyncService status transition:
      // wipeCloudData sets _status = SyncStatus.syncing, then idle on success
      // The UI must read service.status after wipe completes
      // If it doesn't, the status provider stays at SyncStatus.syncing

      // Push again after wipe
      await world.characters.put(makeChar('c2', name: 'Bob'));
      final manifest2 = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest2);

      // This should work without issues — no stale wipe state
      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.containsKey(cloudPath('character', 'c2')),
        isTrue,
        reason: 'Push after wipe should upload new character',
      );
      expect(
        world.cloud.files.containsKey(cloudPath('character', 'c1')),
        isTrue,
        reason: 'Push after wipe should upload previously wiped character too',
      );
    },
  );

  test(
    'Push progress reports correct current/total (tasks, not entries)',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      await world.characters.put(makeChar('c2', name: 'Beta'));
      await world.characters.put(makeChar('c3', name: 'Gamma'));

      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);

      await world.engine.pushEntities(onProgress: (_) {});

      await world.characters.put(makeChar('c2', name: 'Beta Updated'));
      final manifest2 = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest2);

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      final initial = firstTaskProgress(progressList);
      expect(
        initial.total,
        equals(1),
        reason: 'Only c2 needs pushing, so total should be 1',
      );

      final itemProgress = progressList.where(
        (p) => p.message?.contains('c2') ?? false,
      );
      expect(itemProgress.length, 2);
      expect(itemProgress.first.current, equals(0));
      expect(itemProgress.first.total, equals(1));
      expect(itemProgress.last.current, equals(1));
      expect(itemProgress.last.total, equals(1));
    },
  );

  test(
    'Pull progress reports correct current/total (tasks, not entries)',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      await world.characters.put(makeChar('c2', name: 'Beta'));
      await world.characters.put(makeChar('c3', name: 'Gamma'));

      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      world.characters.data.clear();

      final progressList = <SyncProgress>[];
      await world.engine.pullEntities(
        onProgress: (p) => progressList.add(p),
        onConflict: (_) {},
      );

      final initial = progressList.first;
      expect(initial.total, equals(3), reason: 'All 3 characters need pulling');

      final itemProgresses = progressList.where((p) => p.current > 0);
      for (final p in itemProgresses) {
        expect(p.total, equals(3));
      }

      final last = itemProgresses.last;
      expect(last.current, equals(3));
    },
  );

  test('Push with nothing to push reports total=0', () async {
    final world = SyncWorld();

    await world.characters.put(makeChar('c1', name: 'Alpha'));
    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);
    await world.engine.pushEntities(onProgress: (_) {});

    final progressList = <SyncProgress>[];
    await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

    expect(progressList.isNotEmpty, isTrue);
    final initial = firstTaskProgress(progressList);
    expect(
      initial.total,
      equals(0),
      reason: 'Nothing changed, so total tasks should be 0',
    );
    expect(initial.message, contains('Nothing to push'));
  });

  test('Push failure after wipe does not write success manifest', () async {
    final world = SyncWorld();

    await world.characters.put(makeChar('c1', name: 'Alpha'));
    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);
    await world.engine.pushEntities(onProgress: (_) {});

    await world.engine.wipeCloudData(onProgress: (_) {});

    final c1Path = cloudPath('character', 'c1');
    world.cloud.uploadFailures.add(c1Path);
    await expectLater(
      world.engine.pushEntities(onProgress: (_) {}),
      throwsA(isA<SyncQueueAggregateError>()),
    );

    world.cloud.uploadFailures.clear();
    await world.engine.pushEntities(onProgress: (_) {});

    expect(
      world.cloud.files.containsKey(c1Path),
      isTrue,
      reason: 'A failed push must retry entity uploads on the next push',
    );
  });

  test('Push skips upload when cloud listing omits /Glaze prefix', () async {
    final world = SyncWorld();

    await world.characters.put(makeChar('c1', name: 'Alpha'));
    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);
    await world.engine.pushEntities(onProgress: (_) {});

    world.cloud.stripGlazePrefixInList = true;

    final progressList = <SyncProgress>[];
    await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

    final initial = firstTaskProgress(progressList);
    expect(
      initial.total,
      equals(0),
      reason: 'Hash match + file exists (Dropbox-style paths) → no uploads',
    );
    expect(initial.message, contains('Nothing to push'));
  });

  test(
    'Push does not skip uploads when cloud listing is empty after wipe',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      world.cloud.files.clear();
      world.cloud.omitFilesFromList = true;

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      expect(
        world.cloud.files.containsKey(cloudPath('character', 'c1')),
        isTrue,
      );
      expect(firstTaskProgress(progressList).total, greaterThan(0));
    },
  );

  test(
    'Push skips upload when cloud manifest hash matches but listFolder is empty',
    () async {
      // Regression: previously, when the manifest hash matched but a fresh
      // folder listing came back empty (provider propagation lag, a transient
      // listFolder error, or any cause), every hash-matching entry fell through
      // an empty `if` body and was re-uploaded — a full-cloud re-push with no
      // duplicates. The fix trusts the manifest hash unless the listing
      // positively confirms the file is absent.
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      // Cloud files and the cloud manifest are intact (hash matches), but the
      // provider returns an empty listing — simulating a failed/lagging
      // listFolder without wiping actual data.
      world.cloud.omitFilesFromList = true;

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      final initial = firstTaskProgress(progressList);
      expect(
        initial.total,
        equals(0),
        reason:
            'Manifest hash match must skip even when the file listing is empty; '
            'the listing is only consulted to repair genuinely missing files.',
      );
      expect(initial.message, contains('Nothing to push'));
    },
  );

  test(
    'Push skips upload when cloud manifest hash matches but listFolder throws',
    () async {
      // Same regression class as above, but via a thrown listing error instead
      // of an empty result. The swallow in _loadCloudFilePathsForEntries must
      // not collapse the skip gate.
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      world.cloud.listFolderThrows = true;

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      final initial = firstTaskProgress(progressList);
      expect(
        initial.total,
        equals(0),
        reason:
            'A failed listFolder must not force a re-upload of entries whose '
            'cloud manifest hash already matches.',
      );
      expect(initial.message, contains('Nothing to push'));
    },
  );

  test(
    'Push aborts instead of re-uploading everything when manifest download fails',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      await world.engine.pushEntities(onProgress: (_) {});

      final manifestPath = cloudPath('manifest', 'manifest');
      final characterPath = cloudPath('character', 'c1');
      final characterJson = world.cloud.files[characterPath];
      world.cloud.downloadFailures.add(manifestPath);

      await expectLater(
        world.engine.pushEntities(onProgress: (_) {}),
        throwsA(isA<Exception>()),
      );

      expect(world.cloud.files[characterPath], characterJson);
      expect(world.cloud.files[manifestPath], isNotNull);
    },
  );

  test('Push trusts matching hashes for folders whose listing fails', () async {
    final world = SyncWorld();

    await world.characters.put(makeChar('c1', name: 'Alpha'));
    await world.chats.put(makeChat('s1', charId: 'c1'));
    await world.engine.pushEntities(onProgress: (_) {});

    world.cloud.listFolderFailures.add('$cloudBase/chats');
    final progressList = <SyncProgress>[];
    await world.engine.pushEntities(onProgress: progressList.add);

    final initial = firstTaskProgress(progressList);
    expect(initial.total, 0);
    expect(initial.message, contains('Nothing to push'));
  });

  test(
    'Push after wipe with no cloud manifest does not scan cloud files',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      expect(
        world.cloud.files.containsKey(cloudPath('character', 'c1')),
        isTrue,
      );
      expect(
        progressList.any((p) => p.message == 'Scanning cloud files...'),
        isFalse,
      );
    },
  );

  test(
    'Push with full cloud checks manifest parent folders instead of recursive root scan',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alpha'));
      await world.personas.put(makePersona('p1', name: 'Persona'));
      await world.chats.put(makeChat('s1', charId: 'c1'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      world.cloud.files['$cloudBase/gallery/c1/deep/unused-1.png'] = 'x';
      world.cloud.files['$cloudBase/gallery/c1/deep/unused-2.png'] = 'x';
      world.cloud.listFolderCalls.clear();

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      expect(
        world.cloud.listFolderCalls,
        isNot(contains('$cloudBase/gallery')),
      );
      expect(
        world.cloud.listFolderCalls.any(
          (p) => p.startsWith('$cloudBase/gallery/'),
        ),
        isFalse,
      );
      expect(
        progressList.map((p) => p.message),
        containsAllInOrder([
          'Downloading cloud manifest...',
          'Preparing local data for push...',
          'Building sync manifest...',
          'Checking cloud files...',
        ]),
      );
    },
  );

  test('Push does not prepare gallery folders for unchanged cards', () async {
    final world = SyncWorld();
    await world.characters.put(makeChar('c1', name: 'Alpha'));
    await world.engine.pushEntities(onProgress: (_) {});
    world.cloud.ensureFolderCalls.clear();

    await world.engine.pushEntities(onProgress: (_) {});

    expect(
      world.cloud.ensureFolderCalls.where(
        (path) => path.startsWith('$cloudBase/gallery/'),
      ),
      isEmpty,
    );
  });

  test(
    'Push checks independent cloud folders with bounded concurrency',
    () async {
      final world = SyncWorld();
      await world.characters.put(makeChar('c1', name: 'Alpha'));
      await world.personas.put(makePersona('p1', name: 'Persona'));
      await world.chats.put(makeChat('s1', charId: 'c1'));
      await world.engine.pushEntities(onProgress: (_) {});
      world.cloud.listFolderDelay = const Duration(milliseconds: 10);
      world.cloud.maxActiveFolderListings = 0;

      await world.engine.pushEntities(onProgress: (_) {});

      expect(world.cloud.maxActiveFolderListings, greaterThan(1));
      expect(world.cloud.maxActiveFolderListings, lessThanOrEqualTo(4));
    },
  );

  test('Wipe progress reports indeterminate (no total)', () async {
    final world = SyncWorld();

    await world.characters.put(makeChar('c1', name: 'Alpha'));
    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);
    await world.engine.pushEntities(onProgress: (_) {});

    final progressList = <SyncProgress>[];
    await world.engine.wipeCloudData(onProgress: (p) => progressList.add(p));

    expect(progressList.isNotEmpty, isTrue);
    for (final p in progressList) {
      expect(
        p.total,
        equals(0),
        reason: 'Wipe progress should be indeterminate (total=0)',
      );
    }
    expect(
      progressList.any((p) => p.message?.contains('Deleting') == true),
      isTrue,
    );
    expect(
      progressList.any((p) => p.message?.contains('Recreating') == true),
      isTrue,
    );
  });

  test(
    'Push progress: final event has current == total (bar reaches 100%)',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'A'));
      await world.characters.put(makeChar('c2', name: 'B'));
      await world.characters.put(makeChar('c3', name: 'C'));

      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);

      final progressList = <SyncProgress>[];
      await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

      final last = progressList.lastWhere((p) => p.total > 0);
      expect(
        last.current,
        equals(last.total),
        reason:
            'Final progress event must have current == total so bar reaches 100%',
      );
    },
  );

  test(
    'Pull progress: final event has current == total (bar reaches 100%)',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'A'));
      await world.characters.put(makeChar('c2', name: 'B'));

      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      world.characters.data.clear();
      world.personas.data.clear();
      world.chats.data.clear();

      final progressList = <SyncProgress>[];
      await world.engine.pullEntities(
        onProgress: (p) => progressList.add(p),
        onConflict: (_) {},
      );

      final last = progressList.lastWhere((p) => p.total > 0);
      expect(
        last.current,
        equals(last.total),
        reason:
            'Final progress event must have current == total so bar reaches 100%',
      );
    },
  );

  test('Push progress events are emitted between start and end', () async {
    final world = SyncWorld();

    await world.characters.put(makeChar('c1', name: 'A'));
    await world.characters.put(makeChar('c2', name: 'B'));

    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);

    final progressList = <SyncProgress>[];
    await world.engine.pushEntities(onProgress: (p) => progressList.add(p));

    expect(
      progressList.length,
      greaterThanOrEqualTo(3),
      reason: 'Should have initial + per-item + completion events',
    );

    final initial = firstTaskProgress(progressList);
    expect(
      initial.total,
      greaterThanOrEqualTo(2),
      reason:
          'Initial event should report total >= 2 (characters + singleton types)',
    );

    expect(
      progressList.lastWhere((p) => p.total > 0).current,
      equals(progressList.lastWhere((p) => p.total > 0).total),
      reason: 'Last event should report all items done',
    );
  });

  test(
    'SyncService-style status transitions: idle → syncing → idle on push success',
    () async {
      final world = SyncWorld();
      await world.characters.put(makeChar('c1', name: 'A'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);

      final statusLog = <SyncStatus>[];
      var currentStatus = SyncStatus.idle;
      void trackStatus(SyncStatus s) {
        currentStatus = s;
        statusLog.add(s);
      }

      trackStatus(SyncStatus.syncing);
      await world.engine.pushEntities(onProgress: (_) {});
      trackStatus(SyncStatus.idle);

      expect(
        statusLog,
        equals([SyncStatus.syncing, SyncStatus.idle]),
        reason: 'Status should go idle → syncing → idle after successful push',
      );
      expect(currentStatus, equals(SyncStatus.idle));
    },
  );

  test(
    'SyncService-style status transitions: idle → syncing → error on push failure',
    () async {
      final world = SyncWorld();

      final statusLog = <SyncStatus>[];
      var currentStatus = SyncStatus.idle;
      void trackStatus(SyncStatus s) {
        currentStatus = s;
        statusLog.add(s);
      }

      trackStatus(SyncStatus.syncing);
      try {
        await world.engine.pushEntities(onProgress: (_) {});
        trackStatus(SyncStatus.idle);
      } catch (e) {
        trackStatus(SyncStatus.error);
      }

      expect(
        statusLog,
        equals([SyncStatus.syncing, SyncStatus.idle]),
        reason: 'Pushing with no data should succeed (nothing to push)',
      );
      expect(currentStatus, equals(SyncStatus.idle));
    },
  );

  test('Persona avatar is pushed to cloud and pulled back', () async {
    final deviceA = SyncWorld();
    deviceA.cloud.requireEnsuredParentForUpload = true;

    final avatarBytes = Uint8List.fromList([1, 2, 3, 4, 5]);

    final tmpDir = Directory.systemTemp.createTempSync('glaze_test_avatar');
    final avatarFile = File('${tmpDir.path}/p1.png');
    await avatarFile.writeAsBytes(avatarBytes);

    final persona = Persona(
      id: 'p1',
      name: 'Test',
      avatarPath: avatarFile.path,
    );
    await deviceA.personas.put(persona);

    final manifest = await deviceA.manifestProvider.buildLocalManifest();
    await deviceA.manifestProvider.writeLocalManifest(manifest);

    await deviceA.engine.pushEntities(onProgress: (_) {});

    final avatarCloudPath = personaAvatarCloudPath('p1', 'png');
    expect(
      deviceA.cloud.ensuredFolders,
      contains('$cloudBase/persona_avatars/p1'),
      reason: 'Dropbox upload requires the persona avatar parent folder',
    );
    expect(
      deviceA.cloud.files.containsKey(avatarCloudPath),
      isTrue,
      reason: 'Persona avatar should be uploaded to cloud',
    );

    final deviceB = SyncWorld();
    deviceB.cloud.files.addAll(deviceA.cloud.files);

    await deviceB.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

    final pulled = deviceB.personas.data['p1'];
    expect(pulled, isNotNull, reason: 'Persona should be pulled');
    expect(
      pulled!.avatarPath,
      isNotNull,
      reason: 'Persona avatar path should be set after pull',
    );

    final savedKey = 'avatars/p1.png';
    expect(
      deviceB.images.saved[savedKey],
      isNotNull,
      reason: 'Persona avatar bytes should be saved to image storage',
    );

    try {
      await tmpDir.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'Pull retries missing character and persona avatars after a completed sync',
    () async {
      final dir = Directory.systemTemp.createTempSync('glaze_sync_retry');
      try {
        final world = SyncWorld(imageDirectory: dir);
        await world.characters.put(makeChar('c1', name: 'Card'));
        await world.personas.put(const Persona(id: 'p1', name: 'Profile'));
        world.cloud.files[galleryCloudPath('c1', 'avatar', 'png')] =
            'character bytes';
        world.cloud.files[personaAvatarCloudPath('p1', 'png')] =
            'persona bytes';

        await world.engine.pushEntities(onProgress: (_) {});
        await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});
        expect(world.characters.data['c1']?.avatarPath, 'avatars/c1.png');
        expect(world.personas.data['p1']?.avatarPath, 'avatars/p1.png');

        await File(p.join(dir.path, 'avatars', 'c1.png')).delete();
        await File(p.join(dir.path, 'avatars', 'p1.png')).delete();
        await world.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

        expect(
          await File(p.join(dir.path, 'avatars', 'c1.png')).readAsString(),
          'character bytes',
        );
        expect(
          await File(p.join(dir.path, 'avatars', 'p1.png')).readAsString(),
          'persona bytes',
        );
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'Fresh pull restores gallery entries and retries a failed image download',
    () async {
      final dir = Directory.systemTemp.createTempSync('glaze_sync_gallery');
      try {
        final deviceA = SyncWorld();
        await deviceA.characters.put(
          makeChar('c1', name: 'Card').copyWith(
            gallery: [
              const GalleryEntry(
                id: 'photo',
                characterId: 'c1',
                imagePath: '/source/device/gallery/photo.webp',
                label: 'Portrait',
              ),
            ],
          ),
        );
        await deviceA.engine.pushEntities(onProgress: (_) {});

        final deviceB = SyncWorld(imageDirectory: dir);
        deviceB.cloud.files.addAll(deviceA.cloud.files);
        await deviceB.engine.pullEntities(
          onProgress: (_) {},
          onConflict: (_) {},
        );
        expect(deviceB.characters.data['c1']?.gallery.single.label, 'Portrait');
        expect(
          deviceB.characters.data['c1']?.gallery.single.imagePath,
          'gallery/c1/photo.webp',
        );

        deviceB.cloud.files[galleryCloudPath('c1', 'photo', 'webp')] =
            'gallery bytes';
        await deviceB.engine.pullEntities(
          onProgress: (_) {},
          onConflict: (_) {},
        );
        expect(
          deviceB.characters.data['c1']?.gallery.single.imagePath,
          'gallery/c1/photo.webp',
        );
        expect(
          await File(
            p.join(dir.path, 'gallery', 'c1', 'photo.webp'),
          ).readAsString(),
          'gallery bytes',
        );
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test('Gallery-only edits change the character manifest hash', () async {
    final world = SyncWorld();
    await world.characters.put(makeChar('c1', name: 'Card'));
    final before = await world.manifestProvider.buildLocalManifest();
    await world.characters.put(
      makeChar('c1', name: 'Card').copyWith(
        gallery: [
          const GalleryEntry(
            id: 'photo',
            characterId: 'c1',
            imagePath: 'gallery/c1/photo.png',
          ),
        ],
      ),
    );
    final after = await world.manifestProvider.buildLocalManifest();
    expect(
      after.entries[entryKey('character', 'c1')]?.hash,
      isNot(before.entries[entryKey('character', 'c1')]?.hash),
    );
  });

  test(
    'Push-first restores missing avatar instead of uploading a missing file',
    () async {
      final dir = Directory.systemTemp.createTempSync('glaze_sync_push_retry');
      try {
        final world = SyncWorld(imageDirectory: dir);
        await world.characters.put(
          makeChar('c1', name: 'Card', avatarPath: 'avatars/c1.png'),
        );
        await world.personas.put(
          const Persona(
            id: 'p1',
            name: 'Profile',
            avatarPath: 'avatars/p1.png',
          ),
        );
        final charFile = File(p.join(dir.path, 'avatars', 'c1.png'));
        final personaFile = File(p.join(dir.path, 'avatars', 'p1.png'));
        await charFile.parent.create(recursive: true);
        await charFile.writeAsString('card pixels');
        await personaFile.writeAsString('persona pixels');
        await world.engine.pushEntities(onProgress: (_) {});

        await charFile.delete();
        await personaFile.delete();
        await world.engine.pushEntities(onProgress: (_) {});

        expect(await charFile.readAsString(), 'card pixels');
        expect(await personaFile.readAsString(), 'persona pixels');
        expect(
          world.cloud.files[galleryCloudPath('c1', 'avatar', 'png')],
          'card pixels',
        );
        expect(
          world.cloud.files[personaAvatarCloudPath('p1', 'png')],
          'persona pixels',
        );
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'Push-first continues when both local and cloud avatars are missing',
    () async {
      final dir = Directory.systemTemp.createTempSync(
        'glaze_sync_missing_both',
      );
      try {
        final world = SyncWorld(imageDirectory: dir);
        await world.characters.put(
          makeChar('c1', name: 'Card', avatarPath: 'avatars/c1.png'),
        );
        await world.personas.put(
          const Persona(
            id: 'p1',
            name: 'Profile',
            avatarPath: 'avatars/p1.png',
          ),
        );
        final cardFile = File(p.join(dir.path, 'avatars', 'c1.png'));
        final personaFile = File(p.join(dir.path, 'avatars', 'p1.png'));
        await cardFile.parent.create(recursive: true);
        await cardFile.writeAsString('card pixels');
        await personaFile.writeAsString('persona pixels');
        await world.engine.pushEntities(onProgress: (_) {});

        final manifestPath = cloudPath('manifest', 'manifest');
        final characterPath = cloudPath('character', 'c1');
        final personaPath = cloudPath('persona', 'p1');
        final originalManifest = SyncManifest.fromJson(
          jsonDecode(world.cloud.files[manifestPath]!) as Map<String, dynamic>,
        );
        final originalCharacter = world.cloud.files[characterPath];
        final originalPersona = world.cloud.files[personaPath];
        await cardFile.delete();
        await personaFile.delete();
        world.cloud.files.remove(galleryCloudPath('c1', 'avatar', 'png'));
        world.cloud.files.remove(personaAvatarCloudPath('p1', 'png'));
        await world.characters.put(makeChar('c2', name: 'New card'));

        await world.engine.pushEntities(onProgress: (_) {});
        final pushedManifest = SyncManifest.fromJson(
          jsonDecode(world.cloud.files[manifestPath]!) as Map<String, dynamic>,
        );
        for (final key in [
          entryKey('character', 'c1'),
          entryKey('persona', 'p1'),
        ]) {
          expect(
            pushedManifest.entries[key]?.hash,
            originalManifest.entries[key]?.hash,
          );
        }
        expect(world.cloud.files[characterPath], originalCharacter);
        expect(world.cloud.files[personaPath], originalPersona);
        expect(world.cloud.files[cloudPath('character', 'c2')], isNotNull);

        final conflicts = <SyncConflict>[];
        await world.engine.pullEntities(
          onProgress: (_) {},
          onConflict: conflicts.add,
        );
        expect(conflicts, isEmpty);
        expect(world.characters.data['c1']?.avatarPath, 'avatars/c1.png');
        expect(world.personas.data['p1']?.avatarPath, 'avatars/p1.png');
        await world.engine.pushEntities(onProgress: (_) {});
        expect(world.cloud.files[characterPath], originalCharacter);
        expect(world.cloud.files[personaPath], originalPersona);

        // A later backup/upload can supply the bytes without forcing an
        // unrelated character/persona edit to be accepted or discarded.
        world.cloud.files[galleryCloudPath('c1', 'avatar', 'png')] =
            'restored card pixels';
        world.cloud.files[personaAvatarCloudPath('p1', 'png')] =
            'restored persona pixels';
        await world.engine.pushEntities(onProgress: (_) {});
        expect(await cardFile.readAsString(), 'restored card pixels');
        expect(await personaFile.readAsString(), 'restored persona pixels');
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'A real card edit still pushes when its old avatar is missing',
    () async {
      final dir = Directory.systemTemp.createTempSync('glaze_sync_avatar_edit');
      try {
        final world = SyncWorld(imageDirectory: dir);
        await world.characters.put(
          makeChar('c1', name: 'Before', avatarPath: 'avatars/c1.png'),
        );
        final image = File(p.join(dir.path, 'avatars', 'c1.png'));
        await image.parent.create(recursive: true);
        await image.writeAsString('image bytes');
        await world.engine.pushEntities(onProgress: (_) {});
        final original = await world.manifestProvider.readLocalManifest();

        await image.delete();
        world.cloud.files.remove(galleryCloudPath('c1', 'avatar', 'png'));
        await world.characters.put(
          makeChar('c1', name: 'After', avatarPath: 'avatars/c1.png'),
        );
        await world.engine.pushEntities(onProgress: (_) {});

        expect(
          (jsonDecode(world.cloud.files[cloudPath('character', 'c1')]!)
              as Map<String, dynamic>)['name'],
          'After',
        );
        final manifest = await world.manifestProvider.readLocalManifest();
        expect(
          manifest.entries[entryKey('character', 'c1')]?.hash,
          isNot(original.entries[entryKey('character', 'c1')]?.hash),
        );
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'Binary upload failure does not commit a successful sync manifest',
    () async {
      final dir = Directory.systemTemp.createTempSync('glaze_sync_upload');
      try {
        final world = SyncWorld(imageDirectory: dir);
        final image = File(p.join(dir.path, 'avatars', 'p1.png'));
        await image.parent.create(recursive: true);
        await image.writeAsString('persona pixels');
        await world.personas.put(
          const Persona(
            id: 'p1',
            name: 'Profile',
            avatarPath: 'avatars/p1.png',
          ),
        );
        world.cloud.binaryUploadFailures.add(
          personaAvatarCloudPath('p1', 'png'),
        );

        await expectLater(
          world.engine.pushEntities(onProgress: (_) {}),
          throwsA(isA<SyncQueueAggregateError>()),
        );
        expect(
          world.cloud.files.containsKey(cloudPath('manifest', 'manifest')),
          isFalse,
        );
        expect(
          (await world.manifestProvider.readLocalManifest()).entries,
          isEmpty,
        );
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );

  test('Push strips API keys when includeApiKeys is false', () async {
    final world = SyncWorld();

    final apiConfig = ApiConfig(
      id: 'api1',
      name: 'Test API',
      apiKey: 'sk-secret-key-12345',
      embeddingApiKey: 'emb-secret-67890',
    );
    await world.apiConfigs.put(apiConfig);

    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);

    await world.engine.pushEntities(onProgress: (_) {}, includeApiKeys: false);

    final cloudData =
        world.cloud.files[cloudPath('api_presets', 'api_presets')];
    expect(cloudData, isNotNull);

    final decoded = jsonDecode(cloudData!) as Map<String, dynamic>;
    final items = decoded['items'] as List;
    expect(items, isNotEmpty);

    final pushedApi = items.first as Map<String, dynamic>;
    expect(
      pushedApi['apiKey'],
      equals(''),
      reason: 'API key should be stripped when includeApiKeys=false',
    );
    expect(
      pushedApi['embeddingApiKey'],
      equals(''),
      reason: 'Embedding API key should be stripped when includeApiKeys=false',
    );
    expect(
      pushedApi['name'],
      equals('Test API'),
      reason: 'Non-key fields should be preserved',
    );
  });

  test('Push includes API keys when includeApiKeys is true', () async {
    final world = SyncWorld();

    final apiConfig = ApiConfig(
      id: 'api1',
      name: 'Test API',
      apiKey: 'sk-secret-key-12345',
      embeddingApiKey: 'emb-secret-67890',
    );
    await world.apiConfigs.put(apiConfig);

    final manifest = await world.manifestProvider.buildLocalManifest();
    await world.manifestProvider.writeLocalManifest(manifest);

    await world.engine.pushEntities(onProgress: (_) {}, includeApiKeys: true);

    final cloudData =
        world.cloud.files[cloudPath('api_presets', 'api_presets')];
    expect(cloudData, isNotNull);

    final decoded = jsonDecode(cloudData!) as Map<String, dynamic>;
    final items = decoded['items'] as List;
    final pushedApi = items.first as Map<String, dynamic>;
    expect(
      pushedApi['apiKey'],
      equals('sk-secret-key-12345'),
      reason: 'API key should be included when includeApiKeys=true',
    );
    expect(
      pushedApi['embeddingApiKey'],
      equals('emb-secret-67890'),
      reason: 'Embedding API key should be included when includeApiKeys=true',
    );
  });

  test(
    'needsConflict returns false when hashes match (same data, different timestamps)',
    () async {
      final world = SyncWorld();

      await world.characters.put(makeChar('c1', name: 'Alice'));
      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      world.characters.data.clear();
      world.personas.data.clear();
      world.chats.data.clear();

      final conflicts = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        conflicts,
        isEmpty,
        reason: 'Pull on empty device should produce no conflicts',
      );

      await world.characters.put(makeChar('c1', name: 'Alice'));
      final manifest2 = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest2);

      final conflicts2 = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts2.add(c),
      );

      expect(
        conflicts2,
        isEmpty,
        reason:
            'Same data (same hash) should not conflict even if timestamps differ',
      );
    },
  );

  test(
    'resolveConflict("local") preserves local data — next push uploads it',
    () async {
      final world = SyncWorld();

      final localChar = makeChar('c1', name: 'Local Version');
      await world.characters.put(localChar);

      final cloudChar = makeChar('c1', name: 'Cloud Version');
      final cloudHash = SyncSerialization.computeSyncHash(cloudChar.toJson());
      final cloudManifest = SyncManifest(
        deviceId: 'cloud',
        createdAt: 1000,
        entries: {
          'character:c1': SyncManifestEntry(
            type: 'character',
            id: 'c1',
            path: cloudPath('character', 'c1'),
            updatedAt: 500,
            hash: cloudHash,
          ),
        },
      );

      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );
      world.cloud.files[cloudPath('character', 'c1')] = jsonEncode(
        cloudChar.toJson(),
      );

      final localManifest = await world.manifestProvider.buildLocalManifest();
      final patchedEntries = Map<String, SyncManifestEntry>.from(
        localManifest.entries,
      );
      final charEntry = patchedEntries['character:c1'];
      if (charEntry != null) {
        patchedEntries['character:c1'] = charEntry.copyWith(
          updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
        );
      }
      await world.manifestProvider.writeLocalManifest(
        localManifest.copyWith(lastSync: 5000, entries: patchedEntries),
      );

      final conflicts = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(conflicts.length, 1);

      await world.engine.resolveConflict(conflicts.first, 'local');

      expect(
        world.characters.data['c1']?.name,
        equals('Local Version'),
        reason: 'Keep Local should preserve local data',
      );

      final rebuiltManifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(rebuiltManifest);

      await world.engine.pushEntities(onProgress: (_) {});

      final cloudData = world.cloud.files[cloudPath('character', 'c1')];
      expect(cloudData, isNotNull);
      final pushed = jsonDecode(cloudData!) as Map<String, dynamic>;
      expect(
        pushed['name'],
        equals('Local Version'),
        reason: 'After Keep Local, push should upload local version to cloud',
      );
    },
  );

  test(
    'applyPendingPull downloads remaining items after conflicts resolved',
    () async {
      final world = SyncWorld();

      final cloudChar1 = makeChar('c1', name: 'Alice');
      final cloudHash1 = SyncSerialization.computeSyncHash(cloudChar1.toJson());
      final cloudChar2 = makeChar('c2', name: 'Cloud Bob');
      final cloudHash2 = SyncSerialization.computeSyncHash(cloudChar2.toJson());
      final localChar2 = makeChar('c2', name: 'Local Bob');

      await world.characters.put(localChar2);

      final cloudManifest = SyncManifest(
        deviceId: 'cloud',
        createdAt: 1000,
        entries: {
          'character:c1': SyncManifestEntry(
            type: 'character',
            id: 'c1',
            path: cloudPath('character', 'c1'),
            updatedAt: 500,
            hash: cloudHash1,
          ),
          'character:c2': SyncManifestEntry(
            type: 'character',
            id: 'c2',
            path: cloudPath('character', 'c2'),
            updatedAt: 500,
            hash: cloudHash2,
          ),
        },
      );

      world.cloud.files[cloudPath('manifest', 'manifest')] = jsonEncode(
        cloudManifest.toJson(),
      );
      world.cloud.files[cloudPath('character', 'c1')] = jsonEncode(
        cloudChar1.toJson(),
      );
      world.cloud.files[cloudPath('character', 'c2')] = jsonEncode(
        cloudChar2.toJson(),
      );

      final localManifest = await world.manifestProvider.buildLocalManifest();
      final patchedEntries = Map<String, SyncManifestEntry>.from(
        localManifest.entries,
      );
      final charEntry = patchedEntries['character:c2'];
      if (charEntry != null) {
        patchedEntries['character:c2'] = charEntry.copyWith(
          updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
        );
      }
      await world.manifestProvider.writeLocalManifest(
        localManifest.copyWith(lastSync: 5000, entries: patchedEntries),
      );

      final conflicts = <SyncConflict>[];
      await world.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        world.characters.data['c1'],
        isNotNull,
        reason: 'Non-conflicting character should be pulled immediately',
      );

      expect(conflicts.length, 1);
      expect(conflicts.first.id, equals('c2'));

      await world.engine.resolveConflict(conflicts.first, 'cloud');

      expect(
        world.characters.data['c2']?.name,
        equals('Cloud Bob'),
        reason: 'Cloud version should be applied after resolve',
      );
    },
  );

  test(
    'chat with same session id but different messages surfaces conflict',
    () async {
      final deviceA = SyncWorld();
      await deviceA.characters.put(makeChar('char1', name: 'Alice'));
      await deviceA.chats.put(
        ChatSession(
          id: 's1',
          characterId: 'char1',
          sessionIndex: 0,
          updatedAt: 1000,
          messages: [
            const ChatMessage(
              id: 'm1',
              role: 'assistant',
              content: 'Hello from cloud',
              timestamp: 1000,
            ),
          ],
        ),
      );

      final aManifest = await deviceA.manifestProvider.buildLocalManifest();
      await deviceA.manifestProvider.writeLocalManifest(
        aManifest.copyWith(lastSync: 5000),
      );
      await deviceA.engine.pushEntities(onProgress: (_) {});

      final deviceB = SyncWorld();
      deviceB.cloud.files.addAll(deviceA.cloud.files);
      await deviceB.characters.put(makeChar('char1', name: 'Alice'));
      await deviceB.chats.put(
        ChatSession(
          id: 's1',
          characterId: 'char1',
          sessionIndex: 0,
          updatedAt: 9000,
          messages: [
            const ChatMessage(
              id: 'm2',
              role: 'assistant',
              content: 'Hello from local device',
              timestamp: 9000,
            ),
          ],
        ),
      );

      final bManifest = await deviceB.manifestProvider.buildLocalManifest();
      await deviceB.manifestProvider.writeLocalManifest(
        bManifest.copyWith(lastSync: 8000),
      );

      final conflicts = <SyncConflict>[];
      await deviceB.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        conflicts.any((c) => c.type == 'chat' && c.id == 's1'),
        isTrue,
        reason:
            'Divergent chat content must not be skipped when session ids match',
      );
      expect(
        deviceB.chats.data['s1']?.messages.first.content,
        equals('Hello from local device'),
        reason: 'Unresolved conflict must keep local chat',
      );
    },
  );

  test('chat metadata hash reflects message content, not only session id', () {
    const base = SessionMetadata(
      sessionId: 's1',
      characterId: 'char1',
      sessionIndex: 0,
      updatedAt: 1000,
      messageCount: 0,
      lastMessageContent: '',
      lastMessageTimestamp: 0,
    );
    const withMessages = SessionMetadata(
      sessionId: 's1',
      characterId: 'char1',
      sessionIndex: 0,
      updatedAt: 1000,
      messageCount: 3,
      lastMessageContent: 'Hello',
      lastMessageTimestamp: 2000,
    );

    final idOnlyHash = SyncSerialization.computeSyncHash('s1');
    final metadataHash = SyncSerialization.computeChatMetadataHash(base);
    final divergentHash = SyncSerialization.computeChatMetadataHash(
      withMessages,
    );

    expect(
      metadataHash,
      isNot(equals(idOnlyHash)),
      reason: 'Manifest hash must not be session id alone',
    );
    expect(
      divergentHash,
      isNot(equals(metadataHash)),
      reason: 'Message changes must change the manifest hash',
    );
  });

  test(
    'stale local manifest does not false-conflict characters matching cloud',
    () async {
      final deviceA = SyncWorld();
      await deviceA.characters.put(makeChar('c1', name: 'Alice'));
      await deviceA.characters.put(makeChar('c2', name: 'Bob'));
      final aManifest = await deviceA.manifestProvider.buildLocalManifest();
      await deviceA.manifestProvider.writeLocalManifest(
        aManifest.copyWith(lastSync: 5000),
      );
      await deviceA.engine.pushEntities(onProgress: (_) {});

      final deviceB = SyncWorld();
      deviceB.cloud.files.addAll(deviceA.cloud.files);
      await deviceB.characters.put(makeChar('c1', name: 'Alice'));
      await deviceB.characters.put(makeChar('c2', name: 'Bob'));

      // Stale manifest: wrong hashes but same DB content as cloud.
      final stale = await deviceB.manifestProvider.buildLocalManifest();
      final staleEntries = Map<String, SyncManifestEntry>.from(stale.entries);
      for (final key in ['character:c1', 'character:c2']) {
        final e = staleEntries[key]!;
        staleEntries[key] = e.copyWith(
          hash: 'stale-hash-${e.id}',
          updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
        );
      }
      await deviceB.manifestProvider.writeLocalManifest(
        stale.copyWith(lastSync: 9000, entries: staleEntries),
      );

      final conflicts = <SyncConflict>[];
      await deviceB.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        conflicts.where((c) => c.type == 'character'),
        isEmpty,
        reason: 'Same character data as cloud must not conflict on stale hash',
      );
    },
  );

  test('resolve all cloud pulls data and rebuilds manifest', () async {
    final deviceA = SyncWorld();
    for (var i = 0; i < 27; i++) {
      await deviceA.characters.put(makeChar('c$i', name: 'Cloud $i'));
    }
    final aManifest = await deviceA.manifestProvider.buildLocalManifest();
    await deviceA.manifestProvider.writeLocalManifest(
      aManifest.copyWith(lastSync: 5000),
    );
    await deviceA.engine.pushEntities(onProgress: (_) {});

    final deviceB = SyncWorld();
    deviceB.cloud.files.addAll(deviceA.cloud.files);
    for (var i = 0; i < 27; i++) {
      await deviceB.characters.put(makeChar('c$i', name: 'Local $i'));
    }

    final yManifest = await deviceB.manifestProvider.buildLocalManifest();
    final patched = Map<String, SyncManifestEntry>.from(yManifest.entries);
    for (var i = 0; i < 27; i++) {
      final key = 'character:c$i';
      patched[key] = patched[key]!.copyWith(
        updatedAt: DateTime.now().millisecondsSinceEpoch + 100000,
      );
    }
    await deviceB.manifestProvider.writeLocalManifest(
      yManifest.copyWith(lastSync: 8000, entries: patched),
    );

    final conflicts = <SyncConflict>[];
    await deviceB.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (c) => conflicts.add(c),
    );
    expect(conflicts, hasLength(27));

    final resolvedKeys = conflicts.map((conflict) => conflict.key).toList();
    await deviceB.engine.applyPendingPull(
      onProgress: (_) {},
      resolvedAsCloud: resolvedKeys,
    );

    for (var i = 0; i < 27; i++) {
      expect(deviceB.characters.data['c$i']?.name, equals('Cloud $i'));
    }
    final manifest = await deviceB.manifestProvider.readLocalManifest();
    expect(manifest.lastSync, greaterThan(0));
    final cloudManifest = SyncManifest.fromJson(
      jsonDecode(deviceB.cloud.files[cloudPath('manifest', 'manifest')]!)
          as Map<String, dynamic>,
    );
    final rebuilt = await deviceB.manifestProvider.buildLocalManifest(
      cloudManifest: cloudManifest,
    );
    expect(
      rebuilt.entries['character:c1']?.hash,
      manifest.entries['character:c1']?.hash,
      reason:
          'Finalize must persist hashes from local DB, not stale cloud manifest',
    );
  });

  test('memory_book push/pull per-entity: push → pull syncs entries', () async {
    final deviceA = SyncWorld();

    final mb = makeMemoryBook('s1', updatedAt: 1000);
    await deviceA.memoryBooks.put(mb);
    await deviceA.chats.put(makeChat('s1', charId: 'char1'));

    final manifest = await deviceA.manifestProvider.buildLocalManifest();
    await deviceA.manifestProvider.writeLocalManifest(manifest);
    await deviceA.engine.pushEntities(onProgress: (_) {});

    expect(
      deviceA.cloud.files.containsKey(cloudPath('memory_book', 's1')),
      isTrue,
      reason: 'memory_book should be pushed as a per-entity file',
    );

    final deviceB = SyncWorld();
    deviceB.cloud.files.addAll(deviceA.cloud.files);

    final conflicts = <SyncConflict>[];
    await deviceB.engine.pullEntities(
      onProgress: (_) {},
      onConflict: (c) => conflicts.add(c),
    );

    expect(
      conflicts.where((c) => c.type == 'memory_book'),
      isEmpty,
      reason: 'Empty device should have no memory_book conflicts on first pull',
    );
    expect(
      deviceB.memoryBooks.data['s1'],
      isNotNull,
      reason: 'memory_book should be pulled to device B',
    );
    expect(deviceB.memoryBooks.data['s1']?.sessionId, equals('s1'));
  });

  test(
    'session lorebook overlays push and pull as one session aggregate',
    () async {
      final sourceOverlays = FakeSessionLorebookOverlayStore();
      final deviceA = SyncWorld(sessionLorebookOverlayStore: sourceOverlays);
      const sessionId = 's1';
      final payload = <String, dynamic>{
        '__sessionLorebookOverlays': true,
        'schemaVersion': 1,
        'sessionId': sessionId,
        'overlays': [
          {
            'chatSessionId': sessionId,
            'lorebookId': 'book',
            'entryId': 'entry',
            'baseContent': 'base',
            'baseContentHash': 'base-hash',
            'content': 'evolved',
            'contentHash': 'content-hash',
          },
        ],
      };
      sourceOverlays.data[sessionId] = payload;
      await deviceA.chats.put(makeChat(sessionId, charId: 'char1'));

      await deviceA.engine.pushEntities(onProgress: (_) {});

      final path = cloudPath('session_lorebook_overlays', sessionId);
      expect(deviceA.cloud.files[path], jsonEncode(payload));
      expect(
        deviceA.cloud.ensuredFolders,
        contains('$cloudBase/session_lorebook_overlays'),
      );

      final targetOverlays = FakeSessionLorebookOverlayStore();
      final deviceB = SyncWorld(sessionLorebookOverlayStore: targetOverlays);
      deviceB.cloud.files.addAll(deviceA.cloud.files);
      await deviceB.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      expect(targetOverlays.data[sessionId], payload);
    },
  );

  test(
    'memory_book deletion tombstone propagates to cloud on next push',
    () async {
      final world = SyncWorld();

      final mb = makeMemoryBook('s1', updatedAt: 1000);
      await world.memoryBooks.put(mb);
      await world.chats.put(makeChat('s1', charId: 'char1'));

      final manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.containsKey(cloudPath('memory_book', 's1')),
        isTrue,
      );

      // Simulate deletion: remove from local store + record tombstone
      world.memoryBooks.data.remove('s1');
      world.chats.data.remove('s1');
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('gz_sync_deleted_entries');
      final deleted = raw != null
          ? (jsonDecode(raw) as List).cast<Map<String, dynamic>>().toList()
          : <Map<String, dynamic>>[];
      deleted.add({'type': 'memory_book', 'id': 's1'});
      deleted.add({'type': 'chat', 'id': 's1'});
      await prefs.setString('gz_sync_deleted_entries', jsonEncode(deleted));

      final manifest2 = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest2);

      final deletedEntry = manifest2.entries['memory_book:s1'];
      expect(
        deletedEntry?.deleted,
        isTrue,
        reason: 'Deleted memory_book should appear as tombstone in manifest',
      );
    },
  );

  test('chat conflict detection uses metadata hash and updatedAt', () {
    final localHash = SyncSerialization.computeChatMetadataHash(
      const SessionMetadata(
        sessionId: 's1',
        characterId: 'char1',
        sessionIndex: 0,
        updatedAt: 100,
        messageCount: 0,
        lastMessageContent: '',
        lastMessageTimestamp: 0,
      ),
    );
    final cloudHash = SyncSerialization.computeChatMetadataHash(
      const SessionMetadata(
        sessionId: 's1',
        characterId: 'char1',
        sessionIndex: 0,
        updatedAt: 5000,
        messageCount: 2,
        lastMessageContent: 'Cloud',
        lastMessageTimestamp: 5000,
      ),
    );

    final localEntry = SyncManifestEntry(
      type: 'chat',
      id: 's1',
      path: cloudPath('chat', 's1'),
      updatedAt: 100,
      hash: localHash,
    );
    final cloudEntry = SyncManifestEntry(
      type: 'chat',
      id: 's1',
      path: cloudPath('chat', 's1'),
      updatedAt: 5000,
      hash: cloudHash,
    );

    expect(SyncConflictDetector.needsConflict(localEntry, cloudEntry), isFalse);
    expect(
      SyncConflictDetector.needsConflict(
        localEntry.copyWith(updatedAt: 9000),
        cloudEntry,
      ),
      isTrue,
    );
  });

  test('conflict comparison normalizes legacy manifest seconds', () {
    const localHash = 'local-character';
    const cloudHash = 'cloud-character';
    const path = '/Astoria-dev/characters/guild.json';
    const local = SyncManifestEntry(
      type: 'character',
      id: 'guild',
      path: path,
      updatedAt: 1787088360,
      hash: localHash,
    );

    expect(
      SyncConflictDetector.needsConflict(
        local,
        const SyncManifestEntry(
          type: 'character',
          id: 'guild',
          path: path,
          updatedAt: 1787088359000,
          hash: cloudHash,
        ),
      ),
      isTrue,
      reason: 'A newer local legacy-seconds entry must not be auto-pulled',
    );
    expect(
      SyncConflictDetector.needsConflict(
        local,
        const SyncManifestEntry(
          type: 'character',
          id: 'guild',
          path: path,
          updatedAt: 1787088361000,
          hash: cloudHash,
        ),
      ),
      isFalse,
      reason: 'A genuinely newer cloud entry should still be pulled',
    );
  });

  test(
    'Push skips singleton upload when cloud manifest hash matches but file was wiped',
    () async {
      final world = SyncWorld();
      await world.apiConfigs.put(makeApiConfig('api1', name: 'Test API'));

      final localManifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(localManifest);
      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.containsKey(cloudPath('api_presets', 'api_presets')),
        isTrue,
      );

      // Simulate partial wipe: manifest survives, entity JSON deleted.
      world.cloud.files.remove(cloudPath('api_presets', 'api_presets'));
      expect(
        world.cloud.files.containsKey(cloudPath('manifest', 'manifest')),
        isTrue,
        reason: 'Stale manifest remains after partial wipe',
      );

      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.containsKey(cloudPath('api_presets', 'api_presets')),
        isTrue,
        reason:
            'Push must re-upload api_presets when manifest hash matches '
            'but the JSON file was deleted during wipe',
      );
    },
  );

  test(
    'Pull character does not keep foreign avatarPath when cloud avatar missing',
    () async {
      final deviceA = SyncWorld();
      const androidAvatarPath =
          '/data/user/0/com.glaze/files/avatars/tokyo.png';
      await deviceA.characters.put(
        makeChar('tokyo', name: 'Project Tokyo', avatarPath: androidAvatarPath),
      );

      final manifest = await deviceA.manifestProvider.buildLocalManifest();
      await deviceA.manifestProvider.writeLocalManifest(manifest);
      await deviceA.engine.pushEntities(onProgress: (_) {});

      deviceA.cloud.files.remove(galleryCloudPath('tokyo', 'avatar', 'png'));

      final deviceB = SyncWorld();
      deviceB.cloud.files.addAll(deviceA.cloud.files);

      await deviceB.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      final pulled = deviceB.characters.data['tokyo'];
      expect(pulled, isNotNull);
      expect(
        pulled!.avatarPath,
        isNot(anyOf(contains('/data/user/'), contains('com.glaze'))),
        reason:
            'Foreign device avatarPath must not be stored when cloud avatar '
            'binary is missing',
      );
    },
  );

  test(
    'Pull chat re-fetches character avatar when cloud binary exists',
    () async {
      final deviceA = SyncWorld();
      const androidAvatarPath =
          '/data/user/0/com.glaze/files/avatars/tokyo.png';
      await deviceA.characters.put(
        makeChar('tokyo', name: 'Project Tokyo', avatarPath: androidAvatarPath),
      );
      await deviceA.chats.put(makeChat('s1', charId: 'tokyo'));

      final avatarBytes = Uint8List.fromList([10, 20, 30, 40]);
      deviceA.cloud.files[galleryCloudPath('tokyo', 'avatar', 'png')] =
          String.fromCharCodes(avatarBytes);

      final manifest = await deviceA.manifestProvider.buildLocalManifest();
      await deviceA.manifestProvider.writeLocalManifest(manifest);
      await deviceA.engine.pushEntities(onProgress: (_) {});

      final deviceB = SyncWorld();
      deviceB.cloud.files.addAll(deviceA.cloud.files);
      await deviceB.characters.put(makeChar('tokyo', name: 'Project Tokyo'));

      await deviceB.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      final pulled = deviceB.characters.data['tokyo'];
      expect(pulled?.avatarPath, isNotNull);
      expect(deviceB.images.saved.containsKey('avatars/tokyo.png'), isTrue);
    },
  );

  test(
    'memory_book with local device-specific fields does not false-conflict on pull',
    () async {
      final deviceA = SyncWorld();
      final cloudMb = makeMemoryBook('s1', updatedAt: 1000);
      await deviceA.memoryBooks.put(cloudMb);
      await deviceA.chats.put(makeChat('s1', charId: 'char1'));

      final manifest = await deviceA.manifestProvider.buildLocalManifest();
      await deviceA.manifestProvider.writeLocalManifest(manifest);
      await deviceA.engine.pushEntities(onProgress: (_) {});

      final deviceB = SyncWorld();
      deviceB.cloud.files.addAll(deviceA.cloud.files);
      await deviceB.memoryBooks.put(
        cloudMb.copyWith(updatedAt: 999999, lastProcessedMessageCount: 99),
      );
      await deviceB.chats.put(makeChat('s1', charId: 'char1'));

      final cloudManifest = SyncManifest.fromJson(
        jsonDecode(deviceB.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      final localManifest = await deviceB.manifestProvider.buildLocalManifest(
        cloudManifest: cloudManifest,
      );
      await deviceB.manifestProvider.writeLocalManifest(
        localManifest.copyWith(lastSync: 5000),
      );

      final conflicts = <SyncConflict>[];
      await deviceB.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        conflicts.where((c) => c.type == 'memory_book'),
        isEmpty,
        reason:
            'Semantic memory_book hash ignores device-local updatedAt and '
            'lastProcessedMessageCount (generation LLM settings now live on '
            'PipelineSettings, which is not synced)',
      );
    },
  );

  test(
    'memory_book with local pending drafts does not false-conflict on pull',
    () async {
      final deviceA = SyncWorld();
      final cloudMb = makeMemoryBook('s1', updatedAt: 1000);
      await deviceA.memoryBooks.put(cloudMb);
      await deviceA.chats.put(makeChat('s1', charId: 'char1'));

      final manifest = await deviceA.manifestProvider.buildLocalManifest();
      await deviceA.manifestProvider.writeLocalManifest(manifest);
      await deviceA.engine.pushEntities(onProgress: (_) {});

      final deviceB = SyncWorld();
      deviceB.cloud.files.addAll(deviceA.cloud.files);
      await deviceB.memoryBooks.put(
        cloudMb.copyWith(
          updatedAt: 999999,
          pendingDrafts: const [
            MemoryDraft(
              id: 'draft-local',
              title: 'Local draft',
              content: 'Still being reviewed',
            ),
          ],
        ),
      );
      await deviceB.chats.put(makeChat('s1', charId: 'char1'));

      final cloudManifest = SyncManifest.fromJson(
        jsonDecode(deviceB.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      final localManifest = await deviceB.manifestProvider.buildLocalManifest(
        cloudManifest: cloudManifest,
      );
      await deviceB.manifestProvider.writeLocalManifest(
        localManifest.copyWith(lastSync: 5000),
      );

      final conflicts = <SyncConflict>[];
      await deviceB.engine.pullEntities(
        onProgress: (_) {},
        onConflict: (c) => conflicts.add(c),
      );

      expect(
        conflicts.where((c) => c.type == 'memory_book'),
        isEmpty,
        reason:
            'Local transient pending drafts should not conflict with cloud memory entries',
      );
    },
  );

  test(
    'push records apiKeysIncluded=false in cloud manifest by default',
    () async {
      final world = SyncWorld();
      await world.apiConfigs.put(makeApiConfig('api1', name: 'Test'));
      await world.engine.pushEntities(onProgress: (_) {});

      final raw = world.cloud.files[cloudPath('manifest', 'manifest')];
      expect(raw, isNotNull);
      final manifest = SyncManifest.fromJson(
        jsonDecode(raw!) as Map<String, dynamic>,
      );
      expect(manifest.apiKeysIncluded, isFalse);
    },
  );

  test(
    'Studio preset deletion tombstone propagates to cloud on next push',
    () async {
      SharedPreferences.setMockInitialValues({});
      final world = SyncWorld();
      const preset = StudioPreset(id: 'doomed', name: 'Doomed Preset');
      await world.studioPresets.put(preset);

      var manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.containsKey(cloudPath('studio_preset', 'doomed')),
        isTrue,
      );

      await world.studioPresets.delete('doomed');
      await SyncDeletionTracker.record('studio_preset', 'doomed');

      manifest = await world.manifestProvider.buildLocalManifest();
      await world.manifestProvider.writeLocalManifest(manifest);
      await world.engine.pushEntities(onProgress: (_) {});

      expect(
        world.cloud.files.containsKey(cloudPath('studio_preset', 'doomed')),
        isFalse,
        reason: 'Cloud file should be deleted after tombstone push',
      );

      final cloudManifest = SyncManifest.fromJson(
        jsonDecode(world.cloud.files[cloudPath('manifest', 'manifest')]!)
            as Map<String, dynamic>,
      );
      expect(
        cloudManifest.entries.containsKey(entryKey('studio_preset', 'doomed')),
        isFalse,
        reason: 'Cloud manifest should no longer list the deleted preset',
      );
    },
  );

  test(
    'Studio config syncs by session id and does not resurrect on pull',
    () async {
      SharedPreferences.setMockInitialValues({});
      final source = SyncWorld();
      await source.studioConfigs.put(
        const StudioConfig(sessionId: 's1', enabled: true),
      );

      var manifest = await source.manifestProvider.buildLocalManifest();
      await source.manifestProvider.writeLocalManifest(manifest);
      await source.engine.pushEntities(onProgress: (_) {});

      expect(
        source.cloud.files.containsKey(cloudPath('studio_config', 's1')),
        isTrue,
      );

      SharedPreferences.setMockInitialValues({});
      final target = SyncWorld();
      target.cloud.files.addAll(source.cloud.files);
      await target.engine.pullEntities(onProgress: (_) {}, onConflict: (_) {});

      final pulled = await target.studioConfigs.getById('s1');
      expect(pulled, isNotNull);
      expect(pulled!.sessionId, 's1');
      expect(pulled.enabled, isTrue);

      final repeatConflicts = <SyncConflict>[];
      await target.engine.pullEntities(
        onProgress: (_) {},
        onConflict: repeatConflicts.add,
      );
      expect(
        repeatConflicts.where((conflict) => conflict.type == 'studio_config'),
        isEmpty,
      );
    },
  );
}
