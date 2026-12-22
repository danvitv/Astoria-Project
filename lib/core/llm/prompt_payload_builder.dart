import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dio/dio.dart';

import '../models/api_config.dart';
import '../db/repositories/session_lorebook_evolution_repo.dart';
import '../db/repositories/chat_repo.dart';
import '../db/repositories/chat_message_storage_repo.dart';
import '../models/character.dart';
import '../models/chat_message.dart';
import '../models/historical_message_window.dart';
import '../db/repositories/memory_event_prompt_annotation_loader.dart';
import 'message_recall_source_clock.dart';
import '../utils/cast_helpers.dart';
import '../models/lorebook.dart';
import '../models/memory_book.dart';
import '../models/persona.dart';
import '../models/preset.dart';
import '../models/tracker.dart';
import '../models/ledger_prompt_injection_policy.dart';
import '../state/active_selection_provider.dart';
import '../state/db_provider.dart';
import '../state/global_regex_provider.dart';
import '../state/lorebook_embedding_provider.dart';
import '../state/lorebook_provider.dart';
import '../state/memory_settings_provider.dart';
import '../state/summary_providers.dart';
import 'generation_phase.dart';
import 'memory_injection_service.dart';
import 'memory_retrieval_mode.dart';
import 'game_time.dart';
import 'message_recall_service.dart';
import 'message_recall_query.dart';
import 'memory_selector.dart';
import 'generation_context_inputs.dart';
import 'prompt_builder.dart';
import 'prompt/ledger_tracker_loader.dart';
import 'knowledge/prompt_knowledge.dart';
import 'diagnostics/recorded_memory_entries.dart';
import 'prompt/lorebook_vector_searcher.dart';
import 'prompt_inputs.dart';
import 'prompt_inputs_collector.dart';
import 'prompt/effective_canon_prompt_formatter.dart';
import 'prompt/effective_canon_prompt_materializer.dart';
import 'prompt/selective_ledger_projection_filter.dart';
import '../services/card_rewriter/effective_canon_context_loader.dart';
import 'prompt/prompt_build_stale_exception.dart';

// Re-export for backward compat — tests import this from here.
export 'prompt/studio_session_state_compiler.dart'
    show kCompileStudioSessionStateForTest;

// The ordinary Send can verify recall candidates against SQLite without
// changing the full transcript held by the open chat.
const _indexedRecallDbReads = bool.fromEnvironment(
  'ASTORIA_INDEXED_RECALL_DB_READS',
  defaultValue: true,
);

class PromptPayloadBuilder {
  final Ref _ref;
  final PromptInputsCollector _inputsCollector;
  final ApiConfigInitializer _initializeApiConfigs;
  final ActiveApiConfigReader _readActiveApiConfig;
  final PromptHistoryInjector _injectHistory;
  final RuntimePromptBlocksReader _readRuntimePromptBlocks;
  late final LorebookVectorSearcher _vectorSearcher = LorebookVectorSearcher(
    _ref,
    onDiagnostic: onLorebookVectorSearchDiagnostic,
  );

  final void Function(LorebookVectorSearchDiagnostic diagnostic)?
  onLorebookVectorSearchDiagnostic;

  factory PromptPayloadBuilder(
    Ref ref, {
    required PromptInputsCollector inputsCollector,
    required ApiConfigInitializer initializeApiConfigs,
    required ActiveApiConfigReader readActiveApiConfig,
    required PromptHistoryInjector injectHistory,
    required RuntimePromptBlocksReader readRuntimePromptBlocks,
    Future<List<Tracker>> Function(String sessionId)?
    loadEffectiveLedgerTrackers,
    void Function(LorebookVectorSearchDiagnostic diagnostic)?
    onLorebookVectorSearchDiagnostic,
  }) => PromptPayloadBuilder._(
    ref,
    inputsCollector,
    initializeApiConfigs,
    readActiveApiConfig,
    injectHistory,
    readRuntimePromptBlocks,
    loadEffectiveLedgerTrackers ??
        LedgerTrackerLoader(ref).loadEffectiveLedgerTrackers,
    onLorebookVectorSearchDiagnostic,
  );

  PromptPayloadBuilder._(
    this._ref,
    this._inputsCollector,
    this._initializeApiConfigs,
    this._readActiveApiConfig,
    this._injectHistory,
    this._readRuntimePromptBlocks,
    Future<List<Tracker>> Function(String sessionId) _,
    this.onLorebookVectorSearchDiagnostic,
  );

  /// Collects raw inputs from DB/providers for isolate-based processing.
  /// Fast path: DB reads only, no memory injection or vector search.
  /// Delegates to [PromptInputsCollector].
  Future<PromptInputs> collectInputs({
    required String charId,
    required ChatSession? session,
    String? guidanceText,
  }) => _inputsCollector.collectInputs(
    charId: charId,
    session: session,
    guidanceText: guidanceText,
  );

  Future<PromptPayload> buildFromSession({
    required String charId,
    required ChatSession? session,
    ApiConfig? apiConfigOverride,
    String? guidanceText,
    bool skipVectorSearch = false,
    bool Function()? shouldAbort,
    CancelToken? cancelToken,
  }) async {
    final inputs = await collectGenerationContext(
      charId: charId,
      session: session,
      apiConfigOverride: apiConfigOverride,
      guidanceText: guidanceText,
      skipVectorSearch: skipVectorSearch,
      shouldAbort: shouldAbort,
      cancelToken: cancelToken,
    );
    final preset = await _resolveOrdinaryPreset(shouldAbort: shouldAbort);
    return PromptPayload.fromGenerationContext(
      inputs,
      preset: preset,
      ledgerPromptInjectionPolicy: disabledLedgerPromptInjectionPolicy,
    );
  }

  Future<PromptPayload> buildOrdinaryFromGenerationContext(
    GenerationContextInputs inputs, {
    bool Function()? shouldAbort,
  }) async {
    final preset = await _resolveOrdinaryPreset(shouldAbort: shouldAbort);
    return PromptPayload.fromGenerationContext(
      inputs,
      preset: preset,
      ledgerPromptInjectionPolicy: disabledLedgerPromptInjectionPolicy,
    );
  }

  /// Collects all live generation source data without selecting or reading an
  /// ordinary preset. Request compilers attach their own typed configuration.
  Future<GenerationContextInputs> collectGenerationContext({
    required String charId,
    required ChatSession? session,
    ApiConfig? apiConfigOverride,
    String? guidanceText,
    String? continueInstruction,
    bool skipVectorSearch = false,
    bool includeEffectiveCanon = false,
    bool readOnlyEffectiveCanon = false,
    String? excludeSnapshotMessageId,
    bool allowRemoteRetrieval = true,
    bool recordRecallRetrievalDecisions = false,
    bool Function()? shouldAbort,
    CancelToken? cancelToken,
    void Function(GenerationPhase)? onPhase,
  }) async {
    final collectionWatch = Stopwatch()..start();
    void traceCollection(String stage) {
      debugPrint(
        '[context-collection] session=${session?.id ?? '-'} '
        't+${collectionWatch.elapsedMilliseconds}ms $stage',
      );
    }

    void throwIfAborted() {
      if (shouldAbort?.call() == true) {
        throw const _GenerationAbortedException();
      }
    }

    throwIfAborted();
    onPhase?.call(GenerationPhase.preparing);
    final charRepo = _ref.read(characterRepoProvider);
    final personaRepo = _ref.read(personaRepoProvider);
    final lorebookRepo = _ref.read(lorebookRepoProvider);

    final effectiveCharId = session?.characterId ?? charId;
    final sourceCharacter = await charRepo.getById(effectiveCharId);
    traceCollection('source character loaded');
    throwIfAborted();
    if (sourceCharacter == null) {
      throw StateError('Character not found: $effectiveCharId');
    }
    HistoricalMessageWindow? historicalWindow;
    if (session != null && excludeSnapshotMessageId != null) {
      final durable = await _ref.read(chatRepoProvider).getById(session.id);
      throwIfAborted();
      if (durable == null) throw StateError('Historical session is missing.');
      historicalWindow = HistoricalMessageWindow.before(
        durable.messages,
        excludeSnapshotMessageId,
      );
      session = session.copyWith(messages: historicalWindow.messages);
      traceCollection('historical window loaded');
    }
    final effectiveContext = session == null || !includeEffectiveCanon
        ? null
        : readOnlyEffectiveCanon
        ? await _ref
              .read(effectiveCanonContextLoaderProvider)
              .loadReadOnly(
                sessionId: session.id,
                sourceCharacter: sourceCharacter,
                excludeSnapshotMessageId: excludeSnapshotMessageId,
              )
        : await _ref
              .read(effectiveCanonContextLoaderProvider)
              .load(
                sessionId: session.id,
                sourceCharacter: sourceCharacter,
                excludeSnapshotMessageId: excludeSnapshotMessageId,
              );
    traceCollection('effective canon loaded');
    final character = effectiveContext?.character ?? sourceCharacter;
    throwIfAborted();
    EffectiveCanonPromptProjection? effectiveProjection;
    var restricted = false;

    await _initializeApiConfigs();
    traceCollection('api configs initialized');
    throwIfAborted();
    final chatApi = apiConfigOverride ?? _readActiveApiConfig();
    if (chatApi == null || chatApi.mode == 'embedding') {
      throw StateError('No chat API config available');
    }

    final personas = await personaRepo.getAll();
    traceCollection('personas loaded');
    throwIfAborted();
    final connections = _ref.read(personaConnectionsProvider);
    final activePersonaId = _ref.read(activePersonaIdProvider);
    final sessionId = session?.id;

    final persona = getEffectivePersona(
      personas,
      effectiveCharId,
      sessionId,
      activePersonaId,
      connections,
    );

    final sourceLorebooks = await lorebookRepo.getAll();
    final effectiveLorebooks = session == null
        ? EffectiveSessionLorebooks(
            lorebooks: sourceLorebooks,
            overlayTargets: const {},
          )
        : await _ref
              .read(sessionLorebookEvolutionRepoProvider)
              .resolveEffectiveLorebooks(
                sessionId: session.id,
                lorebooks: sourceLorebooks,
                historicalWindow: historicalWindow,
              );
    final lorebooks = effectiveLorebooks.lorebooks;
    traceCollection('lorebooks loaded');
    throwIfAborted();
    final lorebookSettings = _ref.read(lorebookSettingsProvider);
    final lorebookActivations = _ref.read(lorebookActivationsProvider);

    String? summaryContent;
    Map<String, dynamic> memoryCoverage = {};
    List<TriggeredEntry> triggeredMemories = [];
    List<RuntimePromptBlock> runtimePromptBlocks = const [];
    List<ChatMessage> history = session?.messages ?? [];
    Map<String, String> sessionVars = session?.sessionVars ?? {};
    List<LorebookEntry> vectorEntries = [];
    MemorySelection? memorySelection;
    var memoryInjectionTarget = 'hard_block';
    // NEW (patch #3): raw-message recall content for <recalled_messages>.
    String? recalledMessagesContent;
    List<RecalledMessageChunk> recalledMessageChunks = const [];
    final g = _ref.read(memoryGlobalSettingsProvider);
    MemoryBook? memoryBook;
    var memoryGraphEnabled = g.enabled;
    if (memoryGraphEnabled && sessionId != null) {
      memoryBook = await _ref
          .read(memoryBookRepoProvider)
          .getBySessionId(sessionId);
      traceCollection('memory book loaded');
      throwIfAborted();
      memoryGraphEnabled = memoryBook?.settings.enabled ?? true;
    }
    var memorySettings = MemoryBookSettings(
      enabled: g.enabled,
      memoryMode: g.memoryMode,
      memoryExcerptingEnabled: g.memoryExcerptingEnabled,
      memoryPackingMode: g.memoryPackingMode,
      memoryExcerptTokensPerChunk: g.memoryExcerptTokensPerChunk,
      memoryExcerptChunksPerEntry: g.memoryExcerptChunksPerEntry,
      chunkFirstTopEntries: g.chunkFirstTopEntries,
      chunkFirstTopChunks: g.chunkFirstTopChunks,
    );

    if (session != null) {
      String? viewpoint;
      final (subjects, exclusions) = await _inputsCollector.knowledgeFor(
        memoryBook,
        character,
        context: effectiveContext,
        onViewpoint: (reason) => viewpoint = reason,
      );
      restricted = exclusions.entryIds.isNotEmpty;
      (int, int, int)? canonExclusions;
      if (effectiveContext != null) {
        effectiveProjection = projectPromptKnowledge(
          effectiveContext,
          subjects: subjects,
          exclusions: exclusions,
          messages: session.messages,
          onExclusions: (facts, trackers, transitions) =>
              canonExclusions = (facts, trackers, transitions),
        );
      }
      throwIfAborted();
      // Keep the session intact for provenance validation and indexed Send's
      // identity proof. Only the projected transcript may feed prompt queries.
      final narrative = exclusions.filter(session.messages);
      history = exclusions.filter(
        await _injectHistory(sessionId: session.id, messages: narrative),
      );
      traceCollection('history injected');
      throwIfAborted();
      runtimePromptBlocks = _readRuntimePromptBlocks(session.id);

      final summaryService = _ref.read(summaryServiceProvider);
      // Summary has no per-claim provenance, including prior summary carryover.
      summaryContent = historicalWindow == null && exclusions.entryIds.isEmpty
          ? await summaryService.getSummary(session.id)
          : null;
      traceCollection('summary loaded');
      throwIfAborted();

      final memoryService = _ref.read(memoryInjectionServiceProvider);
      final embeddingConfig = _ref.read(embeddingConfigProvider);
      final currentText = narrative.lastOrNull?.content ?? '';

      // Run memory candidate collection and lorebook vector search in
      // parallel. They hit different data sources and are independent;
      // sequential execution doubles wall-clock time when the embedding
      // endpoint is slow. The final memory refilter against the visible
      // window happens later inside buildPrompt (see
      // docs/INVARIANTS.md §5.5).
      final retrievalWatch = Stopwatch()..start();
      final lorebookFuture = (!skipVectorSearch && allowRemoteRetrieval)
          ? _vectorSearcher
                .search(
                  narrative,
                  currentText,
                  character.world,
                  character,
                  lorebooks: lorebooks,
                  sessionOverlayTargets: effectiveLorebooks.overlayTargets,
                  chatId: session.id,
                  cancelToken: cancelToken,
                )
                .timeout(const Duration(seconds: 30), onTimeout: () => const [])
          : Future<List<LorebookEntry>>.value(const []);

      var deniedRevisions = const <String>[];
      final memoryFuture =
          allowRemoteRetrieval && memoryGraphEnabled && memoryBook != null
          ? memoryService.buildCandidatesWithDiagnostics(
              bookSnapshot: memoryBook,
              provenanceHistory: session.messages,
              excludedByKnowledge: (active) async {
                deniedRevisions = RecordedMemoryEntries.denied(
                  session!.id,
                  active.where((e) => exclusions.entryIds.contains(e.id)),
                );
                return exclusions.entryIds;
              },
              sessionId: session.id,
              history: narrative,
              currentText: currentText,
              embeddingConfig: embeddingConfig,
              shouldAbort: shouldAbort,
              cancelToken: cancelToken,
              contextBudgetTokens: chatApi.contextSize,
              allowedSourceMessageIds: historicalWindow?.byId.keys.toSet(),
            )
          : Future.value(
              MemoryCandidateBuildResult(
                selection: const MemorySelection(),
                diagnostics: null,
                settings: memoryBook?.settings,
              ),
            );

      // NEW (patch #3): raw-message recall — cosine search over
      // `sourceType='chat_message'` chunks embedded by
      // ChatMessageEmbeddingService after each generation. Lossless
      // backstop for the lossy MemoryBook compression. Empty / no-op when
      // embeddingConfig.endpoint is empty or no chunks exist yet.
      // Rationale (patch #3): raw-message recall is a lossless backstop for
      // the lossy MemoryBook compression — chunk=5 messages → cosine search →
      // `<recalled_messages>` injection (Marinara memory-recall analog).
      final recallParticipantAliases = <String>{
        character.name,
        ...subjects,
        if (persona != null) persona.name,
      };
      for (final tracker
          in effectiveContext?.committedTrackers ?? const <Tracker>[]) {
        if (tracker.name != 'scene.present_entities') continue;
        recallParticipantAliases.addAll(
          tracker.value
              .split(RegExp(r'[;,\n]+'))
              .map((String name) => name.trim())
              .where((String name) => name.isNotEmpty),
        );
      }
      final recallDb = _ref.read(appDbProvider);
      final recallState =
          _indexedRecallDbReads &&
              allowRemoteRetrieval &&
              !includeEffectiveCanon &&
              continueInstruction == null &&
              historicalWindow == null
          ? ChatRepo.appendedStorageFor(recallDb, session)
          : null;
      final recallStorage = ChatMessageStorageRepo(recallDb);
      Future<bool> recallCurrent() async =>
          _ref.mounted &&
          identical(_ref.read(appDbProvider), recallDb) &&
          await ChatRepo.isAppendedStorageCurrent(recallDb, session!) &&
          _ref.mounted &&
          identical(_ref.read(appDbProvider), recallDb);
      Future<Map<String, IndexedRecallSource>?> readIndexedSources(
        Set<String> ids,
      ) async {
        if (!await recallCurrent()) return null;
        final result = <String, IndexedRecallSource>{};
        final keys = ids.toList(growable: false);
        for (
          var i = 0;
          i < keys.length;
          i += ChatMessageStorageRepo.maxReadPage
        ) {
          if (shouldAbort?.call() == true || cancelToken?.isCancelled == true) {
            return null;
          }
          final end = (i + ChatMessageStorageRepo.maxReadPage).clamp(
            0,
            keys.length,
          );
          final batch = await recallStorage.readByIds(
            recallState!,
            keys.sublist(i, end).toSet(),
          );
          if (batch == null) return null;
          final ambiguous = <String>{};
          for (final item in batch) {
            final id = item.message.id;
            if (ambiguous.contains(id)) continue;
            if (result.remove(id) != null) {
              ambiguous.add(id);
              continue;
            }
            result[id] = (
              message: item.message,
              position: item.row.positionKey,
            );
          }
        }
        return result;
      }

      Future<List<ChatMessage>?> readNeighbors(
        String anchorId,
        int position, {
        required bool backwards,
      }) async {
        const limit = 32;
        while (true) {
          if (shouldAbort?.call() == true || cancelToken?.isCancelled == true) {
            return null;
          }
          final page = backwards
              ? await recallStorage.readPageBefore(
                  recallState!,
                  position: position,
                  limit: limit,
                )
              : await recallStorage.readPageAfter(
                  recallState!,
                  position: position,
                  limit: limit,
                );
          if (page == null) return null;
          for (final row in backwards ? page.reversed : page) {
            final message = row.message;
            // Same-role rows are barriers even when hidden or empty.
            if (message.role == (backwards ? 'assistant' : 'user')) {
              return const [];
            }
            if (message.id != anchorId &&
                message.role == (backwards ? 'user' : 'assistant') &&
                !message.isHidden &&
                !message.isTyping &&
                !message.isError &&
                message.content.trim().isNotEmpty) {
              return [message];
            }
          }
          if (page.length < limit) return const [];
          position = (backwards ? page.first : page.last).row.positionKey;
        }
      }

      final recallFuture = allowRemoteRetrieval
          ? _ref
                .read(messageRecallServiceProvider)
                .recall(
                  sessionId: session.id,
                  currentText: currentText,
                  config: embeddingConfig,
                  recentHistory: narrative,
                  cancelToken: cancelToken,
                  shouldAbort: shouldAbort,
                  allowedSourceMessageIds: exclusions.messageIds.isEmpty
                      ? historicalWindow?.byId.keys.toSet()
                      : {for (final m in narrative) m.id},
                  sourceMessages: recallState != null
                      ? null
                      : {
                          for (final message in session.messages)
                            message.id: message,
                        },
                  readPositionedIndexedSources: recallState == null
                      ? null
                      : readIndexedSources,
                  readIndexedContinuityNeighbors: recallState == null
                      ? null
                      : readNeighbors,
                  indexedSourcesCurrent: recallState == null
                      ? null
                      : recallCurrent,
                  participantAliases: recallParticipantAliases,
                  recordRetrievalDecisions: recordRecallRetrievalDecisions,
                )
                .timeout(
                  const Duration(seconds: 30),
                  onTimeout: () => MessageRecallResult(
                    reason: MessageRecallReason.timeout,
                    query: MessageRecallQuery.build(
                      currentText: currentText,
                      history: narrative,
                    ),
                  ),
                )
          : Future.value(
              MessageRecallResult(
                reason: MessageRecallReason.remoteDisabled,
                query: MessageRecallQuery.build(
                  currentText: currentText,
                  history: narrative,
                ),
              ),
            );

      traceCollection('retrieval launched');
      throwIfAborted();
      onPhase?.call(GenerationPhase.retrieving);
      final timedLorebookFuture = lorebookFuture.then((result) {
        debugPrint(
          '[retrieval] session=$sessionId lorebook done in '
          '${retrievalWatch.elapsedMilliseconds}ms entries=${result.length}',
        );
        return result;
      });
      final timedMemoryFuture = memoryFuture.then((result) {
        debugPrint(
          '[retrieval] session=$sessionId memory done in '
          '${retrievalWatch.elapsedMilliseconds}ms '
          'selected=${result.selection.entries.length}',
        );
        return result;
      });
      final timedRecallFuture = recallFuture.then((result) {
        debugPrint(
          '[retrieval] session=$sessionId recall done in '
          '${retrievalWatch.elapsedMilliseconds}ms '
          'reason=${result.reason.name} matches=${result.matches.length}',
        );
        return result;
      });
      final results = await Future.wait([
        timedMemoryFuture,
        timedLorebookFuture,
        timedRecallFuture,
      ]);
      debugPrint(
        '[retrieval] session=$sessionId all done in '
        '${retrievalWatch.elapsedMilliseconds}ms',
      );
      throwIfAborted();
      final memoryResult = results[0] as MemoryCandidateBuildResult;
      memorySelection = memoryResult.selection;
      memorySettings = memoryResult.settings ?? memorySettings;
      if (memorySelection.entries.isNotEmpty &&
          MemoryRetrievalMode.fromValue(
            memorySettings.memoryMode,
          ).isConsolidationMode) {
        final annotations =
            await MemoryEventPromptAnnotationLoader(
              _ref.read(appDbProvider),
            ).load(
              sessionId: session.id,
              branchId: session.id,
              entries: memorySelection.entries,
              history: session.messages,
              historical: historicalWindow != null,
              knowledgeSubjects: subjects,
            );
        memorySelection = memorySelection.withEventAnnotations(annotations);
      }
      memoryInjectionTarget = memorySettings.injectionTarget == 'macro'
          ? 'macro'
          : 'hard_block';
      vectorEntries = results[1] as List<LorebookEntry>;
      var recallResult = results[2] as MessageRecallResult;
      // The other retrievals can finish after Recall. Don't inject evidence
      // whose source changed while waiting for them.
      if (recallState != null &&
          recallResult.matches.isNotEmpty &&
          !await recallCurrent()) {
        recallResult = MessageRecallResult(
          reason: MessageRecallReason.cancelled,
          query: recallResult.query,
          counters: recallResult.counters,
        );
      }
      throwIfAborted();
      if (recallResult.matches.isNotEmpty) {
        final sourceIds = {
          for (final match in recallResult.matches) ...match.messageIds,
        };
        Map<String, IndexedRecallSource>? positioned;
        if (recallState != null) {
          try {
            positioned = await readIndexedSources(sourceIds);
          } on StateError {
            // As with indexed evidence validation, do not use ambiguous or
            // unreadable rows to annotate the request.
          }
        }
        if (recallState != null &&
            (positioned == null ||
                positioned.length != sourceIds.length ||
                !await recallCurrent())) {
          recallResult = MessageRecallResult(
            reason: MessageRecallReason.cancelled,
            query: recallResult.query,
            counters: recallResult.counters,
          );
        }
        final sourceClocks = recallState == null
            ? RecallSourceClockIndex(session.messages, sourceIds: sourceIds)
            : RecallSourceClockIndex.positioned(positioned?.values ?? const []);

        recalledMessageChunks = recallResult.matches
            .map(
              (m) => RecalledMessageChunk(
                text: m.text,
                messageIds: m.messageIds,
                entryId: m.entryId,
                chunkIndex: m.chunkIndex,
                score: m.score,
                rawText: m.rawText,
                rankingInputPosition: m.rankingInputPosition,
                ledgerRange: sourceClocks.rangeFor(m.messageIds),
              ),
            )
            .toList(growable: false);
      }
      throwIfAborted();
      memoryCoverage = {
        if (deniedRevisions.isNotEmpty) 'deniedRevisions': deniedRevisions,
        'knowledgeFilter': {
          'viewpoint': viewpoint ?? 'links_filter_inactive',
          'subjects': subjects.length,
          'deniedEvents': exclusions.deniedEvents,
          'deniedSpeech': exclusions.deniedSpeechEvents,
          'invalidEvents': exclusions.invalidEvents,
          'excludedEntries': exclusions.entryIds.length,
          'restrictedSourceIds': exclusions.messageIds.length,
          'historyRemoved': session.messages.length - narrative.length,
          'recallSourceFence':
              allowRemoteRetrieval && exclusions.messageIds.isNotEmpty,
          if (canonExclusions case (
            final facts,
            final trackers,
            final transitions,
          )) ...{
            'excludedFacts': facts,
            'excludedTrackerKeys': trackers,
            'excludedTransitions': transitions,
          },
        },
        'entryIds': memorySelection.entries.map((e) => e.id).toList(),
        'needsRebuild': false,
        'stale': false,
        'injected': false,
        'candidatesTotal': memorySelection.allScores.length,
        'excludedBySourceWindow': memorySelection.excludedBySourceWindow,
        'budgetTokens': memorySelection.budgetTokens,
        'budgetTrimmed': memorySelection.budgetTrimmed,
        'packingMode': memorySettings.memoryPackingMode,
        'excerptTokensPerChunk': memorySettings.memoryExcerptTokensPerChunk,
        'excerptChunksPerEntry': memorySettings.memoryExcerptChunksPerEntry,
        'chunkFirstTopEntries': memorySettings.chunkFirstTopEntries,
        'chunkFirstTopChunks': memorySettings.chunkFirstTopChunks,
        'rawRecall': recallResult.toJson(),
        if (memoryResult.diagnostics != null)
          'diagnostics': memoryResult.diagnostics!.toJson(),
      };
      if (memorySelection.entries.isNotEmpty) {
        triggeredMemories = memorySelection.entries
            .map(
              (e) => TriggeredEntry(
                id: e.id,
                name: e.title.isNotEmpty ? e.title : e.id,
                source: 'memory',
              ),
            )
            .toList();
      }
      // NEW (patch #4 follow-up): chatSummaryFingerprint analog for
      // prompt cache invalidation. Hash the canonical serialization of
      // the selected memory entries (id + content) so the next generation
      // can detect "memory changed since last turn" and invalidate
      // Anthropic/DeepSeek prompt cache. Note: this is a simpler hash than
      // the isolate-path's `computeHash(memoryContent)` because here we
      // do not have the compiled memory injection content (it is built
      // later in the prompt builder from the excerpt selection). The
      // id+content hash is sufficient for cache invalidation — any
      // change to the selected entries' content (append-only newFacts,
      // user edits, agent writes) changes the fingerprint.
      // Rationale: MemoryBook IS our summary (no separate Chat Summary system).
      // The fingerprint (djb2-style hash of id:content pairs) detects "memory
      // changed since last turn" for prompt-cache invalidation — any change
      // to selected entries' content changes the fingerprint (Marinara
      // chatSummaryFingerprint analog).
      final fingerprintBase = memorySelection.entries.isNotEmpty
          ? memorySelection.entries
                .map((e) => '${e.id}:${e.content}')
                .join('||')
          : '';
      final memoryInjectionFingerprint = fingerprintBase.isNotEmpty
          ? computeHash(fingerprintBase)
          : '';
      memoryCoverage['memoryInjectionFingerprint'] = memoryInjectionFingerprint;
    }

    // Carry the immutable projection forward without eagerly materializing it.
    // Ordinary and Studio compilers both own a later final-visible-window
    // boundary. Packing here duplicated the largest synchronous CPU cost before
    // the responder window was even known.

    // Load {{arc}} macro content from Studio Canon arc:* tracker rows.
    // Falls back to null when Studio Ledger has not written any arc state yet
    // (e.g. memoryMode=fast or first turn). Does NOT use the old
    // memory_consolidation_rows — those are disconnected from Studio Canon.
    // Rationale: {{arc}} renders selected arc:* state from Studio Canon (not
    // the old consolidation rows). Selection: arcs linked to entities/topics
    // mentioned in the latest user message, arcs that override card hooks,
    // prefer active arcs and completed arcs with do_not_reopen=true. Omit
    // unrelated completed arcs unless needed to prevent card-baseline regression.
    String? arcContent;
    String? entitiesContent;
    if (memoryGraphEnabled &&
        MemoryRetrievalMode.fromValue(
          memorySettings.memoryMode,
        ).supports(MemoryRetrievalCapability.extendedPromptContext) &&
        sessionId != null) {
      if (historicalWindow == null && !restricted) {
        try {
          final entities = await _ref
              .read(memoryEntityRepoProvider)
              .getBySessionId(sessionId);
          if (entities.isNotEmpty) {
            final active = entities.where((e) => e.status == 'active').take(20);
            entitiesContent = active
                .map(
                  (e) =>
                      '- ${e.name} (${e.entityType})'
                      '${e.facts.isNotEmpty ? ": ${e.facts.join("; ")}" : ""}',
                )
                .join('\n');
          }
        } catch (_) {}
      }
    }

    final clockTrackers =
        effectiveContext?.committedTrackers ?? const <Tracker>[];
    await _ensureEffectiveCanonCurrent(
      charId: effectiveCharId,
      session: session,
      context: effectiveContext,
      excludeSnapshotMessageId: excludeSnapshotMessageId,
    );
    throwIfAborted();
    final gameTimeState = GameTimeState.fromTrackers(clockTrackers);
    recalledMessagesContent = const RecalledMessagesResolver().resolve(
      chunks: recalledMessageChunks,
      visibleMessageIds: const {},
      gameTime: gameTimeState,
    );
    return GenerationContextInputs(
      character: character,
      persona: persona,
      history: history,
      sessionId: sessionId,
      apiConfig: chatApi,
      sessionVars: sessionVars,
      globalVars: _ref.read(globalVarsProvider),
      lorebooks: lorebooks,
      lorebookSettings: lorebookSettings,
      lorebookActivations: lorebookActivations,
      vectorEntries: vectorEntries,
      summaryContent: summaryContent,
      memoryContent: null,
      memoryMacroContent: null,
      memoryInjectionTarget: memoryInjectionTarget,
      memoryCoverage: memoryCoverage,
      guidanceText: guidanceText,
      continueInstruction: continueInstruction,
      authorsNote: session?.authorsNote,
      characterDepthPrompt: character.depthPrompt,
      characterDepthPromptDepth: character.depthPromptDepth,
      characterDepthPromptRole: character.depthPromptRole,
      globalRegexes: _ref.read(globalRegexProvider).value ?? [],
      triggeredMemories: triggeredMemories,
      runtimePromptBlocks: runtimePromptBlocks,
      memorySelection: memorySelection,
      memoryExcerptingEnabled: memorySettings.memoryExcerptingEnabled,
      memoryPackingMode: memorySettings.memoryPackingMode,
      memoryExcerptTokensPerChunk: memorySettings.memoryExcerptTokensPerChunk,
      memoryExcerptChunksPerEntry: memorySettings.memoryExcerptChunksPerEntry,
      chunkFirstTopEntries: memorySettings.chunkFirstTopEntries,
      chunkFirstTopChunks: memorySettings.chunkFirstTopChunks,
      arcContent: arcContent,
      entitiesContent: entitiesContent,
      studioSessionStateContent: null,
      gameTime: gameTimeState.time,
      gameDate: gameTimeState.date,
      gameDay: gameTimeState.day?.toString(),
      characterKnowledgeContent: null,
      recalledMessagesContent: recalledMessagesContent,
      recalledMessageChunks: recalledMessageChunks,
      effectiveCanonProjection: effectiveProjection,
      effectiveCanonRevisionNumber: effectiveProjection?.revisionNumber,
      effectiveCanonRevisionHash: effectiveProjection?.revisionHash,
      effectiveCanonCacheIdentity: effectiveProjection?.cacheIdentity ?? '',
      // The projection was loaded from one effective-canon snapshot and
      // revalidated immediately above. Exact message/swipe provenance may now
      // be compared with the frozen final source window by each compiler.
      ledgerProjectionFreshnessProvenCurrent: effectiveContext != null,
    );
  }

  Future<Preset?> _resolveOrdinaryPreset({bool Function()? shouldAbort}) async {
    final activePresetId = _ref.read(activePresetIdProvider);
    final presets = await _ref.read(presetRepoProvider).getAll();
    if (shouldAbort?.call() == true) {
      throw const _GenerationAbortedException();
    }
    return activePresetId != null
        ? presets.where((p) => p.id == activePresetId).firstOrNull
        : presets.firstOrNull;
  }

  Future<PromptPayload> buildFromPreFetched({
    required String charId,
    required ChatSession? session,
    required Character character,
    EffectiveCanonContext? effectiveCanonContext,
    bool includeEffectiveCanon = false,
    required ApiConfig chatApi,
    required Preset? preset,
    required Persona? persona,
    required List<Lorebook> lorebooks,
    String? summaryContent,
    String? memoryContent,
    String? memoryMacroContent,
    String memoryInjectionTarget = 'hard_block',
    Map<String, dynamic> memoryCoverage = const {},
    List<TriggeredEntry> triggeredMemories = const [],
    String? guidanceText,
    bool skipVectorSearch = true,
    List<RuntimePromptBlock> runtimePromptBlocks = const [],
    String? recalledMessagesContent,
  }) async {
    final resolvedContext = !includeEffectiveCanon
        ? null
        : effectiveCanonContext ??
              (session != null
                  ? await _ref
                        .read(effectiveCanonContextLoaderProvider)
                        .load(sessionId: session.id, sourceCharacter: character)
                  : null);
    // Never trust the caller's raw character for a session-scoped prompt.
    final effectiveCharacter = resolvedContext?.character ?? character;
    final lorebookSettings = _ref.read(lorebookSettingsProvider);
    final lorebookActivations = _ref.read(lorebookActivationsProvider);
    final effectiveLorebookSet = session == null
        ? EffectiveSessionLorebooks(
            lorebooks: lorebooks,
            overlayTargets: const {},
          )
        : await _ref
              .read(sessionLorebookEvolutionRepoProvider)
              .resolveEffectiveLorebooks(
                sessionId: session.id,
                lorebooks: lorebooks,
              );
    final effectiveLorebooks = effectiveLorebookSet.lorebooks;

    final memSettings = _ref.read(memoryGlobalSettingsProvider);
    MemoryBook? memoryBook;
    var memoryGraphEnabled = memSettings.enabled;
    if (memoryGraphEnabled && session != null) {
      memoryBook = await _ref
          .read(memoryBookRepoProvider)
          .getBySessionId(session.id);
      memoryGraphEnabled = memoryBook?.settings.enabled ?? true;
    }
    final (subjects, exclusions) = await _inputsCollector.knowledgeFor(
      memoryBook,
      effectiveCharacter,
      context: resolvedContext,
    );
    final projection = resolvedContext == null
        ? null
        : projectPromptKnowledge(
            resolvedContext,
            subjects: subjects,
            exclusions: exclusions,
            messages: session?.messages ?? const [],
          );
    if (exclusions.entryIds.isNotEmpty) {
      // Pre-rendered strings cannot be attributed to individual sources.
      summaryContent = memoryContent = memoryMacroContent =
          recalledMessagesContent = null;
      memoryCoverage = const {};
      triggeredMemories = triggeredMemories
          .where((e) => !exclusions.entryIds.contains(e.id))
          .toList();
    }

    List<LorebookEntry> vectorEntries = [];
    List<ChatMessage> history = session?.messages ?? [];
    if (session != null) {
      history = exclusions.filter(
        await _injectHistory(
          sessionId: session.id,
          messages: exclusions.filter(history),
        ),
      );
    }
    if (!skipVectorSearch && session != null) {
      vectorEntries = await _vectorSearcher.search(
        history,
        history.lastOrNull?.content ?? '',
        effectiveCharacter.world,
        effectiveCharacter,
        lorebooks: effectiveLorebooks,
        sessionOverlayTargets: effectiveLorebookSet.overlayTargets,
        chatId: session.id,
      );
    }

    const policy = disabledLedgerPromptInjectionPolicy;
    final materialized = projection == null || session == null
        ? null
        : EffectiveCanonPromptMaterializer.materializeSafely(
            SelectiveLedgerProjectionInput(
              policy: policy,
              consumerPath: 'prefetched',
              projection: projection,
              visibleMessages: history,
              selectedSwipeByMessageId: {
                for (final message in history) message.id: message.swipeId,
              },
              focalUserName:
                  history.reversed
                      .map((message) => message.personaName?.trim())
                      .firstWhere(
                        (name) => name != null && name.isNotEmpty,
                        orElse: () => null,
                      ) ??
                  '',
            ),
            sessionId: session.id,
            latestUserText: latestUserTextFromHistory(history),
            latestAssistantText: latestAssistantTextFromHistory(history),
            contextSize: chatApi.contextSize,
            maxTokens: chatApi.maxTokens,
          );
    String? arcContent = materialized?.arcContent;
    String? entitiesContent;
    if (exclusions.entryIds.isEmpty &&
        memoryGraphEnabled &&
        MemoryRetrievalMode.fromValue(
          memoryBook?.settings.memoryMode ?? memSettings.memoryMode,
        ).supports(MemoryRetrievalCapability.extendedPromptContext) &&
        session != null) {
      try {
        final entities = await _ref
            .read(memoryEntityRepoProvider)
            .getBySessionId(session.id);
        if (entities.isNotEmpty) {
          final active = entities.where((e) => e.status == 'active').take(20);
          entitiesContent = active
              .map(
                (e) =>
                    '- ${e.name} (${e.entityType})'
                    '${e.facts.isNotEmpty ? ": ${e.facts.join("; ")}" : ""}',
              )
              .join('\n');
        }
      } catch (_) {}
    }

    await _ensureEffectiveCanonCurrent(
      charId: charId,
      session: session,
      context: resolvedContext,
    );
    final gameTimeState = GameTimeState.fromTrackers(
      projection?.trackers ?? const <Tracker>[],
    );
    return PromptPayload(
      character: effectiveCharacter,
      persona: persona,
      preset: preset,
      history: history,
      sessionId: session?.id,
      apiConfig: chatApi,
      sessionVars: session?.sessionVars ?? {},
      globalVars: _ref.read(globalVarsProvider),
      lorebooks: effectiveLorebooks,
      lorebookSettings: lorebookSettings,
      lorebookActivations: lorebookActivations,
      vectorEntries: vectorEntries,
      summaryContent: summaryContent,
      memoryContent: memoryContent,
      memoryMacroContent: memoryMacroContent,
      memoryInjectionTarget: memoryInjectionTarget,
      memoryCoverage: memoryCoverage,
      guidanceText: guidanceText,
      authorsNote: session?.authorsNote,
      characterDepthPrompt: effectiveCharacter.depthPrompt,
      characterDepthPromptDepth: effectiveCharacter.depthPromptDepth,
      characterDepthPromptRole: effectiveCharacter.depthPromptRole,
      globalRegexes: _ref.read(globalRegexProvider).value ?? [],
      triggeredMemories: triggeredMemories,
      runtimePromptBlocks: runtimePromptBlocks,
      memoryExcerptingEnabled: memSettings.memoryExcerptingEnabled,
      memoryPackingMode: memSettings.memoryPackingMode,
      memoryExcerptTokensPerChunk: memSettings.memoryExcerptTokensPerChunk,
      memoryExcerptChunksPerEntry: memSettings.memoryExcerptChunksPerEntry,
      chunkFirstTopEntries: memSettings.chunkFirstTopEntries,
      chunkFirstTopChunks: memSettings.chunkFirstTopChunks,
      arcContent: arcContent,
      entitiesContent: entitiesContent,
      studioSessionStateContent: materialized?.studioSessionStateContent,
      gameTime: gameTimeState.time,
      gameDate: gameTimeState.date,
      gameDay: gameTimeState.day?.toString(),
      characterKnowledgeContent: materialized?.characterKnowledgeContent,
      recalledMessagesContent: recalledMessagesContent,
      recalledMessageChunks: const [],
      effectiveCanonProjection: projection,
      effectiveCanonRevisionNumber: projection?.revisionNumber,
      effectiveCanonRevisionHash: projection?.revisionHash,
      effectiveCanonCacheIdentity: projection?.cacheIdentity ?? '',
      ledgerPromptInjectionPolicy: policy,
      ledgerInjectionCacheIdentity: materialized?.injectionCacheIdentity ?? '',
      ledgerProjectionFreshnessProvenCurrent: resolvedContext != null,
    );
  }

  /// Revalidate the exact entries that reached a prepared request after async
  /// retrieval and prompt assembly. Unselected candidates do not block sending.
  Future<void> ensureMemoryEntriesCurrent({
    required String sessionId,
    required MemorySelection? selection,
    required Iterable<TriggeredEntry> triggered,
  }) async {
    if (selection == null) return;
    final ids = triggered.map((entry) => entry.id).toSet();
    final used = selection.allScores
        .map((score) => score.entry)
        .followedBy(selection.entries)
        .where((entry) => ids.contains(entry.id))
        .toList();
    if (used.isEmpty) return;
    if (!await _ref
        .read(memoryBookRepoProvider)
        .areEntriesCurrent(sessionId, used)) {
      throw const PromptBuildStaleException(
        'Memory changed while preparing the request.',
      );
    }
  }

  Future<void> _ensureEffectiveCanonCurrent({
    required String charId,
    required ChatSession? session,
    required EffectiveCanonContext? context,
    String? excludeSnapshotMessageId,
  }) async {
    if (session == null || context == null) return;
    final current = await _ref.read(characterRepoProvider).getById(charId);
    final isCurrent =
        current != null &&
        await _ref
            .read(effectiveCanonContextLoaderProvider)
            .isStillCurrentReadOnly(
              sessionId: session.id,
              sourceCharacter: current,
              stamp: context.stamp,
              excludeSnapshotMessageId: excludeSnapshotMessageId,
            );
    if (!isCurrent) {
      throw const PromptBuildStaleException(
        'Effective canon changed while building the prompt payload.',
      );
    }
  }
}

class _GenerationAbortedException implements Exception {
  const _GenerationAbortedException();
}

String latestUserTextFromHistory(List<ChatMessage> history) =>
    _latestRoleText(history, 'user');

String latestAssistantTextFromHistory(List<ChatMessage> history) =>
    _latestRoleText(history, 'assistant');

String _latestRoleText(List<ChatMessage> history, String role) => history
    .lastWhere(
      (message) =>
          message.role == role && !message.isHidden && !message.isTyping,
      orElse: () => const ChatMessage(id: '', role: '', content: ''),
    )
    .content;
