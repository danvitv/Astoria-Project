import 'package:glaze_flutter/core/state/character_folder_provider.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/state/preset_folder_provider.dart';
import 'package:glaze_flutter/features/card_rewrite/rewrite_native_owner.dart';
import 'package:glaze_flutter/features/chat/state/chat_native_owner_registry.dart';
import 'package:glaze_flutter/features/extensions/providers/extension_presets_provider.dart';
import 'package:glaze_flutter/features/memory/state/memory_active_drafts_provider.dart';
import 'package:glaze_flutter/features/memory/state/memory_book_revision_provider.dart';
import 'package:glaze_flutter/features/memory/state/memory_native_entry_owner.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_app_control_content_provider.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_app_control_native_domain_provider.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_app_control_native_repair_provider.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_app_control_repair_provider.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_app_control_secondary_provider.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_app_control_session_memory_provider.dart';

/// The real registry composes these dependencies over the fixture's injected
/// DB, even when a Send only uses one preference or backup action. This allows
/// their exact providers, not default database, plugin, or network startup.
final supportActionRegistryFixtureProviders = Set<Object>.unmodifiable({
  supportAppNativeDomainAdaptersProvider,
  supportAppControlContentAdaptersProvider,
  supportAppControlContentMutationPortProvider,
  supportAppControlSessionMemoryProvider,
  supportAppControlSecondaryAdaptersProvider,
  supportAppControlRepairAdaptersProvider,
  supportAppRepairNativePortProvider,
  supportAppNativeRepairPortProvider,
  chatNativeOwnerRegistryProvider,
  memoryNativeEntryOwnerRegistryProvider,
  rewriteNativeReviewOwnerRegistryProvider,
  characterRepoProvider,
  chatRepoProvider,
  personaRepoProvider,
  lorebookRepoProvider,
  presetRepoProvider,
  studioPresetRepoProvider,
  characterFolderRepoProvider,
  presetFolderRepoProvider,
  extensionPresetsRepoProvider,
  extensionPresetsProvider,
  memoryBookRepoProvider,
  memoryCatalogRepoProvider,
  memoryActiveDraftsProvider,
  memoryBookRevisionProvider,
  llmRequestCaptureRepoProvider,
  characterRevisionRepoProvider,
  characterSessionBaselineRepoProvider,
  characterKnowledgeFactRepoProvider,
  appliedCanonTransitionRepoProvider,
  canonTransitionFactRefRepoProvider,
  ledgerRawTrackerStateReaderProvider,
  trackerRepoProvider,
  trackerSnapshotRepoProvider,
  sessionCanonCheckpointRepoProvider,
  ledgerReconciliationCheckpointRepoProvider,
  ledgerReconciliationRunRepoProvider,
  cardEvolutionCollectorRunRepoProvider,
});
