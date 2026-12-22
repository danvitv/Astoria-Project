import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../db/repositories/embedding_repo.dart';
import '../db/repositories/memory_book_repo.dart';
import '../db/repositories/memory_catalog_repo.dart';
import '../db/repositories/memory_salience_repo.dart';
import '../db/repositories/memory_entity_repo.dart';
import '../models/chat_message.dart';
import '../models/memory_book.dart';
import '../models/memory_entry_revisions.dart';
import '../models/memory_graph.dart';
import '../state/db_provider.dart';
import '../state/memory_settings_provider.dart';
import 'embedding_service.dart';
import 'embedding_types.dart';
import 'chat_message_embedding_service.dart';
import 'memory_budget.dart';
import 'memory_diagnostics.dart';
import 'memory_embedding_service.dart';
import 'prompt/memory_context_resolver.dart';
import 'memory_retrieval_mode.dart';
import 'message_recall_service.dart';
import 'memory_selector.dart';
import 'prompt_worker.dart';
import 'tokenizer.dart';
import 'retrieval_query_builder.dart';
import 'memory/memory_catalog_matcher.dart';
import 'memory/memory_vector_searcher.dart';

export 'memory/memory_catalog_matcher.dart'
    show CatalogMatchResult, MemoryCatalogMatcher;
export 'memory/memory_vector_searcher.dart'
    show MemoryVectorMatchResult, MemoryVectorSearcher;

class MemoryInjectionResult {
  final List<MemoryEntry> entries;
  final String content;
  final String injectionTarget;
  final String macroContent;
  final int totalTokens;
  final int? maxInjectionTokens;
  final bool budgetTrimmed;
  final List<MemoryCandidateScore> diagnostics;
  final MemoryDiagnostics? memoryDiagnostics;
  final int excludedBySourceWindow;
  final int candidatesTotal;

  const MemoryInjectionResult({
    this.entries = const [],
    this.content = '',
    this.injectionTarget = 'hard_block',
    this.macroContent = '',
    this.totalTokens = 0,
    this.maxInjectionTokens,
    this.budgetTrimmed = false,
    this.diagnostics = const [],
    this.memoryDiagnostics,
    this.excludedBySourceWindow = 0,
    this.candidatesTotal = 0,
  });
}

class MemoryCandidateBuildResult {
  final MemorySelection selection;
  final MemoryDiagnostics? diagnostics;
  final MemoryBookSettings? settings;

  const MemoryCandidateBuildResult({
    required this.selection,
    required this.diagnostics,
    this.settings,
  });
}

class MemoryInjectionService {
  final MemoryBookRepo _repo;
  final EmbeddingRepo _embeddingRepo;
  final MemoryCatalogRepo _catalogRepo;
  final MemorySalienceRepo? _salienceRepo;
  final MemoryEntityRepo? _entityRepo;
  final EmbeddingService _embeddingService;
  final MemoryGlobalSettings Function() _readGlobalSettings;
  final PromptWorker? promptWorker;
  late final MemoryVectorSearcher _vectorSearcher;
  late final MemoryCatalogMatcher _catalogMatcher;

  MemoryInjectionService(
    this._repo,
    this._embeddingRepo,
    this._catalogRepo,
    this._embeddingService,
    this._readGlobalSettings, {
    this._salienceRepo,
    this._entityRepo,
    this.promptWorker,
  }) {
    _vectorSearcher = MemoryVectorSearcher(_embeddingRepo, _embeddingService);
    _catalogMatcher = MemoryCatalogMatcher(_catalogRepo);
  }

  /// Build injection candidates + diagnostics. Returns the raw selection
  /// (with source-window exclusion applied) plus all scored candidates
  /// for visibility. The caller is responsible for token-budget
  /// re-finalization if the prompt-window cutoff is known after this
  /// call (see [finalizeWithVisibleWindow]).
  Future<MemorySelection> buildCandidates({
    required String sessionId,
    required List<ChatMessage> history,
    required String currentText,
    EmbeddingConfig? embeddingConfig,
    bool Function()? shouldAbort,
    CancelToken? cancelToken,
    int? contextBudgetTokens,
    Set<String> visibleMessageIds = const {},
  }) async {
    final result = await buildCandidatesWithDiagnostics(
      sessionId: sessionId,
      history: history,
      currentText: currentText,
      embeddingConfig: embeddingConfig,
      shouldAbort: shouldAbort,
      cancelToken: cancelToken,
      contextBudgetTokens: contextBudgetTokens,
      visibleMessageIds: visibleMessageIds,
    );
    if (cancelToken?.isCancelled == true || shouldAbort?.call() == true) {
      return const MemorySelection();
    }
    return result.selection;
  }

  Future<MemoryCandidateBuildResult> buildCandidatesWithDiagnostics({
    MemoryBook? bookSnapshot,
    List<ChatMessage>? provenanceHistory,
    Future<Set<String>> Function(List<MemoryEntry>)? excludedByKnowledge,
    required String sessionId,
    required List<ChatMessage> history,
    required String currentText,
    EmbeddingConfig? embeddingConfig,
    bool Function()? shouldAbort,
    CancelToken? cancelToken,
    int? contextBudgetTokens,
    Set<String> visibleMessageIds = const {},
    Set<String>? allowedSourceMessageIds,
  }) async {
    final sw = Stopwatch()..start();
    history = List.unmodifiable(history);
    visibleMessageIds = Set.unmodifiable(visibleMessageIds);
    allowedSourceMessageIds = allowedSourceMessageIds == null
        ? null
        : Set.unmodifiable(allowedSourceMessageIds);
    bool isAborted() =>
        cancelToken?.isCancelled == true || shouldAbort?.call() == true;
    Future<MemoryCandidateBuildResult> finish(
      MemorySelection selection, {
      MemorySelectionInput? selectionInput,
      MemoryBudgetBreakdown budget = const MemoryBudgetBreakdown(
        source: 'none',
      ),
      MemoryBookSettings? settings,
      String? agenticStatus,
      int? agenticLatencyMs,
    }) async {
      final resolvedSettings = settings ?? const MemoryBookSettings();
      MemoryCandidateBuildResult emptyResult() => MemoryCandidateBuildResult(
        selection: const MemorySelection(),
        settings: settings,
        diagnostics: settings == null
            ? null
            : MemoryDiagnostics.fromSelection(
                const MemorySelection(),
                budget: budget,
                currentText: currentText,
                memoryMode: resolvedSettings.memoryMode,
                factualContinuityGuardEnabled:
                    resolvedSettings.factualContinuityGuardEnabled,
                latencyMs: sw.elapsedMilliseconds,
              ),
      );
      if (isAborted()) {
        sw.stop();
        return emptyResult();
      }
      if (settings == null) {
        sw.stop();
        return MemoryCandidateBuildResult(
          selection: selection,
          diagnostics: null,
        );
      }
      // Both selector token costs and diagnostic chunking use the same warm
      // tokenizer/chunk cache as Studio preparation, never a new tokenizer job.
      final useO200k = o200kBaseLoaded;
      final job = _MemoryCandidateJob(
        selection: selection,
        selectionInput: selectionInput,
        budget: budget,
        settings: settings,
        currentText: currentText,
        agenticStatus: agenticStatus,
        agenticLatencyMs: agenticLatencyMs,
      );
      final worker = promptWorker ?? await PromptWorker.ensureInitialized();
      if (isAborted()) {
        sw.stop();
        return emptyResult();
      }
      final computed = await runWithTokenizerMode(
        useO200k,
        () => worker.runTokenized<MemoryCandidateBuildResult>(
          _computeMemoryCandidates,
          job,
          debugLabel: 'memory-selection',
        ),
      );
      if (isAborted()) {
        sw.stop();
        return emptyResult();
      }
      sw.stop();
      return MemoryCandidateBuildResult(
        selection: computed.selection,
        settings: settings,
        diagnostics: computed.diagnostics?.withLatencyMs(
          sw.elapsedMilliseconds,
        ),
      );
    }

    if (isAborted()) {
      return finish(const MemorySelection());
    }
    final book = bookSnapshot ?? await _repo.getBySessionId(sessionId);
    if (isAborted()) {
      return finish(const MemorySelection());
    }
    if (book == null) {
      return finish(const MemorySelection());
    }

    final gs = _readGlobalSettings();
    if (!gs.enabled || !book.settings.enabled) {
      return finish(const MemorySelection());
    }

    final activeEntries = book.entries
        .where(
          (e) =>
              e.status == 'active' &&
              MemoryEntryRevisions.isUsable(e) &&
              e.content.trim().isNotEmpty &&
              e.source != 'studio_ledger' &&
              e.sourceManifest?.invalidated != true &&
              (allowedSourceMessageIds == null ||
                  e.messageIds.every(allowedSourceMessageIds.contains)) &&
              (allowedSourceMessageIds == null &&
                      !MemoryEntryRevisions.isInherited(e, sessionId) ||
                  MemoryEntryRevisions.verifiesStoryAt(
                    e,
                    provenanceHistory ?? history,
                  )),
        )
        .toList();
    if (activeEntries.isEmpty) return finish(const MemorySelection());

    final retrievalMode = MemoryRetrievalMode.fromValue(
      book.settings.memoryMode,
    );
    if (retrievalMode.isConsolidationMode && excludedByKnowledge != null) {
      final excluded = await excludedByKnowledge(activeEntries);
      activeEntries.removeWhere((entry) => excluded.contains(entry.id));
      if (activeEntries.isEmpty || isAborted()) {
        return finish(const MemorySelection(), settings: book.settings);
      }
    }

    final salienceByEntryId = <String, MemorySalience>{};
    if (_salienceRepo != null &&
        retrievalMode.supports(MemoryRetrievalCapability.salienceEnrichment)) {
      final salienceRows = await _salienceRepo.getBySessionId(sessionId);
      if (isAborted()) {
        return finish(const MemorySelection(), settings: book.settings);
      }
      for (final s in salienceRows) {
        salienceByEntryId[s.memoryEntryId] = s;
      }
    }

    // Entity fusion (Phase G3): match entity names/aliases in query text
    var entityOverlapByEntryId = const <String, int>{};
    if (_entityRepo != null &&
        retrievalMode.supports(MemoryRetrievalCapability.entityEnrichment)) {
      final scanText = MemoryCatalogMatcher.selectorScanText(
        book.settings,
        history,
        currentText,
      );
      final entities = await _entityRepo.getBySessionId(sessionId);
      if (isAborted()) {
        return finish(const MemorySelection(), settings: book.settings);
      }
      if (entities.isNotEmpty) {
        final lowerQuery = scanText.toLowerCase();
        for (final entity in entities) {
          final names = [entity.name, ...entity.aliases];
          if (names.any(
            (n) => n.isNotEmpty && lowerQuery.contains(n.toLowerCase()),
          )) {
            entityOverlapByEntryId = Map.fromEntries([
              ...entityOverlapByEntryId.entries,
            ]);
            entityOverlapByEntryId[entity.memoryEntryId] =
                (entityOverlapByEntryId[entity.memoryEntryId] ?? 0) + 1;
          }
        }
      }
    }

    // Emotional recall (Phase G2): extract emotional context from query
    var queryEmotions = const <String>[];
    if (retrievalMode.supports(MemoryRetrievalCapability.emotionEnrichment)) {
      queryEmotions = RetrievalQueryBuilder.extractEmotionalContext(
        MemoryCatalogMatcher.selectorScanText(
          book.settings,
          history,
          currentText,
        ),
      );
    }

    var vectorMatches = const MemoryVectorMatchResult();
    final keywordMatchedTerms = MemoryCatalogMatcher.keywordMatches(
      activeEntries,
      MemoryCatalogMatcher.selectorScanText(
        book.settings,
        history,
        currentText,
      ),
      book.settings.keyMatchMode,
    );
    final catalogMatches =
        retrievalMode.supports(MemoryRetrievalCapability.catalogMatching)
        ? await _catalogMatcher.match(
            book: book,
            activeEntries: activeEntries,
            history: history,
            currentText: currentText,
          )
        : const CatalogMatchResult();
    if (isAborted()) {
      return finish(const MemorySelection(), settings: book.settings);
    }
    if (gs.vectorSearchEnabled &&
        embeddingConfig != null &&
        embeddingConfig.endpoint.isNotEmpty &&
        history.isNotEmpty) {
      vectorMatches = await _vectorSearcher.search(
        activeEntries,
        history,
        currentText,
        embeddingConfig,
        gs,
        shouldAbort: shouldAbort,
        cancelToken: cancelToken,
      );
      if (isAborted()) {
        return finish(const MemorySelection(), settings: book.settings);
      }
    }

    final budget = MemoryInjectionBudget.describeBudget(
      contextBudgetTokens: contextBudgetTokens,
      percent: book.settings.maxInjectionBudgetPercent,
      absoluteCap: retrievalMode.isLegacy
          ? null
          : book.settings.maxInjectedTokens,
    );

    final selectionInput = MemorySelectionInput(
      selectionMode: retrievalMode.isLegacy ? 'legacy' : 'v2',
      linksVisibleText: retrievalMode.isConsolidationMode
          ? history.reversed
                .where((m) => !m.isHidden && !m.isTyping)
                .take(6)
                .map((m) => m.content)
                .join('\n')
          : null,
      entries: List.unmodifiable(activeEntries),
      vectorScores: vectorMatches.scores,
      vectorMatchedChunks: vectorMatches.chunksByEntryId,
      keywordMatchedTerms: keywordMatchedTerms,
      catalogScores: catalogMatches.scores,
      catalogMatchedTerms: catalogMatches.termsByEntryId,
      visibleMessageIds: Set.unmodifiable(visibleMessageIds),
      maxInjectionTokens: budget.effectiveTokens,
      maxInjectedEntries: book.settings.maxInjectedEntries,
      diversityAware: book.settings.diversityAware,
      diversityPenalty: book.settings.diversityPenalty,
      recencyBoost: book.settings.recencyBoost,
      recencyHalfLifeDays: book.settings.recencyHalfLifeDays,
      importanceBoost: book.settings.importanceBoost,
      importanceWeight: book.settings.importanceWeight,
      sourceWindowExclusion: book.settings.sourceWindowExclusion,
      currentMessageIndex: history.length,
      chunkBudgeting: book.settings.memoryPackingMode == 'chunk_first',
      salienceByEntryId: salienceByEntryId,
      queryEmotions: queryEmotions,
      entityOverlapByEntryId: entityOverlapByEntryId,
      nowSeconds: DateTime.now().millisecondsSinceEpoch ~/ 1000,
    );

    // Agentic read (searchMemory tool) was previously gated by
    // `memoryMode == 'agentic'`, but that mode was removed in Phase 4 of
    // docs/PLAN_AGENTIC_STUDIO.md. Agentic read will be wired as a
    // pre-generation memory tracker in a later phase; until then it is
    // disabled.

    return finish(
      const MemorySelection(),
      selectionInput: selectionInput,
      budget: budget,
      settings: book.settings,
    );
  }

  /// Backwards-compatible facade for callers that still expect an
  /// assembled injection payload in one shot (tokenizer sheet, etc.).
  Future<MemoryInjectionResult> buildInjection({
    required String sessionId,
    required String historyText,
    required int messageCount,
    String? summaryExcerpt,
    List<ChatMessageForSearch>? history,
    String? currentText,
    EmbeddingConfig? embeddingConfig,
    bool Function()? shouldAbort,
    CancelToken? cancelToken,
    int? contextBudgetTokens,
    Set<String> visibleMessageIds = const {},
  }) async {
    final chatHistory = (history ?? const [])
        .map((m) => ChatMessage(id: '', role: m.role, content: m.content))
        .toList();
    final candidateResult = await buildCandidatesWithDiagnostics(
      sessionId: sessionId,
      history: chatHistory,
      currentText: currentText ?? '',
      embeddingConfig: embeddingConfig,
      shouldAbort: shouldAbort,
      cancelToken: cancelToken,
      contextBudgetTokens: contextBudgetTokens,
      visibleMessageIds: visibleMessageIds,
    );
    if (cancelToken?.isCancelled == true || shouldAbort?.call() == true) {
      return const MemoryInjectionResult();
    }
    final selection = candidateResult.selection;
    final settings = candidateResult.settings ?? const MemoryBookSettings();

    if (selection.entries.isEmpty) {
      return MemoryInjectionResult(
        diagnostics: selection.allScores,
        memoryDiagnostics: candidateResult.diagnostics,
        excludedBySourceWindow: selection.excludedBySourceWindow,
        candidatesTotal: selection.allScores.length,
        maxInjectionTokens: selection.budgetTokens,
      );
    }

    final resolved = const MemoryContextResolver().resolve(
      selection: selection,
      visibleMessageIds: const {},
      disableSourceWindowExclusion: false,
      excerptingEnabled: settings.memoryExcerptingEnabled,
      packingMode: settings.memoryPackingMode,
      excerptTokensPerChunk: settings.memoryExcerptTokensPerChunk,
      excerptChunksPerEntry: settings.memoryExcerptChunksPerEntry,
      chunkFirstTopEntries: settings.chunkFirstTopEntries,
      chunkFirstTopChunks: settings.chunkFirstTopChunks,
      summaryExcerpt: summaryExcerpt,
    );
    final excerptSelection = resolved.excerptSelection;
    final maxInjectionTokens = selection.budgetTokens;
    final totalTokens = excerptSelection.totalTokens;

    final injectionTarget = settings.injectionTarget == 'macro'
        ? 'macro'
        : 'hard_block';

    return MemoryInjectionResult(
      entries: excerptSelection.entries,
      content: resolved.content?.hardBlockContent ?? '',
      injectionTarget: injectionTarget,
      macroContent: resolved.content?.macroContent ?? '',
      totalTokens: totalTokens,
      maxInjectionTokens: maxInjectionTokens,
      budgetTrimmed: excerptSelection.budgetTrimmed,
      diagnostics: selection.allScores,
      memoryDiagnostics: candidateResult.diagnostics,
      excludedBySourceWindow: selection.excludedBySourceWindow,
      candidatesTotal: selection.allScores.length,
    );
  }
}

final class _MemoryCandidateJob {
  final MemorySelection selection;
  final MemorySelectionInput? selectionInput;
  final MemoryBudgetBreakdown budget;
  final MemoryBookSettings settings;
  final String currentText;
  final String? agenticStatus;
  final int? agenticLatencyMs;
  const _MemoryCandidateJob({
    required this.selection,
    this.selectionInput,
    required this.budget,
    required this.settings,
    required this.currentText,
    this.agenticStatus,
    this.agenticLatencyMs,
  });
}

// Pure static/top-level callback: never closes over repositories, Ref, tokens
// or network clients. The frozen source window is part of selectionInput.
MemoryCandidateBuildResult _computeMemoryCandidates(Object? input) {
  final job = input as _MemoryCandidateJob;
  final selection = job.selectionInput == null
      ? job.selection
      : MemorySelector.select(job.selectionInput!);
  return MemoryCandidateBuildResult(
    selection: selection,
    settings: job.settings,
    diagnostics: MemoryDiagnostics.fromSelection(
      selection,
      budget: job.budget,
      currentText: job.currentText,
      memoryMode: job.settings.memoryMode,
      factualContinuityGuardEnabled: job.settings.factualContinuityGuardEnabled,
      agenticStatus: job.agenticStatus,
      agenticAttempts: const [],
      agenticLatencyMs: job.agenticLatencyMs,
    ),
  );
}

final memoryInjectionServiceProvider = Provider<MemoryInjectionService>((ref) {
  return MemoryInjectionService(
    ref.watch(memoryBookRepoProvider),
    ref.watch(embeddingRepoProvider),
    ref.watch(memoryCatalogRepoProvider),
    EmbeddingService(),
    () => ref.read(memoryGlobalSettingsProvider),
    salienceRepo: ref.watch(memorySalienceRepoProvider),
    entityRepo: ref.watch(memoryEntityRepoProvider),
  );
});

final memoryEmbeddingServiceProvider = Provider<MemoryEmbeddingService>((ref) {
  return MemoryEmbeddingService(
    ref.watch(embeddingRepoProvider),
    EmbeddingService(),
  );
});

// NEW (patch #3 — memory continuity): chat-message embedding + recall.
// Rationale: raw-message recall is a lossless backstop for the lossy MemoryBook
// compression — chunk=5 messages → embeddings → cosine search →
// `<recalled_messages>` injection (Marinara memory-recall.ts analog).
final chatMessageEmbeddingServiceProvider =
    Provider<ChatMessageEmbeddingService>((ref) {
      return ChatMessageEmbeddingService(
        ref.watch(embeddingRepoProvider),
        EmbeddingService(),
      );
    });

final messageRecallServiceProvider = Provider<MessageRecallService>((ref) {
  return MessageRecallService(
    ref.watch(embeddingRepoProvider),
    EmbeddingService(),
  );
});
