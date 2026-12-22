import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../db/repositories/character_knowledge_fact_repo.dart';
import '../../db/repositories/ledger_debug_run_repo.dart';
import '../../db/repositories/memory_book_repo.dart';
import '../../models/agent_operation_record.dart';
import '../../models/character_knowledge_fact.dart';
import '../../models/chat_message.dart';
import '../../models/memory_book.dart';
import '../../models/memory_entry_revisions.dart';
import '../../models/pipeline_settings.dart';
import '../../models/studio_config.dart';
import '../../models/studio_ledger_export.dart';
import '../../models/studio_regex.dart';
import '../../models/tracker.dart';
import '../../utils/id_generator.dart';
import '../aux_llm_client.dart';
import '../aux_retry_runner.dart';
import '../canon_evidence_text.dart';
import '../game_time.dart';
import '../knowledge_cleanup_parser.dart';
import '../macro_engine.dart';
import '../studio_ledger_export_parser.dart';
import '../studio_regex_applicator.dart';
import '../transport/llm_capture_context.dart';
import 'ledger_canon_authority.dart';
import 'ledger_output_recovery.dart';
import 'ledger_preset_prompt_resolver.dart';
import 'ledger_prompt_factory.dart';
import 'ledger_run_diagnostics.dart';
import 'ledger_run_result.dart';
import 'ledger_turn_committer.dart';

enum LedgerAttemptPhase { initial, parserRepair }

typedef LedgerAttemptCallback =
    void Function(LedgerAttemptPhase phase, int attempt, int maxAttempts);

class LedgerTurnRequest {
  const LedgerTurnRequest({
    required this.sessionId,
    required this.settings,
    required this.config,
    required this.finalAssistantText,
    required this.recentHistoryText,
    required this.messageId,
    required this.swipeId,
    required this.agentSwipeId,
    required this.forceEnabled,
    required this.isStillCurrent,
    required this.cancelToken,
    required this.ledgerBlocks,
    required this.macroCtx,
    required this.commitSnapshot,
    required this.engine,
    this.isRegeneration = false,
    this.isManualRerun = false,
    this.historicalRecoveryGuard,
    this.onAttemptStart,
  });

  final String sessionId;
  final PipelineSettings settings;
  final AuxApiConfig config;
  final String finalAssistantText;
  final String recentHistoryText;
  final String messageId;
  final int swipeId;
  final int agentSwipeId;
  final bool forceEnabled;
  final FutureOr<bool> Function()? isStillCurrent;
  final CancelToken? cancelToken;
  final List<StudioPresetBlock> ledgerBlocks;
  final MacroContext? macroCtx;
  final bool commitSnapshot;
  final StudioLedgerEngine engine;
  final bool isRegeneration;
  final bool isManualRerun;
  final FutureOr<bool> Function()? historicalRecoveryGuard;
  final LedgerAttemptCallback? onAttemptStart;
}

class LedgerTurnRunner {
  factory LedgerTurnRunner({
    required AuxLlmClient llm,
    required MemoryBookRepo bookRepo,
    required CharacterKnowledgeFactRepo knowledgeFactRepo,
    required LedgerCanonAuthority canonAuthority,
    required LedgerTurnCommitter committer,
    required LedgerRunDiagnostics runDiagnostics,
    LedgerPromptFactory promptFactory = const LedgerPromptFactory(),
    LedgerOutputRecovery outputRecovery = const LedgerOutputRecovery(),
    StudioLedgerExportParser parser = const StudioLedgerExportParser(),
    List<StudioRegex> Function()? readStudioRegexes,
  }) => LedgerTurnRunner._(
    llm,
    bookRepo,
    knowledgeFactRepo,
    canonAuthority,
    committer,
    runDiagnostics,
    promptFactory,
    outputRecovery,
    parser,
    readStudioRegexes ?? _emptyStudioRegexes,
  );

  const LedgerTurnRunner._(
    this._llm,
    this._bookRepo,
    this._knowledgeFactRepo,
    this._canonAuthority,
    this._committer,
    this._runDiagnostics,
    this._promptFactory,
    this._outputRecovery,
    this._parser,
    this._readStudioRegexes,
  );

  final AuxLlmClient _llm;
  final MemoryBookRepo _bookRepo;
  final CharacterKnowledgeFactRepo _knowledgeFactRepo;
  final LedgerCanonAuthority _canonAuthority;
  final LedgerTurnCommitter _committer;
  final LedgerRunDiagnostics _runDiagnostics;
  final LedgerPromptFactory _promptFactory;
  final LedgerOutputRecovery _outputRecovery;
  final StudioLedgerExportParser _parser;
  final List<StudioRegex> Function() _readStudioRegexes;

  static List<StudioRegex> _emptyStudioRegexes() => const [];

  Future<LedgerRunResult> run(LedgerTurnRequest request) async {
    final trace = LedgerRunTrace(
      sessionId: request.sessionId,
      kind: LedgerDebugRunKind.normal,
      messageId: request.messageId,
      swipeId: request.swipeId,
      agentSwipeId: request.agentSwipeId,
    );
    final result = await _runTraced(trace, request);
    if (result != LedgerRunResult.historicalTurnUnavailable) {
      unawaited(_runDiagnostics.recordDebugRun(trace, result));
    }
    return result;
  }

  Future<LedgerRunResult> _runTraced(
    LedgerRunTrace trace,
    LedgerTurnRequest request,
  ) async {
    // Studio Ledger is always-on when Studio is enabled. forceEnabled is
    // still respected for manual triggers.

    if (request.finalAssistantText.trim().isEmpty) {
      debugPrint('[StudioLedger] skipping — empty assistant text');
      return LedgerRunResult.skipped;
    }

    final token = request.cancelToken ?? CancelToken();
    if (token.isCancelled) return LedgerRunResult.aborted;

    final sw = Stopwatch()..start();

    try {
      // ── 1. LLM config is resolved by the caller via StudioSlotResolver ──
      if (token.isCancelled ||
          await _canonAuthority.passesCurrentnessGuard(
                request.isStillCurrent,
              ) ==
              false) {
        return LedgerRunResult.aborted;
      }

      final session = await _canonAuthority.chatRepo.getById(request.sessionId);
      final history = session?.messages;
      final recoverEndpoint = request.historicalRecoveryGuard != null;
      if (!recoverEndpoint &&
          history != null &&
          history.isNotEmpty &&
          history.last.id != request.messageId) {
        // Ordinary turn generation has no verified predecessor-state loader
        // or safe historical committer. Reconciliation has its own path.
        return LedgerRunResult.historicalTurnUnavailable;
      }
      if (history == null ||
          history.isEmpty ||
          history.where((message) => message.id == request.messageId).length !=
              1) {
        return LedgerRunResult.aborted;
      }

      final swipeRerun = request.isRegeneration;
      final historicalBase = swipeRerun || recoverEndpoint;
      final targetIndex = history.indexWhere((m) => m.id == request.messageId);
      final targetMessage = history[targetIndex];
      if (targetMessage.swipeId != request.swipeId ||
          targetMessage.agentSwipeId != request.agentSwipeId) {
        return LedgerRunResult.aborted;
      }
      final prefix = historicalBase
          ? history.sublist(0, targetIndex)
          : const <ChatMessage>[];
      final historyStamp = historicalBase
          ? _swipeHistoryStamp(history.take(targetIndex + 1))
          : null;
      final controls = swipeRerun
          ? await _canonAuthority.trackerRepo.getLiveCanonControls(
              request.sessionId,
            )
          : const <Tracker>[];
      final controlStamp = _controlStamp(controls);
      bool matchesTarget(ChatMessage? tip) =>
          tip?.id == request.messageId &&
          tip?.swipeId == request.swipeId &&
          tip?.agentSwipeId == request.agentSwipeId &&
          tip?.content == request.finalAssistantText;

      if (recoverEndpoint &&
          (!request.isManualRerun ||
              !request.commitSnapshot ||
              swipeRerun ||
              targetIndex == history.length - 1 ||
              targetMessage.role != 'assistant' ||
              targetMessage.isHidden ||
              targetMessage.isError ||
              targetMessage.isTyping ||
              !matchesTarget(targetMessage))) {
        return LedgerRunResult.historicalTurnUnavailable;
      }

      Future<bool> hasHistoricalBasis() async {
        if (!historicalBase) return true;
        final snapshots = _canonAuthority.snapshotRepo;
        if (recoverEndpoint &&
            await snapshots.getByAnchor(
                  sessionId: request.sessionId,
                  messageId: request.messageId,
                  swipeId: request.swipeId,
                  agentSwipeId: request.agentSwipeId,
                ) !=
                null) {
          return false;
        }
        final eligible = prefix.where(
          (message) =>
              message.role == 'assistant' &&
              !message.isTyping &&
              !message.isHidden &&
              !message.isError &&
              (!recoverEndpoint || message.content.trim().isNotEmpty),
        );
        final previous = eligible.lastOrNull;
        if (previous == null) return !recoverEndpoint;
        final snapshot = await snapshots.getByAnchor(
          sessionId: request.sessionId,
          messageId: previous.id,
          swipeId: previous.swipeId,
          agentSwipeId: previous.agentSwipeId,
        );
        if (snapshot?.committed == true) return true;
        if (!swipeRerun) return false;
        // The opening greeting has no Ledger turn.
        if (snapshot == null &&
            previous == prefix.first &&
            previous.greetingIndex != null) {
          return true;
        }
        // Only a committed sibling guarantees snapshot-only projection. A
        // live rebuild must never skip the immediate selected predecessor.
        return await snapshots.hasCommittedForMessage(
              request.sessionId,
              request.messageId,
            ) &&
            await snapshots.getLatestCommittedForMessages(
                  request.sessionId,
                  eligible,
                ) !=
                null;
      }

      if (recoverEndpoint && !await hasHistoricalBasis()) {
        return LedgerRunResult.historicalTurnUnavailable;
      }

      if (swipeRerun &&
          (request.isManualRerun ||
              request.commitSnapshot ||
              history.last.role != 'assistant' ||
              history.last.isError ||
              history.last.isHidden ||
              history.last.isTyping ||
              request.swipeId <= 0 ||
              request.swipeId != history.last.swipes.length - 1 ||
              !matchesTarget(history.last) ||
              !await hasHistoricalBasis())) {
        return LedgerRunResult.historicalTurnUnavailable;
      }

      Future<bool> isTurnCurrent() async {
        if (!await _canonAuthority.passesCurrentnessGuard(
          request.isStillCurrent,
        )) {
          return false;
        }
        final current = await _canonAuthority.chatRepo.getById(
          request.sessionId,
        );
        final tip = current?.messages.lastOrNull;
        if (recoverEndpoint) {
          final messages = current?.messages;
          return messages != null &&
              messages.length > targetIndex + 1 &&
              _swipeHistoryStamp(messages.take(targetIndex + 1)) ==
                  historyStamp &&
              await hasHistoricalBasis() &&
              await request.historicalRecoveryGuard!();
        }
        if (swipeRerun) {
          final messages = current?.messages;
          return matchesTarget(tip) &&
              messages != null &&
              _swipeHistoryStamp(messages) == historyStamp &&
              _controlStamp(
                    await _canonAuthority.trackerRepo.getLiveCanonControls(
                      request.sessionId,
                    ),
                  ) ==
                  controlStamp &&
              await hasHistoricalBasis();
        }
        return tip?.id == request.messageId &&
            tip?.swipeId == request.swipeId &&
            tip?.agentSwipeId == request.agentSwipeId;
      }

      // ── 2. Load prompt base (committed canon + live manual overrides) ────
      final canon = historicalBase
          ? await _canonAuthority.loadSwipePredecessor(
              request.sessionId,
              request.messageId,
            )
          : await _canonAuthority.load(request.sessionId);
      final baseTrackers = _canonAuthority.projectPromptTrackers(canon.context);
      final promptTrackers = swipeRerun
          ? _withSwipeOverrides(baseTrackers, controls)
          : baseTrackers;
      final predecessorCard = canon.context.character;
      final callerMacros = request.macroCtx;
      final macroCtx = historicalBase && callerMacros != null
          ? MacroContext(
              charName: predecessorCard.name,
              charDescription: predecessorCard.description,
              charScenario: predecessorCard.scenario,
              charPersonality: predecessorCard.personality,
              charMesExample: predecessorCard.mesExample,
              macroName: predecessorCard.macroName,
              userName: callerMacros.userName,
              charId: callerMacros.charId,
              sessionId: callerMacros.sessionId,
            )
          : callerMacros;
      final recentEntries = await _loadMemoryEntries(
        request,
        recoverEndpoint ? history.sublist(0, targetIndex + 1) : history,
      );
      // Legacy ordinary cleanup can rename older facts without a before-image.
      // Do not feed those potentially sibling-dependent names into a new swipe.
      final entityAliases = historicalBase
          ? const <String, String>{}
          : await _knowledgeFactRepo.getEntityAliases(request.sessionId);
      final entityIdentityRegistry = historicalBase
          ? const <String, String>{}
          : await _knowledgeFactRepo.getEntityIdentityRegistry(
              request.sessionId,
            );

      if (token.isCancelled ||
          await _canonAuthority.passesCurrentnessGuard(
                request.isStillCurrent,
              ) ==
              false) {
        return LedgerRunResult.aborted;
      }
      if (!await _canonAuthority.isStillCurrent(request.sessionId, canon)) {
        return LedgerRunResult.aborted;
      }

      // ── 3. Build prompt ─────────────────────────────────────────────────
      final gameClockHistory = historicalBase
          ? LedgerCanonAuthority.recentActiveGameClock(
              prefix,
              await _canonAuthority.snapshotRepo.getBySessionId(
                request.sessionId,
              ),
            )
          : await _canonAuthority.loadRecentGameClock(request.sessionId);
      final currentUserText = historicalBase
          ? LedgerCanonAuthority.currentUserTurnBefore(prefix)
          : await _canonAuthority.loadCurrentUserTurn(
              request.sessionId,
              request.messageId,
            );
      final recentHistoryText = historicalBase
          ? _recentSwipeHistory(prefix)
          : request.recentHistoryText;
      if (token.isCancelled ||
          !await _canonAuthority.isStillCurrent(request.sessionId, canon) ||
          !await isTurnCurrent()) {
        return LedgerRunResult.aborted;
      }
      final rawPrompt = _promptFactory.buildLedgerPrompt(
        finalAssistantText: request.finalAssistantText,
        currentUserText: currentUserText,
        recentHistoryText: recentHistoryText,
        currentTrackers: promptTrackers,
        recentMemoryEntries: recentEntries,
        ledgerBlocks: request.ledgerBlocks,
        macroCtx: macroCtx,
        character: historicalBase ? canon.context.character : canon.source,
        entityAliases: entityAliases,
        engine: request.engine,
        gameClockHistory: gameClockHistory,
      );
      final prompt = macroCtx == null
          ? rawPrompt
          : applyStudioRegexesToText(
              text: rawPrompt,
              stage: 'ledger',
              entries: _readStudioRegexes(),
              macroContext: macroCtx,
            );

      debugPrint(
        '[StudioLedger] prompt session=${request.sessionId} '
        'chars=${prompt.length} '
        'presetBlockCount=${request.ledgerBlocks.length}',
      );

      // ── 4. Call LLM ─────────────────────────────────────────────────────
      final maxTokens = request.settings.ledger.studioLedgerMaxTokens > 0
          ? request.settings.ledger.studioLedgerMaxTokens
          : 15000;
      final temperature = request.settings.ledger.studioLedgerTemperature >= 0
          ? request.settings.ledger.studioLedgerTemperature
          : 0.2;
      final timeoutMs = _llm.resolveLedgerTimeout(request.settings);

      debugPrint(
        '[StudioLedger] starting session=${request.sessionId} '
        'model=${request.config.model} '
        'timeoutMs=$timeoutMs '
        'textChars=${request.finalAssistantText.length}',
      );

      final outcome = await _llm.callOnceWithLog(
        config: request.config,
        prompt: prompt,
        maxTokens: maxTokens,
        temperature: temperature,
        timeoutMs: timeoutMs,
        cancelToken: token,
        requestReasoning: request.config.requestReasoning,
        reasoningEffort: request.config.reasoningEffort,
        omitReasoning: request.config.omitReasoning,
        omitReasoningEffort: request.config.omitReasoningEffort,
        requireVisibleText: true,
        checkCurrentOnFirstAttempt: recoverEndpoint,
        isRetryCurrent: () async {
          try {
            await _canonAuthority.throwIfCommitStale(
              sessionId: request.sessionId,
              canon: canon,
              token: token,
              isStillCurrent: isTurnCurrent,
              target: LedgerTarget(
                messageId: request.messageId,
                swipeId: request.swipeId,
                agentSwipeId: request.agentSwipeId,
                content: request.finalAssistantText,
              ),
            );
            return true;
          } on LedgerCommitStale {
            return false;
          }
        },
        onAttemptStart: (attempt, maxAttempts) => request.onAttemptStart?.call(
          LedgerAttemptPhase.initial,
          attempt,
          maxAttempts,
        ),
        captureContext: LlmCaptureContext(
          stage: 'ledger.turn',
          sessionId: request.sessionId,
          messageId: request.messageId,
          pipelineRunId:
              'ledger:${request.messageId}:${request.swipeId}:${request.agentSwipeId}',
          logicalCallId:
              'ledger:${request.messageId}:${request.swipeId}:${request.agentSwipeId}',
          relatedArtifactId: request.messageId,
        ),
      );

      if (outcome.status == AgentOperationStatus.aborted ||
          token.isCancelled ||
          await _canonAuthority.passesCurrentnessGuard(
                request.isStillCurrent,
              ) ==
              false) {
        return LedgerRunResult.aborted;
      }

      if (!outcome.isOk ||
          outcome.text == null ||
          outcome.text!.trim().isEmpty) {
        final lastAttempt = outcome.attempts.lastOrNull;
        final empty = outcome.lastError is AuxEmptyResponse || outcome.isOk;
        // Keep a blank reply diagnosable even if the retry failed differently.
        trace.reachedModel =
            empty ||
            outcome.attempts.any(
              (attempt) => attempt.status == 'empty_response',
            );
        debugPrint(
          '[StudioLedger] LLM call failed session=${request.sessionId} '
          'status=${lastAttempt?.status} '
          'statusCode=${lastAttempt?.statusCode ?? 0} '
          'elapsedMs=${lastAttempt?.elapsedMs ?? 0} '
          'error=${lastAttempt?.error ?? "none"}',
        );
        return LedgerRunResult(
          status: 'error',
          error: empty
              ? (outcome.lastError?.toString() ??
                    'Model response had no visible text')
              : 'LLM call failed: ${lastAttempt?.status}'
                    '${lastAttempt?.error != null ? ': ${lastAttempt!.error}' : ''}',
          elapsedMs: sw.elapsedMilliseconds,
          attempts: outcome.attempts,
          model: request.config.model,
          effectiveTimeoutMs: timeoutMs,
          promptChars: prompt.length,
        );
      }

      // ── 5. Parse + validate ─────────────────────────────────────────────
      final rawResponse = outcome.text!;
      debugPrint(
        '[StudioLedger] raw response session=${request.sessionId} '
        'chars=${rawResponse.length}',
      );

      var effectiveResponse = rawResponse;
      final clockPolicy = LedgerClockPolicy.turn(
        current: GameTimeState.fromTrackers(promptTrackers),
      );
      var parseResult = _parser.parse(
        effectiveResponse,
        focalUserName: request.macroCtx?.userName ?? '',
        clockPolicy: clockPolicy,
        entityIdentityRegistry: entityIdentityRegistry,
      );
      await _runDiagnostics.recordLedgerParserVerdict(outcome, parseResult);
      trace.recordFirstResponse(
        model: request.config.model,
        responseText: rawResponse,
        parsed: parseResult,
      );
      final originalFailure = parseResult.failure;
      final originalVisibleLedger = parseResult.visibleLedger;
      var attempts = outcome.attempts;
      var repairAttempted = false;
      var totalPromptChars = prompt.length;
      var totalResponseChars = rawResponse.length;

      if (parseResult.failure.isRepairable) {
        if (token.isCancelled ||
            !await _canonAuthority.isStillCurrent(request.sessionId, canon) ||
            !await isTurnCurrent()) {
          return LedgerRunResult.aborted;
        }
        if (_outputRecovery.isOversizedRepairInput(effectiveResponse)) {
          return LedgerRunResult(
            status: 'error',
            visibleLedger: originalVisibleLedger,
            error: 'Ledger output is too large for safe deterministic repair',
            elapsedMs: sw.elapsedMilliseconds,
            attempts: attempts,
            model: request.config.model,
            effectiveTimeoutMs: timeoutMs,
            promptChars: totalPromptChars,
            responseChars: totalResponseChars,
          );
        }
        repairAttempted = true;
        trace.recordRepairRequested(exportRepair: true);
        final repairPrompt = _outputRecovery.buildRepairPrompt(
          effectiveResponse,
          systemPrompt: const LedgerPresetPromptResolver().resolveOutputRepair(
            blocks: request.ledgerBlocks,
            macroCtx: macroCtx,
          ),
        );
        totalPromptChars += repairPrompt.length;
        final repair = await _llm.callOnceWithLog(
          config: request.config,
          prompt: repairPrompt,
          maxTokens: maxTokens,
          temperature: 0,
          timeoutMs: timeoutMs,
          cancelToken: token,
          requestReasoning: request.config.requestReasoning,
          reasoningEffort: request.config.reasoningEffort,
          omitReasoning: request.config.omitReasoning,
          omitReasoningEffort: request.config.omitReasoningEffort,
          checkCurrentOnFirstAttempt: recoverEndpoint,
          isRetryCurrent: () async =>
              await isTurnCurrent() &&
              (!historicalBase ||
                  await _canonAuthority.isStillCurrent(
                    request.sessionId,
                    canon,
                  )),
          onAttemptStart: (attempt, maxAttempts) => request.onAttemptStart
              ?.call(LedgerAttemptPhase.parserRepair, attempt, maxAttempts),
          captureContext: LlmCaptureContext(
            stage: 'ledger.turn_repair',
            sessionId: request.sessionId,
            messageId: request.messageId,
            pipelineRunId:
                'ledger:${request.messageId}:${request.swipeId}:${request.agentSwipeId}',
            logicalCallId:
                'ledger:${request.messageId}:${request.swipeId}:${request.agentSwipeId}:repair',
            relatedArtifactId: request.messageId,
          ),
        );
        attempts = _outputRecovery.combineAttempts(attempts, repair.attempts);
        totalResponseChars += repair.text?.length ?? 0;
        if (token.isCancelled ||
            await _canonAuthority.passesCurrentnessGuard(
                  request.isStillCurrent,
                ) ==
                false) {
          return LedgerRunResult.aborted;
        }
        if (!await _canonAuthority.isStillCurrent(request.sessionId, canon)) {
          return LedgerRunResult.aborted;
        }
        if (!repair.isOk || repair.text == null || repair.text!.isEmpty) {
          return LedgerRunResult(
            status: 'error',
            error: 'Ledger export repair call failed',
            elapsedMs: sw.elapsedMilliseconds,
            attempts: attempts,
            model: request.config.model,
            repairAttempted: true,
            effectiveTimeoutMs: timeoutMs,
            promptChars: totalPromptChars,
            responseChars: totalResponseChars,
          );
        }
        effectiveResponse = repair.text!;
        parseResult = _parser.parse(
          effectiveResponse,
          focalUserName: request.macroCtx?.userName ?? '',
          clockPolicy: clockPolicy,
          entityIdentityRegistry: entityIdentityRegistry,
        );
        await _runDiagnostics.recordLedgerParserVerdict(repair, parseResult);
        trace.recordRepairResponse(
          responseText: effectiveResponse,
          parsed: parseResult,
        );
        if (parseResult.export != null &&
            !_outputRecovery.repairPreservesStructuredEvidence(
              rawResponse,
              parseResult.export!,
            )) {
          return LedgerRunResult(
            status: 'error',
            visibleLedger: originalVisibleLedger,
            error:
                'Ledger repair introduced data absent from the original output',
            elapsedMs: sw.elapsedMilliseconds,
            attempts: attempts,
            model: request.config.model,
            repairAttempted: true,
            effectiveTimeoutMs: timeoutMs,
            promptChars: totalPromptChars,
            responseChars: totalResponseChars,
          );
        }
      }

      debugPrint(
        '[StudioLedger] parsed session=${request.sessionId} '
        'hasExport=${parseResult.hasExport} '
        'visibleLedgerChars=${parseResult.visibleLedger.length} '
        'rejection=${parseResult.rejectionReason ?? "none"}',
      );

      if (repairAttempted &&
          originalFailure == LedgerParseFailure.missingExport &&
          parseResult.failure == LedgerParseFailure.emptyExport) {
        return LedgerRunResult(
          status: 'error',
          visibleLedger: originalVisibleLedger,
          error:
              'Repair produced an empty export without explicit empty intent',
          elapsedMs: sw.elapsedMilliseconds,
          attempts: attempts,
          model: request.config.model,
          repairAttempted: true,
          effectiveTimeoutMs: timeoutMs,
          promptChars: totalPromptChars,
          responseChars: totalResponseChars,
        );
      }

      if (!parseResult.hasExport &&
          parseResult.failure != LedgerParseFailure.emptyExport) {
        return LedgerRunResult(
          status: 'error',
          visibleLedger: originalVisibleLedger.isNotEmpty
              ? originalVisibleLedger
              : parseResult.visibleLedger,
          error: parseResult.rejectionReason,
          elapsedMs: sw.elapsedMilliseconds,
          attempts: attempts,
          model: request.config.model,
          repairAttempted: repairAttempted,
          effectiveTimeoutMs: timeoutMs,
          promptChars: totalPromptChars,
          responseChars: totalResponseChars,
        );
      }

      if (token.isCancelled ||
          await _canonAuthority.passesCurrentnessGuard(
                request.isStillCurrent,
              ) ==
              false) {
        return LedgerRunResult.aborted;
      }

      // ── 6. Apply ops to tracker namespace ───────────────────────────────
      final export = parseResult.export ?? const StudioLedgerExport();
      // Parse optional knowledge cleanup (rename_entity) from the same
      // response. It is committed under the same target/canon fence as the
      // tracker patch so an obsolete swipe can never rename live facts.
      final cleanupOps = const KnowledgeCleanupParser().parse(
        output: effectiveResponse,
        reviewText: '$recentHistoryText\n${request.finalAssistantText}',
        entityKeys: entityAliases.keys.toSet(),
      );
      final facts = export.knowledgeFacts
          .map(
            (fact) => CharacterKnowledgeFact(
              id: generateId(),
              chatSessionId: request.sessionId,
              knowerKey: fact.knowerKey,
              knowerName: fact.knowerName,
              subjectKey: fact.subjectKey,
              subjectName: fact.subjectName,
              factClass: CharacterKnowledgeFactClass.fromWireName(
                fact.factClass,
              ),
              scopeKey: fact.scopeKey,
              predicate: fact.predicate,
              object: fact.object,
              epistemicState: CharacterKnowledgeEpistemicState.fromWireName(
                fact.epistemicState,
              ),
              confidence: fact.confidence,
              importance: fact.importance,
              entities: fact.entities,
              topics: fact.topics,
              sourceMessageId: request.messageId,
              sourceSwipeId: request.swipeId,
              sourceAgentSwipeId: request.agentSwipeId,
              supersedesId: fact.supersedesId,
              basisRevisionNumber: canon.context.effectiveRevision.number,
              basisRevisionHash: canon.context.effectiveRevision.hash,
            ),
          )
          .toList(growable: false);
      final opsApplied = await _committer.commit(
        LedgerTurnCommitRequest(
          sessionId: request.sessionId,
          messageId: request.messageId,
          swipeId: request.swipeId,
          agentSwipeId: request.agentSwipeId,
          finalAssistantText: request.finalAssistantText,
          currentUserText: currentUserText,
          canon: canon,
          promptTrackers: promptTrackers,
          persistenceBase: swipeRerun ? baseTrackers : null,
          recoverEndpoint: recoverEndpoint,
          export: export,
          cleanupOps: historicalBase ? const [] : cleanupOps,
          facts: facts,
          token: token,
          isStillCurrent: isTurnCurrent,
          commitSnapshot: request.commitSnapshot,
        ),
      );

      debugPrint(
        '[StudioLedger] applied $opsApplied/${export.ops.length} ops session=${request.sessionId}',
      );

      sw.stop();
      debugPrint(
        '[StudioLedger] done session=${request.sessionId} '
        'ops=$opsApplied '
        'elapsedMs=${sw.elapsedMilliseconds}',
      );

      return LedgerRunResult(
        status: 'ok',
        visibleLedger: originalVisibleLedger.isNotEmpty
            ? originalVisibleLedger
            : parseResult.visibleLedger,
        opsApplied: opsApplied,
        elapsedMs: sw.elapsedMilliseconds,
        attempts: attempts,
        model: request.config.model,
        repairAttempted: repairAttempted,
        effectiveTimeoutMs: timeoutMs,
        promptChars: totalPromptChars,
        responseChars: totalResponseChars,
      );
    } on LedgerCommitStale {
      return LedgerRunResult.aborted;
    } on TimeoutException {
      sw.stop();
      debugPrint('[StudioLedger] timeout session=${request.sessionId}');
      return LedgerRunResult(
        status: 'timeout',
        elapsedMs: sw.elapsedMilliseconds,
      );
    } catch (e) {
      sw.stop();
      if (token.isCancelled || (e is DioException && CancelToken.isCancel(e))) {
        return LedgerRunResult.aborted;
      }
      debugPrint('[StudioLedger] error session=${request.sessionId}: $e');
      return LedgerRunResult(
        status: 'error',
        error: '$e',
        elapsedMs: sw.elapsedMilliseconds,
      );
    }
  }

  static String _swipeHistoryStamp(Iterable<ChatMessage> messages) =>
      jsonEncode([
        for (final message in messages)
          [
            message.id,
            message.role,
            message.content,
            message.swipeId,
            message.agentSwipeId,
            message.isHidden,
            message.isTyping,
            message.isError,
            message.time,
            message.personaId,
            message.personaName,
            message.imageHidden,
            message.swipes.length,
          ],
      ]);

  static String _controlStamp(List<Tracker> controls) => jsonEncode([
    for (final control in [
      ...controls,
    ]..sort((a, b) => a.name.compareTo(b.name)))
      [control.name, control.value],
  ]);

  static List<Tracker> _withSwipeOverrides(
    List<Tracker> base,
    List<Tracker> controls,
  ) {
    const prefix = 'canon_override:';
    return <String, Tracker>{
      for (final tracker in base) tracker.name: tracker,
      for (final control in controls)
        if (control.name.startsWith(prefix) &&
            control.name.length > prefix.length)
          control.name.substring(prefix.length): Tracker(
            sessionId: control.sessionId,
            name: control.name.substring(prefix.length),
            value: control.value,
            scope: 'ledger',
          ),
    }.values.toList();
  }

  static String _recentSwipeHistory(List<ChatMessage> prefix) => prefix.reversed
      .where(
        (message) =>
            !message.isHidden &&
            !message.isTyping &&
            !message.isError &&
            (message.role == 'user' || message.role == 'assistant') &&
            message.content.trim().isNotEmpty,
      )
      .take(10)
      .toList()
      .reversed
      .map((message) {
        final role = message.role == 'assistant' ? 'Assistant' : 'User';
        final text = CanonEvidenceText.forMessage(
          message.role,
          message.content,
        ).trim();
        return text.isEmpty ? '' : '$role: $text';
      })
      .where((line) => line.isNotEmpty)
      .join('\n');

  Future<List<MemoryEntry>> _loadMemoryEntries(
    LedgerTurnRequest request,
    List<ChatMessage> history,
  ) async {
    final book = await _bookRepo.getBySessionId(request.sessionId);
    if (book == null) return const [];
    final active = book.entries.where(
      (entry) =>
          entry.status == 'active' &&
          MemoryEntryRevisions.isUsable(entry) &&
          entry.sourceManifest?.invalidated != true,
    );
    if (active.isEmpty) return const [];
    bool inherited(MemoryEntry entry) =>
        MemoryEntryRevisions.isInherited(entry, request.sessionId);

    final prefix = history.sublist(0, history.length - 1);
    return active
        .where(
          (entry) =>
              (!request.isManualRerun &&
                  !request.isRegeneration &&
                  !inherited(entry)) ||
              MemoryEntryRevisions.verifiesStoryAt(entry, prefix),
        )
        .take(20)
        .toList();
  }
}
