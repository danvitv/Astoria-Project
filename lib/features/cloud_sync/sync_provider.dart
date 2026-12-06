import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../../core/state/db_provider.dart';
import '../../core/state/credential_vault_provider.dart';
import '../../core/state/shared_prefs_provider.dart';
import '../../core/support/cloud_sync_observation.dart';
import '../../core/credentials/cloud_oauth_credential_owner.dart';
import '../../core/credentials/cloud_oauth_record.dart';
import '../../core/credentials/credential_vault.dart';
import 'services/dropbox/dropbox_auth.dart';
import 'services/gdrive/gdrive_auth.dart';
import '../../core/db/repositories/sync_session_consistency_repo.dart';
import '../../core/db/repositories/rewrite_job_history_sync_repo.dart';
import '../../core/db/repositories/memory_event_registry_sync_repo.dart';
import '../../core/db/repositories/memory_event_registry_repo.dart';
import '../../core/db/repositories/memory_consolidation_job_repo.dart';
import '../../core/state/character_folder_provider.dart'
    show characterFolderRepoProvider;
import '../../core/state/lorebook_provider.dart' show saveLorebookActivations;
import '../../shared/theme/theme_preset_storage.dart';
import '../image_gen/image_gen_provider.dart';
import 'adapters/ext_blocks_sync_stores.dart';
import 'adapters/reconciliation_manifest_index.dart';
import 'services/sync_conflict.dart';
import 'services/sync_engine.dart';
import 'services/sync_service.dart';
import 'services/image_style_sync.dart';
import 'services/reconciliation_page_cache.dart';
import 'sync_config.dart';
import 'sync_models.dart';

/// Passive slot: reading it never constructs the sync service or starts OAuth.
final cloudSyncLocalReaderProvider = Provider<CloudSyncObservation Function()>(
  (ref) => ref.watch(_cloudSyncLocalSlotProvider).observe,
);

final _cloudSyncLocalSlotProvider = Provider((ref) => _CloudSyncLocalSlot());

final class _CloudSyncLocalSlot {
  SyncService? _owner;
  int _revision = 0;

  SyncService? get owner => _owner;
  set owner(SyncService? value) {
    _owner = value;
    _revision++;
  }

  CloudSyncObservation observe() {
    final revision = _revision;
    final observed = _owner?.observeLocalSync();
    return CloudSyncObservation(
      observed?.facts,
      () => revision == _revision && (observed?.isCurrent() ?? true),
    );
  }
}

final syncServiceProvider = FutureProvider<SyncService>((ref) async {
  final localSlot = ref.read(_cloudSyncLocalSlotProvider);
  // Capture stable vault/redaction and ORIGINAL prefs producer before any await.
  final vault = ref.watch(credentialVaultProvider);
  final redaction = ref.watch(secretRedactionCoordinatorProvider);
  final originalPreferences = ref.watch(sharedPreferencesProvider.future);
  final dropbox = DropboxAuth(
    credentials: CloudOAuthCredentialOwner(
      vault: vault,
      redaction: redaction,
      originalPreferences: originalPreferences,
      provider: CloudOAuthProvider.dropbox,
    ),
  );
  final gdrive = GDriveAuth(
    redaction: redaction,
    credentials: Platform.isAndroid || Platform.isIOS
        ? null
        : CloudOAuthCredentialOwner(
            vault: vault,
            redaction: redaction,
            originalPreferences: originalPreferences,
            provider: CloudOAuthProvider.gdrive,
          ),
  );
  var disposed = false;
  SyncService? owned;
  ref.onDispose(() {
    disposed = true;
    final service = owned;
    if (service != null) {
      if (identical(localSlot.owner, service)) localSlot.owner = null;
      service.dispose();
    } else {
      dropbox.dispose();
      gdrive.dispose();
    }
  });
  await SyncConfig.load();
  if (disposed) throw StateError('Cloud sync owner retired');

  final imageStorage = await ref.watch(imageStorageProvider.future);
  if (disposed) throw StateError('Cloud sync owner retired');
  final themeStorage = await ThemePresetStorage.create();
  if (disposed) throw StateError('Cloud sync owner retired');
  final appDb = ref.watch(appDbProvider);

  final service = SyncService(
    // Lazy IO under the issuing workflow; the channel's private app data root
    // already owns images and the database. No tokens/account metadata cached.
    reconciliationPageCache: ReconciliationPageCache(
      Directory('${imageStorage.baseDir}/cache/reconciliation-pages-v1'),
    ),
    dropboxAuth: dropbox,
    gdriveAuth: gdrive,
    originalPreferences: originalPreferences,
    redaction: redaction,
    characterRepo: ref.watch(characterRepoProvider),
    chatRepo: ref.watch(chatRepoProvider),
    personaRepo: ref.watch(personaRepoProvider),
    presetRepo: ref.watch(presetRepoProvider),
    apiRepo: ref.watch(apiConfigRepoProvider),
    memoryBookRepo: ref.watch(memoryBookRepoProvider),
    lorebookRepo: ref.watch(lorebookRepoProvider),
    embeddingRepo: ref.watch(embeddingRepoProvider),
    imageStorage: imageStorage,
    themePresetRepo: themeStorage,
    syncImageStyles: (adapter, push, workflowCurrent) async {
      bool current() => !disposed && workflowCurrent();
      if (!current()) throw const CredentialVaultAdmissionDenied();
      final snapshot = await ref
          .read(imageGenSettingsProvider.notifier)
          .captureStyleSync(current);
      await ImageStyleSync.run(
        adapter: adapter,
        push: push,
        local: snapshot.styles,
        readBaseline: snapshot.baseline,
        apply: snapshot.apply,
        checkCurrent: snapshot.checkCurrent,
        isPublic: (text) => redaction.redactor.isKnownSecretFree(text),
      );
    },
    extensionPresetRepo: ExtensionPresetSyncStore(
      ref.watch(extensionPresetsRepoProvider),
    ),
    extensionsSettingsStore: ExtensionsSettingsSyncStore(),
    infoBlockStore: InfoBlockSyncStore(ref.watch(infoBlocksRepoProvider)),
    trackerSnapshotStore: TrackerSnapshotSyncStore(
      ref.watch(trackerSnapshotRepoProvider),
    ),
    trackerValueStore: TrackerValueSyncStore(ref.watch(trackerRepoProvider)),
    studioConfigStore: ref.watch(studioConfigRepoProvider),
    studioPresetStore: ref.watch(studioPresetRepoProvider),
    chatSummaryStore: ChatSummarySyncStore(ref.watch(summaryRepoProvider)),
    characterFolderStore: CharacterFolderSyncStore(
      ref.watch(characterFolderRepoProvider),
    ),
    memoryGraphStore: MemoryGraphSyncStore(ref.watch(appDbProvider)),
    memoryEventRegistryStore: MemoryEventRegistrySyncRepo(
      ref.watch(appDbProvider),
    ),
    characterKnowledgeStore: CharacterKnowledgeSyncStore(
      ref.watch(appDbProvider),
    ),
    sessionLorebookOverlayStore: SessionLorebookOverlaySyncStore(
      ref.watch(appDbProvider),
    ),
    reconciliationStateStore: ReconciliationStateSyncStore(
      ref.watch(appDbProvider),
    ),
    readReconciliationIndex: ReconciliationManifestIndex.forDatabase(
      appDb,
    ).readHashes,
    rewriteJobHistoryStore: RewriteJobHistorySyncRepo(ref.watch(appDbProvider)),
    sessionDeletionStore: ref.watch(sessionDeletionRepoProvider),
    characterDeletionStore: ref.watch(characterDeletionRepoProvider),
    saveLorebookActivations: (activations) {
      // Capture the issuing workflow BEFORE preferences acquisition. Never ask
      // for a later service's publication guard after that await.
      final original = owned!.capturePublicationGuard();
      return saveLorebookActivations(activations, null, () {
        if (disposed || !original()) {
          throw const CredentialVaultAdmissionDenied();
        }
      }, originalPreferences);
    },
    reconcilePulledSessions: SyncSessionConsistencyRepo(
      ref.watch(appDbProvider),
    ).reconcile,
    reconcileMemoryConsolidationJobs: (changes) async {
      final repo = MemoryConsolidationJobRepo(appDb);
      for (final entry in changes.entries) {
        final sourceContextChanged =
            entry.value.contains('chat') || entry.value.contains('memory_book');
        await repo.reconcileAfterSync(
          entry.key,
          sourceContextChanged: sourceContextChanged,
          registryChanged: entry.value.contains('memory_event_registry'),
        );
        if (sourceContextChanged) {
          await MemoryEventRegistryRepo(
            appDb,
          ).reconcileCurrentSources(entry.key);
        }
      }
    },
  );
  owned = service;
  final initializing = service.init();
  final originalWorkflow = service.capturePublicationGuard();
  await initializing;
  if (disposed || !originalWorkflow()) {
    throw StateError('Cloud sync owner retired');
  }

  ref.read(syncProviderProvider.notifier).state = service.provider;
  ref.read(syncConnectedProvider.notifier).state = service.isConnected();
  ref.read(syncAutoEnabledProvider.notifier).state = service.autoSyncEnabled;
  ref.read(syncLastErrorProvider.notifier).state = service.warning;

  localSlot.owner = service;
  return service;
});

final syncStatusProvider = StateProvider<SyncStatus>((ref) => SyncStatus.idle);
final syncProviderProvider = StateProvider<SyncProvider>(
  (ref) => SyncProvider.dropbox,
);
final syncConnectedProvider = StateProvider<bool>((ref) => false);
final syncAutoEnabledProvider = StateProvider<bool>((ref) => false);
final syncConflictsProvider = StateProvider<List<SyncConflict>>((ref) => []);
final syncProgressProvider = StateProvider<SyncProgress?>((ref) => null);
final syncLastErrorProvider = StateProvider<String?>((ref) => null);

final autoSyncMessageCounterProvider = StateProvider<int>((ref) => 0);

void notifySyncMessageGenerated(Ref ref) {
  final autoEnabled = ref.read(syncAutoEnabledProvider);
  if (!autoEnabled) return;

  final counter = ref.read(autoSyncMessageCounterProvider) + 1;
  ref.read(autoSyncMessageCounterProvider.notifier).state = counter;

  final threshold = 5;
  if (counter >= threshold) {
    ref.read(autoSyncMessageCounterProvider.notifier).state = 0;
    final syncAsync = ref.read(syncServiceProvider);
    syncAsync.whenData((service) {
      unawaited(service.tryAutoPush().catchError((_) => false));
    });
  }
}
