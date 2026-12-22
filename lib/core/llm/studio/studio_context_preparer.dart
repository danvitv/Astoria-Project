import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../../models/api_config.dart';
import '../../models/chat_message.dart' show ChatMessage, TriggeredEntry;
import '../../models/studio_config.dart';
import '../../utils/cast_helpers.dart';
import '../../models/ledger_prompt_injection_mode.dart';
import '../../models/ledger_prompt_injection_policy.dart';
import '../generation_context_inputs.dart';
import '../game_time.dart';
import '../history_assembler.dart';
import '../macro_engine.dart';
import '../memory_selector.dart';
import '../prompt/lorebook_context_resolver.dart';
import '../prompt/memory_block_injector.dart' show finalizeMemoryCoverage;
import '../diagnostics/recorded_memory_entries.dart';
import '../prompt/memory_context_resolver.dart';
import '../prompt/recalled_messages_resolver.dart';
import '../prompt/effective_canon_prompt_materializer.dart';
import '../prompt/effective_canon_prompt_formatter.dart';
import '../prompt/effective_canon_token_packer.dart';
import '../prompt/exact_lorebook_manifest.dart';
import '../prompt/recalled_message_chunk.dart';
import '../prompt/selective_ledger_projection_filter.dart';
import '../prompt_worker.dart';
import '../tokenizer.dart';
import 'studio_context.dart';

final class StudioContextPreparer {
  const StudioContextPreparer();

  /// Exact data admitted to the worker, also available for boundary assertions.
  /// Transport credentials and arbitrary request parameters are not prompt data.
  static GenerationContextInputs snapshotForWorker(
    GenerationContextInputs inputs,
    Set<String> visibleIds,
  ) => _snapshotInputs(inputs, Set.unmodifiable(visibleIds));

  /// Same context preparation as [prepare], using the long-lived prompt worker.
  /// Freeze the explicit window before waiting for worker startup/queueing.
  /// Only selected prompt text travels; swipe variants and UI/runtime metadata
  /// are deliberately absent. Lore scanning still sees the whole source
  /// history, not just the final writer's visible window.
  Future<StudioContext> prepareAsync({
    required GenerationContextInputs inputs,
    required Set<String> visibleMessageIds,
    LedgerPromptInjectionPolicy ledgerPromptInjectionPolicy =
        const LedgerPromptInjectionPolicy(
          presetOptIn: true,
          mode: LedgerPromptInjectionMode.legacy,
        ),
    String consumerPath = 'studio',
    bool disableSourceWindowExclusion = false,
    bool includeMemoryDiagnostics = true,
    String? reasoningTagStartOverride,
    String? reasoningTagEndOverride,
    StudioPreset? studioPreset,
    int? responderContextSize,
    int? responderMaxTokens,
    PromptWorker? worker,
  }) async {
    final useO200k = o200kBaseLoaded;
    final visibleIds = Set<String>.unmodifiable(visibleMessageIds);
    final job = _StudioContextJob(
      inputs: snapshotForWorker(inputs, visibleIds),
      visibleMessageIds: visibleIds,
      ledgerPromptInjectionPolicy: ledgerPromptInjectionPolicy,
      consumerPath: consumerPath,
      disableSourceWindowExclusion: disableSourceWindowExclusion,
      includeMemoryDiagnostics: includeMemoryDiagnostics,
      reasoningTagStartOverride: reasoningTagStartOverride,
      reasoningTagEndOverride: reasoningTagEndOverride,
      studioPreset: studioPreset,
      responderContextSize: responderContextSize,
      responderMaxTokens: responderMaxTokens,
    );
    final sw = Stopwatch()..start();
    final promptWorker = worker ?? await PromptWorker.ensureInitialized();
    final initMs = sw.elapsedMilliseconds;
    // Startup can finish loading main's tokenizer while we await. Count this
    // job with the mode at invocation, not whatever became ready meanwhile.
    final result = await runWithTokenizerMode(
      useO200k,
      () => promptWorker.runTokenized<StudioContext>(
        _prepareStudioContext,
        job,
        payloadBytes: job.payloadBytes,
        debugLabel: consumerPath,
      ),
    );
    debugPrint(
      '[studio-prep] path=$consumerPath '
      'payload=${(job.payloadBytes / 1024).toStringAsFixed(0)}KB '
      'init=${initMs}ms took=${sw.elapsedMilliseconds - initMs}ms '
      'memoryDiagnostics=$includeMemoryDiagnostics',
    );
    return result;
  }

  StudioContext prepare({
    required GenerationContextInputs inputs,
    required Set<String> visibleMessageIds,
    LedgerPromptInjectionPolicy ledgerPromptInjectionPolicy =
        const LedgerPromptInjectionPolicy(
          presetOptIn: true,
          mode: LedgerPromptInjectionMode.legacy,
        ),
    String consumerPath = 'studio',
    bool disableSourceWindowExclusion = false,

    /// Tracker-only contexts can omit the expensive per-candidate diagnostic
    /// pass. Selection, excerpts, packing and all other diagnostics are intact.
    bool includeMemoryDiagnostics = true,

    /// When non-empty, overrides `inputs.apiConfig.reasoningTagStart/End` in
    /// the [MacroContext]. Passed from the Studio preset's
    /// `runtime.reasoningTagStart/End`.
    String? reasoningTagStartOverride,
    String? reasoningTagEndOverride,
    StudioPreset? studioPreset,
    int? responderContextSize,
    int? responderMaxTokens,
  }) {
    final visibleLedgerMessages = inputs.history
        .where(
          (message) =>
              !message.isHidden &&
              !message.isTyping &&
              (message.role == 'user' || message.role == 'assistant') &&
              visibleMessageIds.contains(message.id),
        )
        .toList(growable: false);
    final scanStart =
        visibleLedgerMessages.length >
            ledgerPromptInjectionPolicy.reverseScanDepth
        ? visibleLedgerMessages.length -
              ledgerPromptInjectionPolicy.reverseScanDepth
        : 0;
    final selectionWindow = visibleLedgerMessages.sublist(scanStart);
    final ledger = _materializeLedger(
      inputs: inputs,
      policy: ledgerPromptInjectionPolicy,
      consumerPath: consumerPath,
      visibleMessages: selectionWindow,
      responderContextSize: responderContextSize,
      responderMaxTokens: responderMaxTokens,
    );
    final disabled =
        ledgerPromptInjectionPolicy.effectiveMode ==
        LedgerPromptInjectionMode.disabled;
    final characterKnowledge = disabled
        ? null
        : ledger == null
        ? inputs.characterKnowledgeContent
        : ledger.characterKnowledgeContent;
    final studioSessionState = disabled
        ? null
        : ledger == null
        ? inputs.studioSessionStateContent
        : ledger.studioSessionStateContent;
    final arcContent = disabled
        ? null
        : ledger == null
        ? inputs.arcContent
        : ledger.arcContent;
    final canonOverflow =
        ledger?.packingDiagnostics.requiredOverflowTokens ?? 0;
    final priorMemoryBudget = inputs.memorySelection == null
        ? null
        : inputs.memorySelection!.budgetTokens ??
              inputs.memorySelection!.totalTokens;
    final overflowAllocation = EffectiveCanonOverflowAllocation.allocate(
      requiredOverflowTokens: canonOverflow,
      recallBudgetTokens: 5000,
      memoryBudgetTokens: priorMemoryBudget,
    );
    final recallBudget = overflowAllocation.recallBudgetTokens;
    final memorySelection = _reclaimMemoryBudget(
      inputs.memorySelection,
      overflowAllocation.reclaimedMemoryTokens,
    );
    final baseMacroContext = MacroContext(
      charName: inputs.character.name,
      charDescription: inputs.character.description,
      charScenario: inputs.character.scenario,
      charPersonality: inputs.character.personality,
      charMesExample: inputs.character.mesExample,
      userName: inputs.persona?.name ?? 'User',
      personaPrompt: inputs.persona?.prompt,
      reasoningStart: (reasoningTagStartOverride?.isNotEmpty == true)
          ? reasoningTagStartOverride
          : inputs.apiConfig.reasoningTagStart,
      reasoningEnd: (reasoningTagEndOverride?.isNotEmpty == true)
          ? reasoningTagEndOverride
          : inputs.apiConfig.reasoningTagEnd,
      sessionVars: inputs.sessionVars,
      globalVars: inputs.globalVars,
      charId: inputs.character.id,
      sessionId: inputs.sessionId ?? '',
      summaryContent: inputs.summaryContent,
      guidanceText: inputs.guidanceText,
      macroName: inputs.character.macroName,
      arcContent: arcContent,
      entitiesContent: inputs.entitiesContent,
      studioSessionState: studioSessionState,
      gameTime: inputs.gameTime,
      gameDate: inputs.gameDate,
      gameDay: inputs.gameDay,
    );
    final lore = const LorebookContextResolver().resolve(
      history: inputs.history,
      character: inputs.character,
      sessionId: inputs.sessionId,
      lorebooks: inputs.lorebooks,
      settings: inputs.lorebookSettings,
      activations: inputs.lorebookActivations,
      vectorEntries: inputs.vectorEntries,
      macroContext: baseMacroContext,
      preScannedEntries: inputs.preScannedEntries,
    );
    final exactLorebookManifest = studioPreset == null
        ? null
        : buildExactLorebookManifest(
            entries: lore.mergedEntries,
            characterId: inputs.character.id,
            personaId: inputs.persona?.id ?? '',
            sessionId: inputs.sessionId ?? '',
            presetSnapshotHash: computeHash(jsonEncode(studioPreset.toJson())),
            macroContext: baseMacroContext,
            sourceByEntryKey: {
              for (final entry in lore.mergedEntries)
                '${entry.lorebookId}_${entry.id}':
                    lore
                            .keywordEntries['${entry.lorebookId}_${entry.id}']
                            ?.constant ==
                        true
                    ? 'constant'
                    : lore.keywordEntries.containsKey(
                        '${entry.lorebookId}_${entry.id}',
                      )
                    ? 'keyword'
                    : 'vector',
            },
            classificationByEntryKey: {
              for (final entry in lore.mergedEntries)
                '${entry.lorebookId}_${entry.id}':
                    entry.position == 'matchGlobal'
                    ? inputs.lorebookSettings.injectionPosition
                    : entry.position,
            },
            effectiveCanonProvenance:
                inputs.effectiveCanonRevisionNumber == null ||
                    inputs.effectiveCanonRevisionHash == null
                ? null
                : ExactLorebookEffectiveCanonProvenance(
                    revisionNumber: inputs.effectiveCanonRevisionNumber!,
                    revisionHash: inputs.effectiveCanonRevisionHash!,
                    cacheIdentity: inputs.effectiveCanonCacheIdentity,
                  ),
          );

    final gameTimeState = GameTimeState(
      time: inputs.gameTime,
      date: inputs.gameDate,
      day: int.tryParse(inputs.gameDay ?? ''),
    );
    final memory = memorySelection == null
        ? null
        : const MemoryContextResolver().resolve(
            canon: ledger?.filteredProjection,
            packing: ledger?.packingDiagnostics,
            selection: memorySelection,
            visibleMessageIds: visibleMessageIds,
            disableSourceWindowExclusion: disableSourceWindowExclusion,
            excerptingEnabled: inputs.memoryExcerptingEnabled,
            packingMode: inputs.memoryPackingMode,
            excerptTokensPerChunk: inputs.memoryExcerptTokensPerChunk,
            excerptChunksPerEntry: inputs.memoryExcerptChunksPerEntry,
            chunkFirstTopEntries: inputs.chunkFirstTopEntries,
            chunkFirstTopChunks: inputs.chunkFirstTopChunks,
            summaryExcerpt: inputs.summaryContent,
            gameTime: gameTimeState,
          );
    final memoryHardContent = memory?.content?.hardBlockContent;
    final memoryMacroContent = memory != null
        ? memory.content?.macroContent
        : inputs.memoryMacroContent ?? inputs.memoryContent;
    final loreMacroContent = lore.loreMacroBuffer.join('\n\n');
    final macroContext = baseMacroContext.copyWith(
      charDescription: _prepend(
        lore.loreDescription,
        inputs.character.description,
      ),
      charPersonality: _prepend(
        lore.lorePersonality,
        inputs.character.personality,
      ),
      charScenario: _prepend(lore.loreScenario, inputs.character.scenario),
      lorebooksContent: loreMacroContent,
      memoryContent: memoryMacroContent,
    );
    final visibleHistory = inputs.history
        .where(
          (message) =>
              !message.isHidden &&
              !message.isTyping &&
              visibleMessageIds.contains(message.id),
        )
        .toList(growable: false);
    final history = HistoryAssembler(macroContext).assemble(visibleHistory);
    final recalled = const RecalledMessagesResolver().resolveWithDiagnostics(
      chunks: inputs.recalledMessageChunks,
      visibleMessageIds: visibleMessageIds,
      fallbackContent: inputs.recalledMessagesContent,
      disableSourceWindowExclusion: disableSourceWindowExclusion,
      gameTime: gameTimeState,
      maxTokens: recallBudget,
    );

    final slots = <StudioContextSlot, List<PromptMessage>>{
      for (final slot in StudioContextSlot.values) slot: <PromptMessage>[],
    };
    void add(
      StudioContextSlot slot,
      String? content, {
      String role = 'system',
      int? depth,
    }) {
      final resolved = content?.trim() ?? '';
      if (resolved.isEmpty) return;
      slots[slot]!.add(
        PromptMessage(role: role, content: resolved, depth: depth),
      );
    }

    final characterCard = <String>[
      'Name: ${inputs.character.name}',
      if ((macroContext.charDescription ?? '').trim().isNotEmpty)
        'Description:\n${macroContext.charDescription}',
      if ((inputs.character.systemPrompt ?? '').trim().isNotEmpty)
        'System prompt:\n${inputs.character.systemPrompt}',
      if ((inputs.character.postHistoryInstructions ?? '').trim().isNotEmpty)
        'Post-history instructions:\n${inputs.character.postHistoryInstructions}',
    ].join('\n\n');
    add(StudioContextSlot.characterCard, characterCard);
    add(StudioContextSlot.characterPersonality, macroContext.charPersonality);
    if (inputs.persona != null &&
        inputs.persona!.prompt?.trim().isNotEmpty == true) {
      add(
        StudioContextSlot.userPersona,
        'Name: ${inputs.persona!.name}\n\n${inputs.persona!.prompt}',
      );
    }
    add(StudioContextSlot.scenario, macroContext.charScenario);
    add(StudioContextSlot.exampleDialogue, inputs.character.mesExample);
    final authorsNote = inputs.authorsNote;
    if (authorsNote?.enabled == true) {
      add(
        StudioContextSlot.authorsNote,
        authorsNote!.content,
        role: authorsNote.role,
        depth: authorsNote.depth,
      );
    }
    add(
      StudioContextSlot.summary,
      inputs.summaryContent == null
          ? null
          : '${inputs.summaryPrefix ?? ''}${inputs.summaryContent}',
    );
    // Game-clock macros ({{gametime}} and friends) expand in the packed
    // memory content so Memory Book entries can anchor to in-game time.
    add(
      StudioContextSlot.memory,
      gameTimeState.expandMacros(
        (memory != null ? memoryHardContent : inputs.memoryContent) ?? '',
      ),
    );
    slots[StudioContextSlot.loreBefore]!.addAll(lore.loreBefore);
    slots[StudioContextSlot.loreAfter]!.addAll(lore.loreAfter);
    add(StudioContextSlot.loreMacro, loreMacroContent);
    add(StudioContextSlot.recalledMessages, recalled.content);
    add(StudioContextSlot.characterKnowledge, characterKnowledge);
    add(StudioContextSlot.studioSessionState, studioSessionState);
    final authoritativeClock = gameTimeState.format();
    if (authoritativeClock != null) {
      add(StudioContextSlot.runtimeDynamic, '''<current_game_clock>
$authoritativeClock
This is the authoritative current scene clock. Do not infer an absolute time
from ordinal bells, chimes, strikes, or similar atmosphere unless the setting
explicitly defines that mapping. Keep a continuous scene close to this time.
Independently estimate elapsed time from conversation, travel, waiting, work,
rest, and scene transitions; there is no five-minute cap or numeric-cue requirement.
Honor new user timeskips, including "спустя полчаса" and "следующая сцена",
even if the response does not repeat them. Advance from this clock rather than
freezing it; an immediately continuing moment may keep the same time.
Do not reapply an older timeskip or treat future plans as elapsed time.
</current_game_clock>''');
    }
    add(StudioContextSlot.runtimeDynamic, inputs.guidanceText);
    add(StudioContextSlot.runtimeDynamic, arcContent);
    add(StudioContextSlot.runtimeDynamic, inputs.entitiesContent);
    for (final block in inputs.runtimePromptBlocks) {
      final content = replaceMacros(block.content, macroContext).text;
      add(
        StudioContextSlot.runtimeDynamic,
        content,
        role: block.role.isEmpty ? 'system' : block.role,
        depth: block.depth,
      );
    }

    final baseMemoryCoverage = !includeMemoryDiagnostics
        ? _lightweightMemoryCoverage(inputs, memory)
        : memory == null
        ? inputs.memoryCoverage
        : finalizeMemoryCoverage(
            inputs.memoryCoverage,
            memory.selection,
            memory.excerptSelection,
          );
    final memoryCoverage = {
      ...baseMemoryCoverage,
      RecordedMemoryEntries.field: ?RecordedMemoryEntries.capture(
        inputs.sessionId,
        inputs.memoryCoverage['deniedRevisions'],
        memory?.selection,
        memory?.excerptSelection,
      ),
      if (memory != null) 'budgetTokens': memory.selection.budgetTokens,
      if (ledger != null)
        'effectiveCanonPacking': _packingDiagnostics(
          ledger.packingDiagnostics,
          recallBudget: recallBudget,
          memoryBudget: memorySelection?.budgetTokens,
        ),
    };
    return StudioContext(
      slots: {
        for (final entry in slots.entries)
          entry.key: List<PromptMessage>.unmodifiable(entry.value),
      },
      history: List<PromptMessage>.unmodifiable(history),
      continueInstruction: inputs.continueInstruction,
      sessionVars: Map<String, String>.unmodifiable(inputs.sessionVars),
      globalVars: Map<String, String>.unmodifiable(inputs.globalVars),
      macroContext: macroContext,
      diagnostics: StudioContextDiagnostics(
        triggeredLorebooks: List<TriggeredEntry>.unmodifiable(
          lore.triggeredEntries,
        ),
        triggeredMemories: List<TriggeredEntry>.unmodifiable(
          memory?.triggeredEntries ?? inputs.triggeredMemories,
        ),
        memoryCoverage: Map<String, dynamic>.unmodifiable(
          recalled.withCoverage(memoryCoverage),
        ),
        vectorLoreTokens: lore.vectorLoreTokens,
        visibleMessageIds: Set<String>.unmodifiable(visibleMessageIds),
        ledgerProjectionDiagnostics: ledger?.diagnostics ?? const [],
        ledgerInjectionIdentity:
            ledger?.injectionCacheIdentity ??
            '${ledgerPromptInjectionPolicy.identity}/${inputs.effectiveCanonCacheIdentity}',
        exactLorebookManifest: exactLorebookManifest,
      ),
    );
  }

  Map<String, dynamic> _lightweightMemoryCoverage(
    GenerationContextInputs inputs,
    MemoryContextResolution? memory,
  ) => {
    // Do not forward retrieval diagnostics, fingerprints or selection counters
    // from another window. Only the already resolved packing facts are valid
    // here; raw-recall finalPacking is added by this context's resolver below.
    'diagnosticsOmitted': true,
    'knowledgeFilter': ?inputs.memoryCoverage['knowledgeFilter'],
    if (memory != null) ...{
      'packingMode': inputs.memoryPackingMode,
      'excerptTokensPerChunk': inputs.memoryExcerptTokensPerChunk,
      'excerptChunksPerEntry': inputs.memoryExcerptChunksPerEntry,
      'chunkFirstTopEntries': inputs.chunkFirstTopEntries,
      'chunkFirstTopChunks': inputs.chunkFirstTopChunks,
      'entryIds': [
        for (final item in memory.excerptSelection.items) item.entry.id,
      ],
      'candidatesTotal': memory.selection.allScores.length,
      'excludedBySourceWindow': memory.selection.excludedBySourceWindow,
      'budgetTokens': memory.selection.budgetTokens,
      'budgetTrimmed': memory.excerptSelection.budgetTrimmed,
      'selectedCount': memory.excerptSelection.items.length,
      'selectedTokens': memory.excerptSelection.totalTokens,
      'memoryMacroMissing': false,
    },
  };

  EffectiveCanonPromptMaterialization? _materializeLedger({
    required GenerationContextInputs inputs,
    required LedgerPromptInjectionPolicy policy,
    required String consumerPath,
    required List<ChatMessage> visibleMessages,
    int? responderContextSize,
    int? responderMaxTokens,
  }) {
    final projection = inputs.effectiveCanonProjection;
    if (projection == null) return null;

    return EffectiveCanonPromptMaterializer.materializeSafely(
      SelectiveLedgerProjectionInput(
        policy: policy,
        consumerPath: consumerPath,
        projection: projection,
        visibleMessages: visibleMessages,
        selectedSwipeByMessageId: {
          for (final message in visibleMessages) message.id: message.swipeId,
        },
        focalUserName: inputs.persona?.name ?? '',
        freshness: inputs.ledgerProjectionFreshnessProvenCurrent
            ? LedgerProjectionFreshness.provenCurrent
            : LedgerProjectionFreshness.unknown,
      ),
      sessionId: inputs.sessionId ?? '',
      latestUserText: _latestVisibleText(visibleMessages, 'user'),
      latestAssistantText: _latestVisibleText(visibleMessages, 'assistant'),
      contextSize: responderContextSize ?? inputs.apiConfig.contextSize,
      maxTokens: responderMaxTokens ?? inputs.apiConfig.maxTokens,
    );
  }

  String? _prepend(List<String> prefixes, String? value) {
    if (prefixes.isEmpty) return value;
    final prefix = prefixes.join('\n\n');
    return value?.trim().isNotEmpty == true ? '$prefix\n\n$value' : prefix;
  }
}

String _latestVisibleText(List<ChatMessage> messages, String role) => messages
    .lastWhere(
      (message) => message.role == role,
      orElse: () => const ChatMessage(id: '', role: '', content: ''),
    )
    .content;

MemorySelection? _reclaimMemoryBudget(
  MemorySelection? selection,
  int reclaimTokens,
) {
  if (selection == null || reclaimTokens <= 0) return selection;
  final priorBudget = selection.budgetTokens ?? selection.totalTokens;
  final budget = (priorBudget - reclaimTokens).clamp(0, priorBudget);
  return MemorySelection(
    linksVisibleText: selection.linksVisibleText,
    selectionMode: selection.selectionMode,
    entries: selection.entries,
    allScores: selection.allScores,
    totalTokens: selection.totalTokens,
    budgetTokens: budget,
    entryCap: selection.entryCap,
    budgetTrimmed: selection.budgetTrimmed || budget < selection.totalTokens,
    excludedBySourceWindow: selection.excludedBySourceWindow,
    eventAnnotationsByEntryId: selection.eventAnnotationsByEntryId,
  );
}

Map<String, dynamic> _packingDiagnostics(
  EffectiveCanonPackingDiagnostics diagnostics, {
  required int recallBudget,
  required int? memoryBudget,
}) => {
  'nominalTokens': diagnostics.nominalTokens,
  'hardCeilingTokens': diagnostics.hardCeilingTokens,
  'mandatoryReserveTokens': diagnostics.mandatoryReserveTokens,
  'usedTokens': diagnostics.usedTokens,
  'channelTokens': diagnostics.channelTokens,
  'presentEntityCount': diagnostics.presentEntityCount,
  'spotlightEntityIds': diagnostics.spotlightEntityIds,
  'requiredOverflowTokens': diagnostics.requiredOverflowTokens,
  'tokenizerMode': diagnostics.tokenizerMode,
  'selectionIdentity': diagnostics.selectionIdentity,
  'reclaimedRecallBudgetTokens': 5000 - recallBudget,
  'memoryBudgetTokens': ?memoryBudget,
  'decisions': [
    for (final decision in diagnostics.decisions)
      {
        'itemId': decision.itemId,
        'channel': decision.channel,
        'reason': decision.reason.name,
        'tokenCost': decision.tokenCost,
      },
  ],
};

final class _StudioContextJob {
  const _StudioContextJob({
    required this.inputs,
    required this.visibleMessageIds,
    required this.ledgerPromptInjectionPolicy,
    required this.consumerPath,
    required this.disableSourceWindowExclusion,
    required this.includeMemoryDiagnostics,
    this.reasoningTagStartOverride,
    this.reasoningTagEndOverride,
    this.studioPreset,
    this.responderContextSize,
    this.responderMaxTokens,
  });

  final GenerationContextInputs inputs;
  final Set<String> visibleMessageIds;
  final LedgerPromptInjectionPolicy ledgerPromptInjectionPolicy;
  final String consumerPath;
  final bool disableSourceWindowExclusion;
  final bool includeMemoryDiagnostics;
  final String? reasoningTagStartOverride;
  final String? reasoningTagEndOverride;
  final StudioPreset? studioPreset;
  final int? responderContextSize;
  final int? responderMaxTokens;

  // Size hint for the existing bounded deadline, without encoding the graph.
  int get payloadBytes =>
      inputs.history.fold<int>(
        0,
        (size, message) =>
            size + message.content.length + (message.reasoning?.length ?? 0),
      ) +
      inputs.lorebooks.fold<int>(
        0,
        (size, book) =>
            size +
            book.entries.fold<int>(
              0,
              (size, entry) => size + entry.content.length,
            ),
      ) +
      (inputs.memorySelection?.entries.fold<int>(
            0,
            (size, entry) => size + entry.content.length,
          ) ??
          0) +
      inputs.recalledMessageChunks.fold<int>(
        0,
        (size, chunk) =>
            size + chunk.text.length + (chunk.rawText?.length ?? 0),
      );
}

// A top-level tear-off, never a closure over the calling service or Ref.
StudioContext _prepareStudioContext(Object? input) {
  final job = input as _StudioContextJob;
  return const StudioContextPreparer().prepare(
    inputs: job.inputs,
    visibleMessageIds: job.visibleMessageIds,
    ledgerPromptInjectionPolicy: job.ledgerPromptInjectionPolicy,
    consumerPath: job.consumerPath,
    disableSourceWindowExclusion: job.disableSourceWindowExclusion,
    includeMemoryDiagnostics: job.includeMemoryDiagnostics,
    reasoningTagStartOverride: job.reasoningTagStartOverride,
    reasoningTagEndOverride: job.reasoningTagEndOverride,
    studioPreset: job.studioPreset,
    responderContextSize: job.responderContextSize,
    responderMaxTokens: job.responderMaxTokens,
  );
}

GenerationContextInputs _snapshotInputs(
  GenerationContextInputs inputs,
  Set<String> visibleIds,
) => GenerationContextInputs(
  character: inputs.character,
  persona: inputs.persona,
  history: List<ChatMessage>.unmodifiable([
    for (final message in inputs.history)
      ChatMessage(
        id: message.id,
        role: message.role,
        content: message.content,
        swipeId: message.swipeId,
        isHidden: message.isHidden,
        isTyping: message.isTyping,
        isError: message.isError,
        time: message.time,
        reasoning: visibleIds.contains(message.id) ? message.reasoning : null,
        imagePath: message.imagePath,
        extraImagePaths: List<String>.unmodifiable(message.extraImagePaths),
        imageHidden: message.imageHidden,
      ),
  ]),
  sessionId: inputs.sessionId,
  apiConfig: ApiConfig(
    id: inputs.apiConfig.id,
    contextSize: inputs.apiConfig.contextSize,
    maxTokens: inputs.apiConfig.maxTokens,
    reasoningTagStart: inputs.apiConfig.reasoningTagStart,
    reasoningTagEnd: inputs.apiConfig.reasoningTagEnd,
  ),
  sessionVars: Map<String, String>.unmodifiable(inputs.sessionVars),
  globalVars: Map<String, String>.unmodifiable(inputs.globalVars),
  summaryContent: inputs.summaryContent,
  summaryPrefix: inputs.summaryPrefix,
  memoryContent: inputs.memoryContent,
  memoryMacroContent: inputs.memoryMacroContent,
  guidanceText: inputs.guidanceText,
  continueInstruction: inputs.continueInstruction,
  lorebooks: List.unmodifiable(inputs.lorebooks),
  lorebookSettings: inputs.lorebookSettings,
  lorebookActivations: inputs.lorebookActivations,
  vectorEntries: List.unmodifiable(inputs.vectorEntries),
  authorsNote: inputs.authorsNote,
  memoryCoverage: Map<String, dynamic>.unmodifiable(inputs.memoryCoverage),
  preScannedEntries: inputs.preScannedEntries == null
      ? null
      : List.unmodifiable(inputs.preScannedEntries!),
  triggeredMemories: List.unmodifiable(inputs.triggeredMemories),
  runtimePromptBlocks: List.unmodifiable(inputs.runtimePromptBlocks),
  memorySelection: inputs.memorySelection == null
      ? null
      : MemorySelection(
          linksVisibleText: inputs.memorySelection!.linksVisibleText,
          selectionMode: inputs.memorySelection!.selectionMode,
          entries: List.unmodifiable(inputs.memorySelection!.entries),
          allScores: List.unmodifiable(inputs.memorySelection!.allScores),
          totalTokens: inputs.memorySelection!.totalTokens,
          budgetTokens: inputs.memorySelection!.budgetTokens,
          entryCap: inputs.memorySelection!.entryCap,
          budgetTrimmed: inputs.memorySelection!.budgetTrimmed,
          excludedBySourceWindow:
              inputs.memorySelection!.excludedBySourceWindow,
          eventAnnotationsByEntryId:
              inputs.memorySelection!.eventAnnotationsByEntryId,
        ),
  memoryExcerptingEnabled: inputs.memoryExcerptingEnabled,
  memoryPackingMode: inputs.memoryPackingMode,
  memoryExcerptTokensPerChunk: inputs.memoryExcerptTokensPerChunk,
  memoryExcerptChunksPerEntry: inputs.memoryExcerptChunksPerEntry,
  chunkFirstTopEntries: inputs.chunkFirstTopEntries,
  chunkFirstTopChunks: inputs.chunkFirstTopChunks,
  arcContent: inputs.arcContent,
  entitiesContent: inputs.entitiesContent,
  studioSessionStateContent: inputs.studioSessionStateContent,
  gameTime: inputs.gameTime,
  gameDate: inputs.gameDate,
  gameDay: inputs.gameDay,
  characterKnowledgeContent: inputs.characterKnowledgeContent,
  recalledMessagesContent: inputs.recalledMessagesContent,
  recalledMessageChunks: List.unmodifiable([
    for (final chunk in inputs.recalledMessageChunks)
      RecalledMessageChunk(
        text: chunk.text,
        messageIds: List.unmodifiable(chunk.messageIds),
        ledgerRange: chunk.ledgerRange,
        entryId: chunk.entryId,
        chunkIndex: chunk.chunkIndex,
        score: chunk.score,
        rawText: chunk.rawText,
      ),
  ]),
  effectiveCanonProjection: inputs.effectiveCanonProjection == null
      ? null
      : EffectiveCanonPromptProjection(
          facts: List.unmodifiable(inputs.effectiveCanonProjection!.facts),
          trackers: List.unmodifiable(
            inputs.effectiveCanonProjection!.trackers,
          ),
          unblockedTransitionClaims: List.unmodifiable(
            inputs.effectiveCanonProjection!.unblockedTransitionClaims,
          ),
          transitions: List.unmodifiable(
            inputs.effectiveCanonProjection!.transitions,
          ),
          revisionNumber: inputs.effectiveCanonProjection!.revisionNumber,
          revisionHash: inputs.effectiveCanonProjection!.revisionHash,
          cacheIdentity: inputs.effectiveCanonProjection!.cacheIdentity,
        ),
  effectiveCanonRevisionNumber: inputs.effectiveCanonRevisionNumber,
  effectiveCanonRevisionHash: inputs.effectiveCanonRevisionHash,
  effectiveCanonCacheIdentity: inputs.effectiveCanonCacheIdentity,
  ledgerProjectionFreshnessProvenCurrent:
      inputs.ledgerProjectionFreshnessProvenCurrent,
);
