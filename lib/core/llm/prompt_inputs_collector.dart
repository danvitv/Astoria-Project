import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/api_config.dart';
import '../models/character.dart';
import '../services/card_rewriter/effective_canon_context_loader.dart';
import '../db/repositories/memory_event_prompt_annotation_loader.dart';
import 'memory_retrieval_mode.dart';
import '../models/chat_message.dart';
import '../models/memory_book.dart';
import '../models/memory_entry_revisions.dart';
import '../state/active_selection_provider.dart';
import '../state/db_provider.dart';
import '../state/global_regex_provider.dart';
import '../state/lorebook_provider.dart';
import '../state/memory_settings_provider.dart';
import '../state/summary_providers.dart';
import 'prompt_builder.dart';
import 'prompt_inputs.dart';
import '../models/ledger_prompt_injection_policy.dart';

typedef ApiConfigInitializer = Future<void> Function();
typedef ActiveApiConfigReader = ApiConfig? Function();
typedef PromptHistoryInjector =
    Future<List<ChatMessage>> Function({
      required String sessionId,
      required List<ChatMessage> messages,
    });
typedef RuntimePromptBlocksReader =
    List<RuntimePromptBlock> Function(String sessionId);

class PromptInputsCollector {
  final Ref _ref;
  final ApiConfigInitializer _initializeApiConfigs;
  final ActiveApiConfigReader _readActiveApiConfig;
  final PromptHistoryInjector _injectHistory;
  final RuntimePromptBlocksReader _readRuntimePromptBlocks;

  static (List<String>, String) _sceneSubjects(
    EffectiveCanonContext context,
    String fallback,
  ) {
    const prefix = 'canon_override:';
    final values = {
      for (final t in context.resolution.activeTrackers) t.name: t.value,
      for (final t in context.manualControls)
        if (t.name.startsWith(prefix)) t.name.substring(prefix.length): t.value,
    };
    final present = <String, String>{};
    for (final part in (values['scene.present_entities'] ?? '').split(
      RegExp(r'[,;\n]+'),
    )) {
      final name = part.trim();
      if (name.isNotEmpty) present[name.toLowerCase()] = name;
    }
    if (present.isEmpty) return ([fallback], 'character_fallback');
    // Stock Ledger records presence. Custom trackers may explicitly name a
    // focal NPC; never infer one from order, goals, or the immediate thread.
    final focus =
        {'scene.focus_npc', 'scene.focus_entity', 'scene.speaker', 'scene.pov'}
            .map((key) => values[key]?.trim().toLowerCase() ?? '')
            .where((name) => name.isNotEmpty)
            .toSet();
    if (focus.length == 1 && present.containsKey(focus.single)) {
      return ([present[focus.single]!], 'ledger_present_focus');
    }
    return (
      present.values.toList(growable: false),
      focus.isEmpty
          ? 'ledger_all_present'
          : 'ledger_unresolved_focus_all_present',
    );
  }

  Future<(List<String>, PromptKnowledgeExclusions)> knowledgeFor(
    MemoryBook? book,
    Character character, {
    EffectiveCanonContext? context,
    void Function(String)? onViewpoint,
  }) async {
    if (book == null ||
        !book.settings.enabled ||
        !_ref.read(memoryGlobalSettingsProvider).enabled ||
        !MemoryRetrievalMode.fromValue(
          book.settings.memoryMode,
        ).isConsolidationMode) {
      return (const <String>[], PromptKnowledgeExclusions.none);
    }
    final loader = MemoryEventPromptAnnotationLoader(_ref.read(appDbProvider));
    final manual = book.settings.knowledgeViewpoint.trim();
    // Historical callers supply the already fenced context, even when Ledger
    // prompt injection is disabled. Never replace an empty prefix with live state.
    final (subjects, reason) = manual.isNotEmpty
        ? ([manual], 'manual')
        : _sceneSubjects(
            context ??
                await _ref
                    .read(effectiveCanonContextLoaderProvider)
                    .loadReadOnly(
                      sessionId: book.sessionId,
                      sourceCharacter: character,
                    ),
            character.name,
          );
    onViewpoint?.call(reason);
    return (
      subjects,
      await loader.knowledgeExclusions(book.sessionId, subjects, book.entries),
    );
  }

  factory PromptInputsCollector(
    Ref ref, {
    required ApiConfigInitializer initializeApiConfigs,
    required ActiveApiConfigReader readActiveApiConfig,
    required PromptHistoryInjector injectHistory,
    required RuntimePromptBlocksReader readRuntimePromptBlocks,
  }) => PromptInputsCollector._(
    ref,
    initializeApiConfigs,
    readActiveApiConfig,
    injectHistory,
    readRuntimePromptBlocks,
  );

  PromptInputsCollector._(
    this._ref,
    this._initializeApiConfigs,
    this._readActiveApiConfig,
    this._injectHistory,
    this._readRuntimePromptBlocks,
  );

  /// Collects raw inputs from DB/providers for isolate-based processing.
  /// Fast path: DB reads only, no memory injection or vector search.
  Future<PromptInputs> collectInputs({
    required String charId,
    required ChatSession? session,
    String? guidanceText,
  }) async {
    final charRepo = _ref.read(characterRepoProvider);
    final presetRepo = _ref.read(presetRepoProvider);
    final personaRepo = _ref.read(personaRepoProvider);
    final lorebookRepo = _ref.read(lorebookRepoProvider);

    final sourceCharacter = await charRepo.getById(
      session?.characterId ?? charId,
    );
    if (sourceCharacter == null) {
      throw StateError('Character not found: $charId');
    }
    final character = sourceCharacter;

    await _initializeApiConfigs();
    final chatApi = _readActiveApiConfig();
    if (chatApi == null || chatApi.mode == 'embedding') {
      throw StateError('No chat API config available');
    }

    final activePresetId = _ref.read(activePresetIdProvider);
    final presetConnections = _ref.read(presetConnectionsProvider);
    final presets = await presetRepo.getAll();
    final preset = getEffectivePreset(
      presets,
      charId,
      session?.id,
      activePresetId,
      presetConnections,
    );

    final personas = await personaRepo.getAll();
    final connections = _ref.read(personaConnectionsProvider);
    final activePersonaId = _ref.read(activePersonaIdProvider);
    final sessionId = session?.id;

    final persona = getEffectivePersona(
      personas,
      charId,
      sessionId,
      activePersonaId,
      connections,
    );

    final sourceLorebooks = await lorebookRepo.getAll();
    final lorebooks = session == null
        ? sourceLorebooks
        : await _ref
              .read(sessionLorebookEvolutionRepoProvider)
              .applyOverlays(sessionId: session.id, lorebooks: sourceLorebooks);
    final lorebookSettings = _ref.read(lorebookSettingsProvider);
    final lorebookActivations = _ref.read(lorebookActivationsProvider);

    final memoryBook = session != null
        ? await _ref.read(memoryBookRepoProvider).getBySessionId(session.id)
        : null;
    final (_, exclusions) = await knowledgeFor(memoryBook, character);
    final summaryContent = session != null && exclusions.entryIds.isEmpty
        ? await _ref.read(summaryServiceProvider).getSummary(session.id)
        : null;
    final memoryEntries = memoryBook == null || session == null
        ? const <MemoryEntry>[]
        : memoryBook.entries
              .where((entry) => !exclusions.entryIds.contains(entry.id))
              .where(
                (entry) =>
                    !MemoryEntryRevisions.isInherited(entry, session.id) ||
                    MemoryEntryRevisions.verifiesStoryAt(
                      entry,
                      session.messages,
                    ),
              )
              .toList();

    final memorySettings = _ref.read(memoryGlobalSettingsProvider);

    var history = exclusions.filter(session?.messages ?? []);
    var runtimePromptBlocks = const <RuntimePromptBlock>[];
    if (session != null) {
      history = await _injectHistory(sessionId: session.id, messages: history);
      history = exclusions.filter(history);
      runtimePromptBlocks = _readRuntimePromptBlocks(session.id);
    }

    return PromptInputs(
      character: character,
      persona: persona,
      preset: preset,
      history: history,
      apiConfig: chatApi,
      sessionVars: session?.sessionVars ?? {},
      globalVars: _ref.read(globalVarsProvider),
      lorebooks: lorebooks,
      lorebookSettings: lorebookSettings,
      lorebookActivations: lorebookActivations,
      summaryContent: summaryContent,
      guidanceText: guidanceText,
      authorsNote: session?.authorsNote,
      characterDepthPrompt: character.depthPrompt,
      characterDepthPromptDepth: character.depthPromptDepth,
      characterDepthPromptRole: character.depthPromptRole,
      globalRegexes: _ref.read(globalRegexProvider).value ?? [],
      memoryEntries: memoryEntries,
      memoryEnabled: memorySettings.enabled,
      memoryMode: memorySettings.memoryMode,
      memoryMaxInjected: memorySettings.maxInjectedEntries,
      memoryExcerptingEnabled:
          memoryBook?.settings.memoryExcerptingEnabled ??
          memorySettings.memoryExcerptingEnabled,
      memoryPackingMode:
          memoryBook?.settings.memoryPackingMode ??
          memorySettings.memoryPackingMode,
      memoryExcerptTokensPerChunk:
          memoryBook?.settings.memoryExcerptTokensPerChunk ??
          memorySettings.memoryExcerptTokensPerChunk,
      memoryExcerptChunksPerEntry:
          memoryBook?.settings.memoryExcerptChunksPerEntry ??
          memorySettings.memoryExcerptChunksPerEntry,
      chunkFirstTopEntries:
          memoryBook?.settings.chunkFirstTopEntries ??
          memorySettings.chunkFirstTopEntries,
      chunkFirstTopChunks:
          memoryBook?.settings.chunkFirstTopChunks ??
          memorySettings.chunkFirstTopChunks,
      memoryKeyMatchMode: memorySettings.keyMatchMode,
      memoryInjectionTarget: memorySettings.injectionTarget,
      memoryMaxInjectedTokens: memoryBook?.settings.maxInjectedTokens,
      memoryMaxInjectionBudgetPercent:
          memoryBook?.settings.maxInjectionBudgetPercent ?? 0.35,
      memoryDiversityAware: memoryBook?.settings.diversityAware ?? true,
      memoryDiversityPenalty: memoryBook?.settings.diversityPenalty ?? 0.15,
      memoryRecencyBoost: memoryBook?.settings.recencyBoost ?? true,
      memoryRecencyHalfLifeDays:
          memoryBook?.settings.recencyHalfLifeDays ?? 100,
      memoryImportanceBoost: memoryBook?.settings.importanceBoost ?? true,
      memoryImportanceWeight: memoryBook?.settings.importanceWeight ?? 0.5,
      memorySourceWindowExclusion:
          memoryBook?.settings.sourceWindowExclusion ?? true,
      memoryQueryIncludeAssistant:
          memoryBook?.settings.queryIncludeAssistant ?? true,
      memoryQueryRecentTurns: memoryBook?.settings.queryRecentTurns ?? 6,
      memoryQueryMaxChars: memoryBook?.settings.queryMaxChars ?? 1500,
      memoryContextBudgetTokens: chatApi.contextSize,
      runtimePromptBlocks: runtimePromptBlocks,
      effectiveCanonProjection: null,
      ledgerPromptInjectionPolicy: disabledLedgerPromptInjectionPolicy,
      // The read-only stamp comparison above proves that this projection did
      // not change while its history snapshot was collected. buildPrompt will
      // still suppress only against messages that survive final token trim.
      ledgerProjectionFreshnessProvenCurrent: false,
    );
  }
}
