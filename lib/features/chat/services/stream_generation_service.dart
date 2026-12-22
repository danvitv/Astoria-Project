import 'dart:async';
import 'dart:math';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/llm/game_time.dart';
import '../../../core/credentials/native_provider_credentials.dart';
import '../../../core/llm/native_saved_connection_source.dart';
import '../../../core/llm/generation_phase.dart';
import '../../../core/llm/history_assembler.dart';
import '../../../core/llm/history_trim.dart';
import '../../../core/llm/prompt/ordinary_generation_prompt.dart';
import '../../../core/llm/prompt/main_model_context_snapshot.dart';
import '../../../core/llm/prompt/exact_lorebook_manifest.dart';
import '../../../core/llm/studio/studio_stream_interceptor.dart';
import '../../../core/llm/studio/studio_writer_checkpoint.dart';
import '../../../core/llm/studio_agent_executor.dart';
import '../../../core/llm/prompt/prompt_build_stale_exception.dart';
import '../../../core/llm/studio/studio_history_limiter.dart';
import '../../../core/llm/studio/studio_context.dart';
import '../../../core/llm/studio/studio_context_preparer.dart';
import '../../../core/llm/prompt/prompt_payload.dart';
import '../../../core/llm/prompt/prompt_result.dart';
import '../../../core/llm/context_calculator.dart';
import '../../../core/llm/context_budget_guard.dart';
import '../../../core/llm/diagnostics/generation_runtime_call_facts.dart';
import '../../../core/llm/diagnostics/recorded_recall_fragment_decisions.dart';
import '../../../core/llm/converters/prompt_post_processing.dart';
import '../../../core/state/native_recall_capture_provider.dart';
import '../../../core/llm/stream_accumulator.dart';
import '../../../core/llm/studio_regex_applicator.dart';
import '../../../core/llm/beauty_state_parser.dart';
import '../../../core/llm/idle_timeout_guard.dart';
import '../../../core/llm/transport/call_attempt_outcome.dart';
import '../../../core/llm/transport/chat_transport_request.dart';
import '../../../core/llm/transport/chat_transport.dart';
import '../../../core/llm/transport/chat_transport_completion_metadata.dart';
import '../../../core/llm/transport/llm_call_event.dart';
import '../../../core/llm/transport/llm_capture_context.dart';
import '../../../core/llm/transport/transport_factory.dart';
import '../../../core/utils/error_format.dart';
import '../../../core/utils/cast_helpers.dart';
import '../../../core/utils/time_helpers.dart';
import 'studio_writer_pending.dart';
import '../../../core/llm/tokenizer.dart' show estimateTokens;
import '../../../core/llm/studio_turn_config_snapshot.dart';
import '../../../core/state/studio_turn_config_resolver.dart';
import '../../../core/state/studio_regex_provider.dart';
import '../../../shared/widgets/glaze_toast.dart';
import '../../../core/models/chat_message.dart';
import '../../../core/models/api_config.dart';
import '../../../core/models/pipeline_settings.dart';
import '../../../core/services/model_usage_service.dart';
import '../../../core/services/preset_defaults.dart';
import '../../../core/state/active_selection_provider.dart';
import '../../../core/state/db_provider.dart';
import '../../../core/state/memory_agent_providers.dart';
import '../chat_provider.dart';
import '../chat_state.dart';
import '../providers/prompt_build_providers.dart';
import '../state/cached_token_breakdown.dart';
import '../state/generation_phase_provider.dart';
import '../state/memory_activity_provider.dart';
import '../state/studio_cycle_state_mapper.dart';
import '../state/studio_cycle_state_provider.dart';
import 'memory_agent_recorder.dart';
import 'saved_message_writer.dart';

class StreamGenerationService {
  static final Map<String, List<Map<String, dynamic>>> _lastRequestsBySession =
      <String, List<Map<String, dynamic>>>{};

  final Ref _ref;
  final String _charId;
  final int _genId;
  final bool Function() _ownerAborted;
  NativePreparedSavedConnection? _nativeSource;
  StudioTurnConfigSnapshot? _nativeTurn;
  NativeSavedConnectionSourceResolver? _nativeSources;
  NativeConnectionStamp? _nativeOriginal;
  final NativeSavedConnectionSourceResolver? _injectedSources;
  final ChatTransport Function(String)? _injectedTransportPicker;
  final SavedMessageWriter _writer = const SavedMessageWriter();
  late final MemoryAgentRecorder _recorder = MemoryAgentRecorder(_ref);

  StreamGenerationService({
    required this._ref,
    required this._charId,
    required this._genId,
    required bool Function() isAborted,
    NativeSavedConnectionSourceResolver? sources,
    ChatTransport Function(String)? transportPicker,
  }) : _ownerAborted = isAborted,
       _injectedSources = sources,
       _injectedTransportPicker = transportPicker;

  bool _isAborted() {
    if (!_ref.mounted || _ownerAborted()) return true;
    final stamp = _nativeOriginal;
    if (stamp != null &&
        !_nativeSources!.isOriginalCurrent(
          stamp,
          () => _ref.mounted && !_ownerAborted(),
        )) {
      return true;
    }
    if (_nativeSource?.isCurrent == false) return true;
    return _nativeTurn?.nativeSources.values.any(
          (source) => !source.isCurrent,
        ) ??
        false;
  }

  /// Publishes the live generation phase for the typing bubble. Never let a
  /// UI-only signal disturb the run: a stale generation must not overwrite
  /// the phase a newer one is reporting.
  void _phase(GenerationPhase phase) {
    if (_isAborted()) return;
    setGenerationPhase(_ref, _charId, phase);
  }

  Future<ChatState> run({
    required ChatSession session,
    ChatSession? saveSession,
    List<String>? previousSwipes,
    int previousSwipeId = 0,
    String? previousReasoning,
    String? previousGenTime,
    int? previousTokens,
    List<Map<String, dynamic>>? previousSwipesMeta,
    String? guidanceText,
    String guidanceType = 'GENERATION',
    String? regenTargetId,
    String? continueTargetId,
    bool studioFinalOnly = false,
    required ChatState currentState,
    StudioTurnConfigSnapshot? studioTurnConfig,
  }) async {
    final vsi = currentState.visibleStartIndex;
    // Everything captured from here on belongs to this turn (see
    // `bindTurnMessageId`).
    final turnStartedAtMs = DateTime.now().millisecondsSinceEpoch;
    final turnWatch = Stopwatch()..start();
    // These offsets start at generation entry, after durable send preflight.
    // Keep metadata only: never log prompt contents or credentials here.
    void timing(String stage) => debugPrint(
      '[turn-timing] char=$_charId session=${session.id} gen=$_genId '
      't+${turnWatch.elapsedMilliseconds}ms $stage',
    );
    timing('generation entered');
    final cancelToken = CancelToken();
    var studioWasActive = false;
    StudioWriterCheckpoint? completedPregen;
    ChatState fail(String message) {
      if (continueTargetId != null) {
        return _continueFailure(message, session, vsi);
      }
      if (studioFinalOnly) {
        return ChatState(
          session: saveSession ?? session,
          error: message,
          visibleStartIndex: vsi,
        );
      }
      final checkpoint = completedPregen;
      final briefs = checkpoint?.briefs;
      final think = briefs
          ?.where((brief) => brief.isThinkReplacement)
          .firstOrNull;
      final reasoning = think == null
          ? null
          : StudioAgentExecutor.combineThinkingReasoning(
              StudioAgentExecutor.normalizeThinkingPrefill(think.brief),
              null,
              controllerReasoning: think.nativeReasoning,
            );
      final outputs = StudioStreamInterceptor.studioOutputsToJson(briefs ?? []);
      if (regenTargetId != null && saveSession != null) {
        return _writer.writeRegenError(
          errorText: message,
          saveSession: saveSession,
          regenTargetId: regenTargetId,
          visibleStartIndex: vsi,
          studioWriterCheckpoint: checkpoint?.toJson(),
          studioOutputs: outputs,
          reasoning: reasoning,
          guidanceText: guidanceText,
          guidanceType: guidanceType,
        );
      }
      return _writer.writeError(
        errorText: message,
        currentSession: session,
        visibleStartIndex: vsi,
        studioWriterCheckpoint: checkpoint?.toJson(),
        studioOutputs: outputs,
        reasoning: reasoning,
        guidanceText: guidanceText,
        guidanceType: guidanceType,
      );
    }

    if (_isAborted()) {
      cancelToken.cancel('Generation owner retired');
      return ChatState(
        session: saveSession ?? session,
        isGenerating: false,
        visibleStartIndex: vsi,
      );
    }
    _ref
        .read(chatProvider(_charId).notifier)
        .setCancelToken(cancelToken, genId: _genId);
    if (cancelToken.isCancelled) {
      return ChatState(
        session: saveSession ?? session,
        isGenerating: false,
        visibleStartIndex: vsi,
      );
    }
    try {
      final runtime = _ref.read(nativeProviderRuntimeProvider);
      _nativeSources = _injectedSources ?? runtime?.sources;
      _nativeOriginal = _nativeSources?.captureOriginalStamp();
      final studioService = _ref.read(memoryStudioServiceProvider);
      final turnConfig =
          studioTurnConfig ??
          await _ref.read(studioTurnConfigResolverProvider).resolve(session.id);
      final studioConfig = turnConfig.config;
      _nativeTurn = turnConfig;
      final finalSlotId = turnConfig.preset?.expensiveApiConfigId ?? '';
      _nativeSource =
          turnConfig.nativeSourceFor(finalSlotId) ??
          turnConfig.nativeSourceFor(turnConfig.activeApiConfig?.id ?? '');
      if (_nativeSource?.isNative == true &&
          runtime == null &&
          _injectedTransportPicker == null) {
        throw const NativeProviderException(NativeProviderFailure.denied);
      }
      final studioPreset = turnConfig.preset;
      studioWasActive = studioConfig != null;
      if (_isAborted()) {
        return ChatState(
          session: saveSession ?? session,
          isGenerating: false,
          visibleStartIndex: vsi,
        );
      }

      // Only Studio checkpoint paths need the full-source fingerprint. Freeze
      // it before context collection or the tracker phase can await anything.
      final source = studioConfig != null || studioFinalOnly
          ? StudioWriterCheckpoint.sourceFor(session, guidanceText)
          : null;
      StudioWriterCheckpoint? retryCheckpoint;
      String? retrySnapshotExclusion;
      if (studioFinalOnly) {
        final target = saveSession?.messages.lastOrNull;
        if (target != null && target.id == regenTargetId) {
          retryCheckpoint = StudioWriterCheckpoint.forMessage(target);
        }
        if (!turnConfig.enabled ||
            retryCheckpoint == null ||
            retryCheckpoint.source != source) {
          return fail('studio_writer_checkpoint_stale'.tr());
        }
        retrySnapshotExclusion = retryCheckpoint.excludeSnapshotMessageId;
        if (retryCheckpoint.version == 2 && target?.isError == false) {
          // A completed reply can advance Ledger and Memory. Do not feed
          // those consequences into a rewrite of the reply that caused them.
          retrySnapshotExclusion = target!.id;
        }
      }

      _phase(
        studioFinalOnly ? GenerationPhase.writer : GenerationPhase.preparing,
      );
      final builder = _ref.read(promptPayloadBuilderProvider);
      final ordinarySend =
          studioConfig == null &&
          saveSession == null &&
          regenTargetId == null &&
          continueTargetId == null &&
          !studioFinalOnly &&
          session.messages.lastOrNull?.role == 'user';
      final inputs = await builder.collectGenerationContext(
        charId: _charId,
        session: session,
        apiConfigOverride: turnConfig.activeApiConfig,
        guidanceText: guidanceText,
        continueInstruction: continueTargetId == null
            ? null
            : kContinueInstruction,
        // Ledger is a Studio-only prompt authority. Ordinary generation,
        // including fast/no-preset fallback, must not load persisted canon.
        includeEffectiveCanon: studioConfig != null && turnConfig.enabled,
        recordRecallRetrievalDecisions: ordinarySend,
        // Legacy and interrupted retries retain the original projection.
        excludeSnapshotMessageId: studioFinalOnly
            ? retrySnapshotExclusion
            : regenTargetId,
        shouldAbort: _isAborted,
        cancelToken: cancelToken,
        // Context/currentness still has to be rebuilt and fingerprinted, but a
        // Writer-only retry must not look like it restarted retrieval/Think.
        onPhase: studioFinalOnly ? (_) {} : _phase,
      );
      timing('context collected');
      if (_isAborted()) {
        return ChatState(
          session: saveSession ?? session,
          isGenerating: false,
          visibleStartIndex: vsi,
        );
      }
      final apiConfig = inputs.apiConfig;
      if (_nativeSources != null && _nativeSource == null) {
        // A legacy externally supplied turn snapshot cannot authorize a native
        // source. Still inspect before payload construction, under ORIGINAL run.
        _nativeSource = await _nativeSources!.prepare(
          originalStamp: _nativeOriginal!,
          configuration: apiConfig,
          purpose: studioConfig == null
              ? NativeProviderPurpose.roleplay
              : NativeProviderPurpose.studio,
          isCurrent: () =>
              _ref.mounted && !_ownerAborted() && !cancelToken.isCancelled,
        );
        if (_nativeSource!.isNative) {
          // An unprepared external snapshot was already collected. Do not copy
          // its unsanitized configuration into a prompt or renew it late.
          throw const NativeProviderException(NativeProviderFailure.denied);
        }
      }

      final pipelineSettings = turnConfig.pipelineSettings;
      final studioFinalContextSize =
          studioConfig == null || studioPreset == null
          ? 0
          : pipelineSettings.studioAgent.studioFinalContextSize > 0
          ? pipelineSettings.studioAgent.studioFinalContextSize
          : studioPreset.maxFinalHistoryMessages;
      final studioFinalVisibleMessageIds = studioConfig == null
          ? const <String>{}
          : StudioStreamInterceptor.computeStudioFinalVisibleMessageIds(
              inputs.history,
              studioFinalContextSize,
              reasoningHistoryCount:
                  pipelineSettings.studioAgent.studioFinalReasoningHistoryCount,
              excludeReasoningFromContextBudget: pipelineSettings
                  .studioAgent
                  .studioFinalExcludeReasoningFromContextBudget,
              historyWindowStartMessageId: inputs
                  .sessionVars[StudioHistoryLimiter.historyWindowStartVar],
            );
      _phase(studioFinalOnly ? GenerationPhase.writer : GenerationPhase.prompt);
      timing('prompt preparation started');
      final payload = studioConfig == null
          ? await builder.buildOrdinaryFromGenerationContext(
              inputs,
              shouldAbort: _isAborted,
            )
          : PromptPayload.fromGenerationContext(
              inputs,
              preset: null,
              ledgerPromptInjectionPolicy:
                  turnConfig.ledgerPromptInjectionPolicy,
              consumerPath: 'studio-saved',
            );
      final finalPayload = studioConfig == null
          ? payload
          : PromptPayload.fromGenerationContext(
              inputs,
              preset: null,
              sourceWindowVisibleMessageIds: studioFinalVisibleMessageIds,
              ledgerPromptInjectionPolicy:
                  turnConfig.ledgerPromptInjectionPolicy,
              consumerPath: 'studio-final',
            );
      final finalStudioContext = studioConfig == null
          ? null
          : await const StudioContextPreparer().prepareAsync(
              inputs: inputs,
              visibleMessageIds: studioFinalVisibleMessageIds,
              ledgerPromptInjectionPolicy:
                  turnConfig.ledgerPromptInjectionPolicy,
              consumerPath: 'studio-final',
              reasoningTagStartOverride:
                  studioPreset?.runtime.reasoningTagStart,
              reasoningTagEndOverride: studioPreset?.runtime.reasoningTagEnd,
              studioPreset: studioPreset,
            );
      timing(
        studioConfig == null
            ? 'studio final context (not active)'
            : 'studio final context',
      );
      if (_isAborted() || cancelToken.isCancelled) {
        return currentState.copyWith(isGenerating: false);
      }
      final promptSource = await OrdinaryGenerationPrompt.prepare(
        ordinarySend: ordinarySend,
        session: session,
        payload: finalPayload,
        readDatabase: () => _ref.read(appDbProvider),
        ownsTurn: () => !_isAborted() && !cancelToken.isCancelled,
      );
      if (_isAborted() || cancelToken.isCancelled) {
        return currentState.copyWith(isGenerating: false);
      }

      final promptResult = studioConfig == null
          ? await OrdinaryGenerationPrompt.build(
              finalPayload,
              ordinarySend: ordinarySend,
              source: promptSource,
            )
          : _studioCompatibilityResult(finalStudioContext!);
      timing('prompt result');
      if (_isAborted()) return currentState.copyWith(isGenerating: false);
      if (studioConfig == null &&
          !promptFitsContext(
            apiConfig,
            promptResult.breakdown,
            requiredMessageId: inputs.history.lastOrNull?.id,
          )) {
        throw StateError('chat_context_budget_exceeded'.tr());
      }
      final nativeSource = _nativeSource;
      final promptRecallFacts = studioConfig == null
          ? promptResult.recordedRecallFacts
          : null;
      final assembledRecall =
          promptRecallFacts == null ||
              (ordinarySend && finalPayload.preset != null)
          ? promptRecallFacts
          : (Map<String, Object?>.of(promptRecallFacts)
              ..remove('fragmentDecisions')
              ..remove('retrievalDecisions'));
      final recallIndex = assembledRecall?['requestMessageIndex'] as int?;
      if (nativeSource?.savedConnectionAuth != null && recallIndex != null) {
        try {
          await _ref.read(nativeRecallCaptureProvider.future);
        } catch (_) {
          // An unavailable preference never authorizes capture.
        }
      }
      await builder.ensureMemoryEntriesCurrent(
        sessionId: session.id,
        selection: inputs.memorySelection,
        triggered: promptResult.triggeredMemories,
      );
      if (promptSource != null) {
        await promptSource.ensureCurrent();
      }
      if (_isAborted()) {
        return ChatState(
          session: saveSession ?? session,
          isGenerating: false,
          visibleStartIndex: vsi,
        );
      }
      _ref.read(cachedTokenBreakdownProvider(_charId).notifier).state =
          promptResult.breakdown;
      _ref.read(cachedTokenBreakdownSessionProvider(_charId).notifier).state =
          session.id;

      // A stepped trim anchors on the oldest message it kept. Persisting that
      // id is the whole mechanism: next turn reuses the same anchor, so the
      // request keeps the same prefix and the provider's cache hits instead of
      // being invalidated by a cut that moved one message along.
      _persistHistoryAnchor(
        session: session,
        breakdown: promptResult.breakdown,
        history: inputs.history,
        historyTrimMode: apiConfig.historyTrimMode,
      );

      _ref.read(lastVectorLoreTokensProvider(_charId).notifier).state =
          promptResult.breakdown.vectorLoreTokens;

      Map<String, String>? pendingSessionVars;
      if (promptResult.sessionVars.isNotEmpty ||
          promptResult.globalVars.isNotEmpty) {
        pendingSessionVars = promptResult.sessionVars;
        if (promptResult.globalVars.isNotEmpty) {
          updateGlobalVarsRef(_ref, promptResult.globalVars);
        }
      }

      if (_isAborted()) {
        return ChatState(
          session: saveSession ?? session,
          isGenerating: false,
          visibleStartIndex: vsi,
        );
      }
      final preset = payload.preset;
      const defaultTagStart = '<think>';
      const defaultTagEnd = '</think>';
      final reasoningTagStart = (preset?.reasoningStart?.isNotEmpty == true)
          ? preset!.reasoningStart!
          : (apiConfig.reasoningTagStart?.isNotEmpty == true)
          ? apiConfig.reasoningTagStart!
          : defaultTagStart;
      final reasoningTagEnd = (preset?.reasoningEnd?.isNotEmpty == true)
          ? preset!.reasoningEnd!
          : (apiConfig.reasoningTagEnd?.isNotEmpty == true)
          ? apiConfig.reasoningTagEnd!
          : defaultTagEnd;

      final hasInlineTags =
          reasoningTagStart.isNotEmpty && reasoningTagEnd.isNotEmpty;

      final apiMessages = buildApiMessages(
        promptResult.messages,
        reasoningHistoryCount: apiConfig.reasoningHistoryCount,
      );
      final previousApiMessages = _lastRequestsBySession[session.id];
      _rememberRequest(session.id, apiMessages);
      timing('base prompt ready');
      _log(
        'base prompt ready char=$_charId session=${session.id} '
        'messages=${apiMessages.length} model=${apiConfig.model} '
        'protocol=${apiConfig.protocol}',
      );

      final coverage = promptResult.memoryCoverage.isNotEmpty
          ? promptResult.memoryCoverage
          : payload.memoryCoverage;
      final memoryDiagnostics = coverage['diagnostics'];
      final triggeredLorebooks = promptResult.triggeredLorebooks;
      final triggeredMemories = promptResult.triggeredMemories;

      if (studioConfig != null) {
        List<Map<String, dynamic>>? studioFinalMessages;
        Set<String>? studioLorebookClassifications;
        final trackerContextSize =
            pipelineSettings.studioAgent.studioControllerContextSize;
        final trackerVisibleMessageIds =
            StudioStreamInterceptor.computeStudioVisibleMessageIds(
              inputs.history,
              trackerContextSize,
            );
        final reuseFinalContext = setEquals(
          trackerVisibleMessageIds,
          studioFinalVisibleMessageIds,
        );
        final trackerStudioContext = reuseFinalContext
            ? finalStudioContext!
            : await const StudioContextPreparer().prepareAsync(
                inputs: inputs,
                visibleMessageIds: trackerVisibleMessageIds,
                ledgerPromptInjectionPolicy:
                    turnConfig.ledgerPromptInjectionPolicy,
                consumerPath: 'studio-tracker',
                includeMemoryDiagnostics: false,
                reasoningTagStartOverride:
                    studioPreset?.runtime.reasoningTagStart,
                reasoningTagEndOverride: studioPreset?.runtime.reasoningTagEnd,
                studioPreset: studioPreset,
              );
        timing('studio tracker context reused=$reuseFinalContext');
        if (_isAborted() || cancelToken.isCancelled) {
          return ChatState(
            session: saveSession ?? session,
            isGenerating: false,
            visibleStartIndex: vsi,
          );
        }
        _log(
          'studio intercept char=$_charId session=${session.id} '
          'agents=${studioPreset!.agents.length}',
        );
        _ref
            .read(studioCycleStateProvider.notifier)
            .state = StudioCycleState.running(
          sessionId: session.id,
          totalAgents: studioPreset.agents.length,
        );
        _phase(
          studioFinalOnly ? GenerationPhase.writer : GenerationPhase.agents,
        );
        final startGenTime = DateTime.now();
        DateTime? finalStartTime;
        bool studioFrameScheduled = false;
        var latestStudioText = '';
        String? latestStudioReasoning;
        // Phase reporting only ever moves forward (reasoning-only → visible
        // text), so it is derived once per transition. The early return keeps
        // the trim off the hot path once the reply has started: re-deriving
        // per chunk would scan the whole accumulated text on every delta.
        var studioReportedPhase = GenerationPhase.waiting;
        void reportStudioStreamPhase(String visibleText) {
          if (studioReportedPhase == GenerationPhase.streaming) return;
          final next = visibleText.trimLeft().isEmpty
              ? GenerationPhase.reasoning
              : GenerationPhase.streaming;
          if (next == studioReportedPhase) return;
          studioReportedPhase = next;
          _phase(next);
        }

        // Publishing is deferred to the next frame, and the pipeline clears
        // the streaming state as soon as this call returns. A callback that
        // fires after that clear leaves the finished reply in a state that is
        // meant to be empty, and the next send paints it into the typing
        // bubble — the answer the user just read, shown again under the
        // message they just sent. Closing the window flushes the text one
        // last time, synchronously, and drops anything scheduled behind it.
        var studioPublishClosed = false;
        void scheduleStudioStreamingUpdate() {
          if (studioFrameScheduled || studioPublishClosed) return;
          studioFrameScheduled = true;
          SchedulerBinding.instance.scheduleFrameCallback((_) {
            studioFrameScheduled = false;
            if (studioPublishClosed || _isAborted()) return;
            _ref
                .read(streamingStateProvider(_charId).notifier)
                .state = StreamingState(
              text: latestStudioText,
              reasoning: latestStudioReasoning,
            );
          });
        }

        void closeStudioStreamPublishing() {
          if (studioPublishClosed) return;
          studioPublishClosed = true;
          if (!studioFrameScheduled || _isAborted()) return;
          studioFrameScheduled = false;
          _ref
              .read(streamingStateProvider(_charId).notifier)
              .state = StreamingState(
            text: latestStudioText,
            reasoning: latestStudioReasoning,
          );
        }

        final studioOutputRegexes = await _ref.read(studioRegexProvider.future);
        if (_isAborted()) {
          throw const PromptBuildStaleException('Generation cancelled.');
        }
        String transformStudioOutput(String text) =>
            applyStudioOutputRegexesToText(
              text: text,
              entries: studioOutputRegexes,
              macroContext: finalStudioContext!.macroContext,
            );

        await builder.ensureMemoryEntriesCurrent(
          sessionId: session.id,
          selection: inputs.memorySelection,
          triggered: promptResult.triggeredMemories,
        );
        if (_isAborted()) {
          throw const PromptBuildStaleException('Generation cancelled.');
        }
        final studioResult = await studioService
            .runTrackerCycle(
              beforeFinalSend: () => builder.ensureMemoryEntriesCurrent(
                sessionId: session.id,
                selection: inputs.memorySelection,
                triggered: promptResult.triggeredMemories,
              ),
              config: studioConfig,
              inputs: inputs,
              trackerContext: trackerStudioContext,
              finalContext: finalStudioContext!,
              apiConfig: apiConfig,
              sessionId: session.id,
              turnConfig: turnConfig,
              cancelToken: cancelToken,
              writerCheckpoint: retryCheckpoint,
              onPregenCompleted: (presetId, briefs) async {
                if (_isAborted() || continueTargetId != null) return;
                completedPregen =
                    retryCheckpoint ??
                    StudioWriterCheckpoint(
                      presetId: presetId,
                      source: source!,
                      briefs: briefs,
                      excludeSnapshotMessageId: regenTargetId,
                      version: 2,
                      phaseInputs:
                          StudioWriterCheckpoint.fingerprintConfiguration(
                            turnConfig,
                            studioOutputRegexes,
                          ),
                    );
                // A writer-only retry already has a durable checkpoint on its
                // selected variation. Stop must leave that variation untouched.
                if (studioFinalOnly) return;
                final ownerId = _ref
                    .read(chatProvider(_charId).notifier)
                    .studioWriterPendingOwnerFor(_genId);
                if (ownerId == null) {
                  throw const PromptBuildStaleException(
                    'Studio owner retired.',
                  );
                }
                final pending = StudioWriterPending.capture(
                  ownerId: ownerId,
                  baseSession: saveSession ?? session,
                  targetId: regenTargetId,
                  guidanceText: guidanceText,
                  guidanceType: guidanceType,
                  checkpoint: completedPregen!,
                );
                if (pending == null) {
                  throw const PromptBuildStaleException(
                    'Studio target changed.',
                  );
                }
                // Persist the first phase before the writer's network request.
                // Keep it separate from message/variation anchors while that
                // request is in flight. Only the owning run may replace it.
                final durable = await _ref
                    .read(chatRepoProvider)
                    .mutateSession(
                      sessionId: session.id,
                      updatedAt: currentTimestampSeconds(),
                      mutate: (latest) {
                        if (_isAborted()) return null;
                        if (regenTargetId != null &&
                            latest.messages.lastOrNull?.id != regenTargetId) {
                          return null;
                        }
                        final prompt = regenTargetId == null
                            ? latest
                            : latest.copyWith(
                                messages: latest.messages
                                    .take(latest.messages.length - 1)
                                    .toList(),
                              );
                        if (StudioWriterCheckpoint.sourceFor(
                              prompt,
                              guidanceText,
                            ) !=
                            source) {
                          return null;
                        }
                        return latest.copyWith(
                          sessionVars: {
                            ...latest.sessionVars,
                            StudioWriterCheckpoint.pendingSessionKey: pending
                                .encode(),
                          },
                        );
                      },
                    );
                if (_isAborted() || durable == null) {
                  throw const PromptBuildStaleException(
                    'Studio phase owner changed.',
                  );
                }
              },
              onThinkingUpdate: (text) {
                if (_isAborted()) return;
                latestStudioReasoning = text;
                reportStudioStreamPhase('');
                scheduleStudioStreamingUpdate();
              },
              onFinalStart: () {
                if (_isAborted()) return;
                timing('studio final writer started');
                _phase(GenerationPhase.waiting);
                final cur = _ref.read(studioCycleStateProvider);
                if (cur.phase == StudioCyclePhase.running) {
                  finalStartTime ??= DateTime.now();
                  _ref
                      .read(studioCycleStateProvider.notifier)
                      .state = StudioCycleState.writingFinal(
                    sessionId: session.id,
                    totalAgents: cur.totalAgents,
                    completedAgents: cur.completedAgents,
                    failedAgents: cur.failedAgents,
                    failedAgentNames: cur.failedAgentNames,
                  );
                }
              },
              onFinalResponseUpdate: (text, reasoning) {
                if (_isAborted()) return;
                final transformedText = transformStudioOutput(text);
                latestStudioText = transformedText;
                latestStudioReasoning = reasoning;
                reportStudioStreamPhase(transformedText);
                // Phase transition is handled by onFinalStart above; here we only
                // push the streaming text to the UI. Guard against the rare case
                // where onFinalStart was not wired (e.g. older callers) so the
                // indicator still flips once tokens arrive.
                final cur = _ref.read(studioCycleStateProvider);
                if (cur.phase == StudioCyclePhase.running) {
                  _ref
                      .read(studioCycleStateProvider.notifier)
                      .state = StudioCycleState.writingFinal(
                    sessionId: session.id,
                    totalAgents: cur.totalAgents,
                    completedAgents: cur.completedAgents,
                    failedAgents: cur.failedAgents,
                    failedAgentNames: cur.failedAgentNames,
                  );
                }
                scheduleStudioStreamingUpdate();
              },
              onFinalMessagesBuilt: (messages) {
                studioFinalMessages = messages;
              },
              onFinalLorebookClassificationsBuilt: (classifications) {
                studioLorebookClassifications = classifications;
              },
            )
            .whenComplete(closeStudioStreamPublishing);
        if (_isAborted() || studioResult.status == 'aborted') {
          // Native connection repair can retire the transport without retiring
          // this chat generation. Promote the already durable controller phase
          // now; otherwise it remains hidden until a later startup recovery.
          if (_ref.mounted && !_ownerAborted() && completedPregen != null) {
            return fail('studio_writer_connection_changed'.tr());
          }
          if (!_isAborted()) {
            _ref.read(studioCycleStateProvider.notifier).state =
                const StudioCycleState.idle();
          }
          return ChatState(
            session: saveSession ?? session,
            isGenerating: false,
            visibleStartIndex: vsi,
          );
        }
        if (studioResult.status != 'ok' || studioResult.response.isEmpty) {
          final message = switch (studioResult.error) {
            'studio_writer_configuration_changed' =>
              'studio_writer_configuration_changed'.tr(),
            'studio_writer_legacy_context_changed' =>
              'studio_writer_legacy_context_changed'.tr(),
            final error => error ?? 'Studio failed: ${studioResult.status}',
          };
          _log(
            'studio failed char=$_charId session=${session.id} '
            'status=${studioResult.status} error=$message',
          );
          _recorder.recordStudioTrackerOperation(
            sessionId: session.id,
            startGenTime: startGenTime,
            result: studioResult,
            trackerModel: _resolvedTrackerModel(apiConfig, pipelineSettings),
            finalModel: apiConfig.model,
          );
          _ref.read(studioCycleStateProvider.notifier).state =
              StudioCycleState.error(sessionId: session.id);
          final failed = fail(message);
          // A completed pipeline can carry the exact Writer call even if its
          // output is empty. Transport/post-processing failures cannot.
          return continueTargetId != null &&
                  studioResult.response.trim().isEmpty
              ? failed.copyWith(
                  studioResponseCommitEvidence:
                      studioResult.responseCommitEvidence,
                )
              : failed;
        }

        final elapsed = DateTime.now().difference(startGenTime).inMilliseconds;
        _log(
          'studio write assistant char=$_charId session=${session.id} '
          'elapsedMs=$elapsed chars=${studioResult.response.length} '
          'briefs=${studioResult.stageBriefs.length}',
        );
        _ref
            .read(studioCycleStateProvider.notifier)
            .state = StudioCycleStateMapper.studioFinalState(
          session.id,
          studioResult,
          StudioCyclePhase.done,
        );
        final beautyApplied = applyBeautyState(
          transformStudioOutput(studioResult.response),
          pendingSessionVars,
        );
        final wrappedStudioText = wrapLumiaOocColors(beautyApplied.text);
        final studioPromptResult = _studioCompatibilityResult(
          finalStudioContext,
          exactLorebookManifest: _finalizeStudioLorebookManifest(
            finalStudioContext,
            studioLorebookClassifications,
            studioFinalMessages,
          ),
        );
        // Use the same clock projection that built the prompt. During regen it
        // excludes the target message's own snapshot.
        final openingClock = GameTimeState(
          time: inputs.gameTime,
          date: inputs.gameDate,
          day: int.tryParse(inputs.gameDay ?? ''),
        ).format();
        final writtenState = _writer.writeAssistant(
          text: wrappedStudioText,
          reasoning: studioResult.reasoning.isNotEmpty
              ? studioResult.reasoning
              : null,
          currentSession: saveSession ?? session,
          isAborted: _isAborted,
          pendingSessionVars: beautyApplied.vars,
          genTime: '${(elapsed / 1000).toStringAsFixed(1)}s',
          tokens: estimateTokens(wrappedStudioText),
          time: openingClock,
          rawResponse: studioResult.rawResponseJson ?? studioResult.response,
          previousSwipes: previousSwipes,
          previousSwipeId: previousSwipeId,
          previousReasoning: previousReasoning,
          previousGenTime: previousGenTime,
          previousTokens: previousTokens,
          previousSwipesMeta: previousSwipesMeta,
          guidanceText: guidanceText,
          guidanceType: guidanceType,
          memoryCoverage: coverage,
          isAllReasoning: false,
          triggeredLorebooks: triggeredLorebooks,
          triggeredMemories: triggeredMemories,
          regenTargetId: regenTargetId,
          visibleStartIndex: vsi,
          studioFinalOnly: studioFinalOnly,
          studioResponseCommitEvidence: studioResult.responseCommitEvidence,
          studioWriterCheckpoint: completedPregen?.toJson(),
          studioOutputs: StudioStreamInterceptor.studioOutputsToJson(
            studioResult.stageBriefs,
          ),
        );
        final finalState = writtenState.copyWith(
          promptPayload: finalPayload,
          studioResponseCommitEvidence:
              writtenState.studioResponseCommitEvidence,
          mainModelContextSnapshot: studioFinalMessages == null
              ? null
              : MainModelContextSnapshot(
                  providerMessages: studioFinalMessages!,
                  promptResult: studioPromptResult,
                  promptPayload: finalPayload,
                  isStudioFinalWriter: true,
                ),
        );
        _recordModelUsage(apiConfig.model);
        final messageId = _lastAssistantId(finalState.session!, regenTargetId);
        _bindTurnCaptures(session.id, messageId, turnStartedAtMs);
        _recorder.recordStudioTrackerOperation(
          sessionId: session.id,
          messageId: messageId,
          startGenTime: startGenTime,
          finalStartTime: finalStartTime,
          result: studioResult,
          trackerModel: _resolvedTrackerModel(apiConfig, pipelineSettings),
          finalModel: apiConfig.model,
        );
        if (memoryDiagnostics is Map<String, dynamic> &&
            finalState.session != null) {
          final memoryMessageId = _lastAssistantId(
            finalState.session!,
            regenTargetId,
          );
          _ref
              .read(lastMemoryActivityProvider(_charId).notifier)
              .state = MemoryActivityState(
            sessionId: finalState.session!.id,
            messageId: memoryMessageId,
            diagnostics: Map<String, dynamic>.from(memoryDiagnostics),
            updatedAtMillis: DateTime.now().millisecondsSinceEpoch,
          );
          _recorder.recordMemoryAgentOperation(
            finalState.session!.id,
            memoryMessageId,
            memoryDiagnostics,
          );
        } else {
          _ref.read(lastMemoryActivityProvider(_charId).notifier).state = null;
        }
        if (finalState.session != null) {
          unawaited(
            _ref
                .read(memoryPostTurnServiceProvider)
                .runPostTurn(finalState.session!.id),
          );
        }
        return finalState;
      }

      _log('studio not active char=$_charId session=${session.id}');

      final accumulator = StreamAccumulator(
        tagStart: reasoningTagStart,
        tagEnd: reasoningTagEnd,
        hasInlineTags: hasInlineTags,
        headerModel: 'reasoning_model'.tr(),
        headerInline: 'reasoning_inline'.tr(),
      );

      final startGenTime = DateTime.now();
      final transport =
          (_injectedTransportPicker ??
          runtime?.transports.pick ??
          pickChatTransport)(apiConfig.protocol);
      ChatState? finalState;

      bool frameScheduled = false;
      // See the Studio branch above for why the deferred publish has to be
      // closed: a frame callback that lands after the pipeline cleared the
      // streaming state resurrects the finished reply into the next send's
      // typing bubble.
      var streamPublishClosed = false;
      void publishStreamedText() {
        _ref
            .read(streamingStateProvider(_charId).notifier)
            .state = StreamingState(
          text: accumulator.text.trimLeft(),
          reasoning: accumulator.reasoning.isNotEmpty
              ? accumulator.reasoning
              : null,
        );
      }

      void closeStreamPublishing() {
        if (streamPublishClosed) return;
        streamPublishClosed = true;
        if (!frameScheduled || _isAborted()) return;
        frameScheduled = false;
        publishStreamedText();
      }

      // See the Studio branch above: one report per transition, never a
      // per-chunk re-derivation over the accumulated text.
      var reportedPhase = GenerationPhase.waiting;
      void reportStreamPhase() {
        if (reportedPhase == GenerationPhase.streaming) return;
        // Cheap while the reply is still empty, and never reached once the
        // first visible character has landed.
        final next = accumulator.text.trimLeft().isEmpty
            ? GenerationPhase.reasoning
            : GenerationPhase.streaming;
        if (next == reportedPhase) return;
        reportedPhase = next;
        _phase(next);
      }

      await builder.ensureMemoryEntriesCurrent(
        sessionId: session.id,
        selection: inputs.memorySelection,
        triggered: promptResult.triggeredMemories,
      );
      if (promptSource != null) {
        await promptSource.ensureCurrent();
      }
      if (_isAborted()) {
        throw const PromptBuildStaleException('Generation cancelled.');
      }

      // Idle timeout: cancel the timer on the first chunk (text OR reasoning)
      // so a long (but progressing) generation is never cut off. Mirrors
      // AgentStreamRunner and AuxLlmClient patterns.
      final idleTimeoutMs = apiConfig.firstChunkTimeoutMs > 0
          ? apiConfig.firstChunkTimeoutMs
          : defaultGenerationTimeoutMs;
      bool idleTimedOut = false;
      final idleGuard = IdleTimeoutGuard(idleTimeoutMs, () {
        idleTimedOut = true;
        cancelToken.cancel('First-chunk timeout after ${idleTimeoutMs}ms');
      });

      // What every field of this is for is documented on the factory. The
      // turn's message id is bound over it once the write lands
      // (`bindTurnMessageId`), which is why an ordinary turn passes none.
      final captureContext = mainCaptureContext(
        sessionId: session.id,
        genId: _genId,
        messageId: regenTargetId ?? continueTargetId,
        diagnosticNonce: _newDiagnosticNonce(),
      );

      var nativeRequestOpen = true;
      ChatTransportCompletionMetadata? transportCompletion;
      final request = ChatTransportRequest.fromApiConfig(
        apiConfig,
        receiveTimeoutMs: 0,
        savedConnectionAuth: nativeSource?.savedConnectionAuth,
        nativeSourceIsCurrent: nativeSource?.bindNativeCurrent(
          isCurrent: () =>
              nativeRequestOpen && !_isAborted() && !cancelToken.isCancelled,
        ),
        messages: apiMessages,
        sessionId: session.id,
        previousMessages: previousApiMessages,
        charName: inputs.character.name,
        userName: inputs.persona?.name ?? 'User',
        captureContext: captureContext,
        nativeRecallCaptureIndex: recallIndex,
        exactRecallCaptureText:
            recallIndex != null &&
                assembledRecall?['fragmentDecisions'] != null &&
                assembledRecall?['assembledBlock'] == 'present_unchanged' &&
                PromptPostProcessing.normalize(
                      apiConfig.promptPostProcessing,
                    ) ==
                    PromptPostProcessing.none
            ? promptResult.messages
                  .where((message) => message.isInjectedRawRecall)
                  .singleOrNull
                  ?.content
            : null,
        nativeRecallCaptureAllowed: nativeSource == null
            ? null
            : () =>
                  _ref.mounted &&
                  _ref.read(nativeRecallCaptureProvider).asData?.value == true,
        completionMetadataSink: (metadata) => transportCompletion = metadata,
      );
      final constructedRequestFacts =
          GenerationRuntimeCallFacts.constructedRequest(request);
      // The logging transport sees the post-processed messages. Merge and
      // role-conversion modes can invalidate the original absolute position.
      final exactRecallText = request.exactRecallCaptureText;
      final fragmentDecisions = assembledRecall?['fragmentDecisions'];
      var recallPackingFacts = assembledRecall;
      if (assembledRecall != null) {
        if (PromptPostProcessing.normalize(request.promptPostProcessing) !=
            PromptPostProcessing.none) {
          recallPackingFacts = {
            ...assembledRecall,
            'requestMessageIndex': null,
          };
        } else if (exactRecallText != null &&
            exactRecallText.length <= 32768 &&
            fragmentDecisions is Map<String, Object?> &&
            _ref.read(nativeRecallCaptureProvider).asData?.value == true) {
          recallPackingFacts = {
            ...assembledRecall,
            'fragmentDecisions': {
              ...fragmentDecisions,
              RecordedRecallFragmentDecisions.captureDigestField:
                  RecordedRecallFragmentDecisions.captureDigest(
                    exactRecallText,
                  ),
            },
          };
        }
      }
      final contextPlanningFacts = studioConfig == null
          ? GenerationRuntimeCallFacts.contextPlanning(
              breakdown: promptResult.breakdown,
              contextSize: apiConfig.contextSize,
              outputReserve: apiConfig.maxTokens,
              historyTrimMode: apiConfig.historyTrimMode,
            )
          : null;
      var chunkCount = 0;
      int? firstChunkMs;
      int? lastChunkAtMs;
      var maxChunkGapMs = 0;
      var contentOffset = 0;
      var reasoningOffset = 0;
      String? streamTermination;
      String? callbackFinishReason;

      // One outcome per call. `onComplete` and `onError` are not exclusive on
      // every transport — an aborted stream can reach both — and the table is
      // keyed on `callId + attempt`, so a second write would collide with the
      // first rather than adding to it.
      var outcomeRecorded = false;
      void recordOutcome({
        String? responseText,
        Object? error,
        required String completionReason,
      }) {
        if (outcomeRecorded) return;
        outcomeRecorded = true;
        unawaited(
          LlmCallEventCapture.record(
            LlmCallEvent.transport(
              context: captureContext,
              attempt: describeCallAttempt(
                attempt: 1,
                startedAtMs: startGenTime.millisecondsSinceEpoch,
                elapsedMs: DateTime.now()
                    .difference(startGenTime)
                    .inMilliseconds,
                error: error,
              ),
              responseText: responseText,
              extraPayload: GenerationRuntimeCallFacts.payload(
                request: constructedRequestFacts,
                elapsedMs: DateTime.now()
                    .difference(startGenTime)
                    .inMilliseconds,
                chunkCount: chunkCount,
                firstChunkMs: firstChunkMs,
                maxChunkGapMs: maxChunkGapMs,
                contentOffset: contentOffset,
                reasoningOffset: reasoningOffset,
                completionReason: completionReason,
                streamTermination: streamTermination,
                callbackFinishReason: callbackFinishReason,
                contextPlanning: contextPlanningFacts,
                recallPacking: recallPackingFacts,
                transportCompletion: transportCompletion,
              ),
            ),
          ),
        );
      }

      void finishFirstChunkTimeout() {
        final msg = 'error_first_chunk_timeout'.tr(
          namedArgs: {'seconds': '${idleTimeoutMs ~/ 1000}'},
        );
        recordOutcome(
          error: TimeoutException(msg, Duration(milliseconds: idleTimeoutMs)),
          completionReason: 'timeout',
        );
        if (continueTargetId != null) {
          finalState = _continueFailure(msg, session, vsi);
        } else if (regenTargetId != null && saveSession != null) {
          finalState = _writer.writeRegenError(
            errorText: msg,
            saveSession: saveSession,
            regenTargetId: regenTargetId,
            visibleStartIndex: vsi,
          );
        } else {
          finalState = _writer.writeError(
            errorText: msg,
            currentSession: session,
            visibleStartIndex: vsi,
          );
        }
      }

      _phase(GenerationPhase.waiting);
      await transport
          .stream(
            request: request,
            cancelToken: cancelToken,
            onUpdate: (delta, reasoningDelta) {
              if (_isAborted()) return;
              if (delta.isNotEmpty || reasoningDelta?.isNotEmpty == true) {
                idleGuard.cancel();
                final nowMs = DateTime.now().millisecondsSinceEpoch;
                final elapsedMs = nowMs - startGenTime.millisecondsSinceEpoch;
                firstChunkMs ??= elapsedMs;
                final previous = lastChunkAtMs;
                if (previous != null) {
                  final gap = nowMs - previous;
                  if (gap > maxChunkGapMs) maxChunkGapMs = gap;
                }
                lastChunkAtMs = nowMs;
                chunkCount++;
                contentOffset += delta.length;
                reasoningOffset += reasoningDelta?.length ?? 0;
              }
              accumulator.consumeDelta(delta, reasoningDelta: reasoningDelta);
              // Reasoning-only output keeps the typing bubble on screen (the
              // visible text is still empty), so name that phase for what it is.
              reportStreamPhase();
              if (!frameScheduled && !streamPublishClosed) {
                frameScheduled = true;
                SchedulerBinding.instance.scheduleFrameCallback((_) {
                  frameScheduled = false;
                  if (streamPublishClosed || _isAborted()) return;
                  publishStreamedText();
                });
              }
            },
            onComplete: (text, reasoning, {rawResponseJson}) {
              if (_isAborted()) return;
              closeStreamPublishing();
              idleGuard.dispose();
              if (rawResponseJson != null) {
                try {
                  final raw =
                      jsonDecode(rawResponseJson) as Map<String, dynamic>;
                  streamTermination = GenerationRuntimeCallFacts.termination(
                    raw['astoria_stream_termination'],
                  );
                  final choices = raw['choices'] as List?;
                  if (choices != null &&
                      choices.isNotEmpty &&
                      choices.first is Map) {
                    callbackFinishReason =
                        GenerationRuntimeCallFacts.finishReason(
                          choices.first['finish_reason'],
                        );
                  }
                } catch (_) {
                  // Other transports can return a different raw payload shape.
                }
              }
              // The raw body when the transport kept one: the Response tab
              // pretty-prints it and reads the assistant text back out of it, so
              // the payload is worth more there than the assembled text alone.
              recordOutcome(
                responseText: rawResponseJson ?? text,
                completionReason: 'complete',
              );
              if (!apiConfig.stream &&
                  accumulator.text.isEmpty &&
                  accumulator.reasoning.isEmpty &&
                  (text.isNotEmpty ||
                      (reasoning != null && reasoning.isNotEmpty))) {
                accumulator.consumeDelta(text, reasoningDelta: reasoning);
              }
              var finalText = accumulator.text.trimLeft();
              var finalReasoning = accumulator.reasoning.isNotEmpty
                  ? accumulator.reasoning
                  : reasoning;

              finalText = _writer.sanitizeReasoningMarkers(
                finalText,
                reasoningTagStart,
                reasoningTagEnd,
              );
              if (finalReasoning != null && finalReasoning.isNotEmpty) {
                finalReasoning = _writer.sanitizeReasoningMarkers(
                  finalReasoning,
                  reasoningTagStart,
                  reasoningTagEnd,
                );
              }

              final beautyApplied = applyBeautyState(
                finalText,
                pendingSessionVars,
              );
              finalText = wrapLumiaOocColors(beautyApplied.text);
              pendingSessionVars = beautyApplied.vars;

              final isAllReasoning =
                  finalText.isEmpty &&
                  finalReasoning != null &&
                  finalReasoning.isNotEmpty;
              final elapsed = DateTime.now()
                  .difference(startGenTime)
                  .inMilliseconds;
              final timeStr = '${(elapsed / 1000).toStringAsFixed(1)}s';
              final tokenCount = estimateTokens(finalText);
              finalState = _writer
                  .writeAssistant(
                    text: finalText,
                    reasoning: finalReasoning,
                    currentSession: saveSession ?? session,
                    isAborted: _isAborted,
                    pendingSessionVars: pendingSessionVars,
                    genTime: timeStr,
                    tokens: tokenCount,
                    rawResponse: rawResponseJson ?? text,
                    previousSwipes: previousSwipes,
                    previousSwipeId: previousSwipeId,
                    previousReasoning: previousReasoning,
                    previousGenTime: previousGenTime,
                    previousTokens: previousTokens,
                    previousSwipesMeta: previousSwipesMeta,
                    guidanceText: guidanceText,
                    guidanceType: guidanceType,
                    memoryCoverage: coverage,
                    isAllReasoning: isAllReasoning,
                    triggeredLorebooks: triggeredLorebooks,
                    triggeredMemories: triggeredMemories,
                    regenTargetId: regenTargetId,
                    visibleStartIndex: vsi,
                  )
                  .copyWith(
                    promptPayload: payload,
                    mainModelContextSnapshot: MainModelContextSnapshot(
                      providerMessages: apiMessages,
                      promptResult: promptResult,
                      promptPayload: payload,
                      isStudioFinalWriter: false,
                    ),
                  );
              _recordModelUsage(apiConfig.model);
              _bindTurnCaptures(
                session.id,
                finalState?.session == null
                    ? null
                    : _lastAssistantId(finalState!.session!, regenTargetId),
                turnStartedAtMs,
              );
              if (memoryDiagnostics is Map<String, dynamic> &&
                  finalState?.session != null) {
                final messageId = _lastAssistantId(
                  finalState!.session!,
                  regenTargetId,
                );
                _ref
                    .read(lastMemoryActivityProvider(_charId).notifier)
                    .state = MemoryActivityState(
                  sessionId: finalState!.session!.id,
                  messageId: messageId,
                  diagnostics: Map<String, dynamic>.from(memoryDiagnostics),
                  updatedAtMillis: DateTime.now().millisecondsSinceEpoch,
                );
                _recorder.recordMemoryAgentOperation(
                  finalState!.session!.id,
                  messageId,
                  memoryDiagnostics,
                );
              } else {
                _ref.read(lastMemoryActivityProvider(_charId).notifier).state =
                    null;
              }
              // Post-turn memory pipeline (Phase G4): fire-and-forget.
              // Does NOT block generation or user interaction.
              if (finalState?.session != null) {
                unawaited(
                  _ref
                      .read(memoryPostTurnServiceProvider)
                      .runPostTurn(finalState!.session!.id),
                );
              }
            },
            onError: (error) {
              closeStreamPublishing();
              idleGuard.dispose();
              if (_isAborted()) return;
              if (idleTimedOut) {
                finishFirstChunkTimeout();
                return;
              }
              recordOutcome(
                error: error,
                completionReason: switch (callAttemptStatus(error)) {
                  'timeout' => 'timeout',
                  'cancelled' => 'cancelled',
                  _ => 'error',
                },
              );
              final isCancelled =
                  (error is DioException &&
                      error.type == DioExceptionType.cancel) ||
                  cancelToken.isCancelled ||
                  _isAborted();
              if (isCancelled) {
                finalState = ChatState(
                  session: session,
                  isGenerating: false,
                  visibleStartIndex: vsi,
                );
              } else if (continueTargetId != null) {
                finalState = _continueFailure(formatError(error), session, vsi);
              } else if (regenTargetId != null && saveSession != null) {
                finalState = _writer.writeRegenError(
                  errorText: formatError(error),
                  saveSession: saveSession,
                  regenTargetId: regenTargetId,
                  visibleStartIndex: vsi,
                );
              } else {
                finalState = _writer.writeError(
                  errorText: formatError(error),
                  currentSession: session,
                  visibleStartIndex: vsi,
                );
              }
            },
          )
          .whenComplete(() {
            nativeRequestOpen = false;
            idleGuard.dispose();
          });
      // Neither callback is guaranteed on every transport path; the window
      // must be shut before the pipeline clears the streaming state.
      closeStreamPublishing();
      // Native transports can drain a cancelled request without onError.
      if (idleTimedOut && finalState == null && !_isAborted()) {
        finishFirstChunkTimeout();
      }

      return finalState ??
          ChatState(
            session: session,
            isGenerating: false,
            visibleStartIndex: vsi,
          );
    } catch (e) {
      // When the final generator throws (e.g. HTTP 400), the exception
      // propagates through runTrackerCycle without resetting the Studio
      // cycle state — which was set to writingFinal by onFinalStart. Without
      // this reset the StudioStatusCard stays visible forever with a spinner.
      if (_isAborted()) {
        // A native Writer source can retire by throwing rather than returning
        // an aborted cycle. If this chat run still owns the generation, expose
        // the already-durable controller phase exactly as in the result path.
        if (_ref.mounted && !_ownerAborted() && completedPregen != null) {
          return fail('studio_writer_connection_changed'.tr());
        }
        return ChatState(
          session: session,
          isGenerating: false,
          visibleStartIndex: vsi,
        );
      }
      if (studioWasActive) {
        _ref.read(studioCycleStateProvider.notifier).state =
            StudioCycleState.error(sessionId: session.id);
      }
      return fail(formatError(e));
    }
  }

  /// Continue mode failure: settle the run without touching the session.
  /// A failed continuation must leave the message it was extending exactly as
  /// the user saw it — no error swipe, no appended error bubble — so the only
  /// surface is the `Continue Failed` toast driven off [ChatState.error].
  /// See `docs/INVARIANTS.md` INV-CM4.
  ChatState _continueFailure(String errorText, ChatSession session, int vsi) {
    return ChatState(
      session: session,
      isGenerating: false,
      error: errorText,
      visibleStartIndex: vsi,
    );
  }

  PromptResult _studioCompatibilityResult(
    StudioContext context, {
    ExactLorebookManifest? exactLorebookManifest,
  }) {
    final messages = <PromptMessage>[
      ...context.staticContext,
      ...context.dynamicContext,
      ...context.history,
    ];
    return PromptResult(
      messages: messages,
      breakdown: TokenBreakdown(
        sourceTokens: const {},
        staticTotal: 0,
        historyBudget: 0,
        historyTokens: 0,
        totalTokens: 0,
        cutoffIndex: 0,
        trimmedHistory: context.history,
        vectorLoreTokens: context.diagnostics.vectorLoreTokens,
        visibleMessageIds: context.diagnostics.visibleMessageIds,
      ),
      sessionVars: context.sessionVars,
      globalVars: context.globalVars,
      triggeredLorebooks: context.diagnostics.triggeredLorebooks,
      triggeredMemories: context.diagnostics.triggeredMemories,
      memoryCoverage: context.diagnostics.memoryCoverage,
      exactLorebookManifest: exactLorebookManifest,
    );
  }

  ExactLorebookManifest? _finalizeStudioLorebookManifest(
    StudioContext context,
    Set<String>? classifications,
    List<Map<String, dynamic>>? providerMessages,
  ) {
    final manifest = context.diagnostics.exactLorebookManifest;
    if (manifest == null ||
        classifications == null ||
        providerMessages == null) {
      return null;
    }
    return manifest
        .confirmedForClassifications(classifications)
        .withProviderMessagesHash(computeHash(jsonEncode(providerMessages)));
  }

  static void _rememberRequest(
    String sessionId,
    List<Map<String, dynamic>> messages,
  ) {
    _lastRequestsBySession[sessionId] = messages
        .map((m) => Map<String, dynamic>.from(m))
        .toList(growable: false);
    if (_lastRequestsBySession.length > 64) {
      _lastRequestsBySession.remove(_lastRequestsBySession.keys.first);
    }
  }

  /// Facade for test compatibility — tests call
  /// StreamGenerationService.computeStudioFinalVisibleMessageIds.
  @visibleForTesting
  static Set<String> computeStudioFinalVisibleMessageIds(
    List<ChatMessage> history,
    int finalContextSize, {
    int reasoningHistoryCount = 0,
    bool excludeReasoningFromContextBudget = false,
    String? historyWindowStartMessageId,
  }) => StudioStreamInterceptor.computeStudioFinalVisibleMessageIds(
    history,
    finalContextSize,
    reasoningHistoryCount: reasoningHistoryCount,
    excludeReasoningFromContextBudget: excludeReasoningFromContextBudget,
    historyWindowStartMessageId: historyWindowStartMessageId,
  );

  /// Ties this turn's generation-phase captures to the message they produced.
  /// Fire-and-forget: a diagnostics link must never delay or fail a turn.
  void _bindTurnCaptures(String sessionId, String? messageId, int sinceMs) {
    if (messageId == null || messageId.isEmpty) return;
    unawaited(
      _ref
          .read(llmRequestCaptureRepoProvider)
          .bindTurnMessageId(
            sessionId: sessionId,
            messageId: messageId,
            sinceMs: sinceMs,
          ),
    );
  }

  static String? _lastAssistantId(ChatSession session, String? regenTargetId) {
    if (regenTargetId != null &&
        session.messages.any((m) => m.id == regenTargetId)) {
      return regenTargetId;
    }
    for (final message in session.messages.reversed) {
      if (message.role == 'assistant') return message.id;
    }
    return null;
  }

  static String _newDiagnosticNonce() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  static void _log(String message) {
    debugPrint('[StudioGen] $message');
  }

  /// Record one successful generation against [model] for the global "Top
  /// Models" statistics. Fire-and-forget: a stats-counter write must never
  /// block or fail the generation flow.
  void _recordModelUsage(String model) {
    unawaited(_ref.read(modelUsageServiceProvider).recordModelUse(model));
  }

  String _resolvedTrackerModel(
    ApiConfig apiConfig,
    PipelineSettings pipelineSettings,
  ) {
    final override = pipelineSettings.studioAgent.studioControllerModelOverride;
    return override.isNotEmpty ? override : apiConfig.model;
  }

  /// Stores the history anchor a stepped trim settled on, when it moved, and
  /// raises the amber "trimmed" toast for the block the move dropped.
  ///
  /// Fire-and-forget and change-guarded: it must never delay a generation, and
  /// the anchor holds still for many turns, so the common case writes nothing.
  /// Failure is survivable — the next turn simply re-anchors.
  void _persistHistoryAnchor({
    required ChatSession session,
    required TokenBreakdown breakdown,
    required List<ChatMessage> history,
    required String historyTrimMode,
  }) {
    final current = session.sessionVars[ChatSessionX.historyAnchorVarKey];
    final next = breakdown.historyAnchorId;
    final normalizedCurrent = (current == null || current.isEmpty)
        ? null
        : current;
    final normalizedNext = (next == null || next.isEmpty) ? null : next;
    if (normalizedCurrent == normalizedNext) return;
    unawaited(
      _ref
          .read(chatRepoProvider)
          .updateSessionVarsJson(session.id, (vars) {
            final updated = Map<String, dynamic>.from(vars);
            if (normalizedNext == null) {
              updated.remove(ChatSessionX.historyAnchorVarKey);
            } else {
              updated[ChatSessionX.historyAnchorVarKey] = normalizedNext;
            }
            return updated;
          })
          .catchError((Object e) {
            debugPrint('[history-anchor] persist failed: $e');
            return <String, dynamic>{};
          }),
    );

    // Only the stepped mode holds an anchor, so only a stepped trim is worth a
    // notice. `historyAnchorId` is already null under sliding.
    if (historyTrimMode == HistoryTrimMode.stepped && normalizedNext != null) {
      _toastHistoryTrim(history, normalizedCurrent, normalizedNext);
    }
  }

  /// Reports one stepped trim in an amber toast: how many messages it dropped
  /// and what they were worth in tokens.
  ///
  /// A missing previous anchor (the first stepped trim after switching modes)
  /// counts from the start of the history. A stored anchor the open chat no
  /// longer has (the message was deleted) reports nothing rather than a number
  /// read off the wrong list.
  void _toastHistoryTrim(
    List<ChatMessage> history,
    String? currentId,
    String newId,
  ) {
    final newIndex = history.indexWhere((m) => m.id == newId);
    if (newIndex < 0) return;
    final oldIndex = currentId == null
        ? 0
        : history.indexWhere((m) => m.id == currentId);
    if (currentId != null && oldIndex < 0) return;
    final from = oldIndex < 0 ? 0 : oldIndex;
    final dropped = newIndex - from;
    if (dropped <= 0) return;

    var droppedTokens = 0;
    for (var i = from; i < newIndex; i++) {
      droppedTokens += estimateTokens(history[i].content);
    }
    GlazeToast.warningWithoutContext(
      'history_trim_toast'.plural(
        dropped,
        namedArgs: {'tokens': '$droppedTokens'},
      ),
    );
  }
}
