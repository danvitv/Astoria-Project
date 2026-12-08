import 'package:dio/dio.dart';

import '../models/api_config.dart';
import '../models/studio_config.dart';
import 'agent_runner.dart';
import 'studio_message_builder.dart';
import 'controller_batcher.dart';
import 'studio_turn_config_snapshot.dart';
import 'studio/studio_context.dart';
import 'studio/studio_history_limiter.dart';
import 'diagnostics/studio_runtime_diagnostics.dart';
import 'diagnostics/studio_recall_routing.dart';
import 'transport/llm_capture_context.dart';

/// Runs a batch group of Studio chat-time trackers: builds the batched
/// system prompt + per-agent task text, fires a single LLM request, parses
/// the `<result>` blocks, and retries the whole batch twice before surfacing
/// tracker failures to the Studio pipeline. Extracted from `MemoryStudioService`
/// (plan §2.9).
///
/// Deps: the injected [ControllerBatcher], [AgentRunner], and
/// [StudioMessageBuilder]. `_log` is injected as a callback so this specialist
/// does not own the host's debug-print sink.
class StudioBatchCoordinator {
  final ControllerBatcher _batcher;
  final AgentRunner _runner;
  final StudioMessageBuilder _messageBuilder;
  final void Function(String message) _log;

  StudioBatchCoordinator(
    this._batcher,
    this._runner,
    this._messageBuilder,
    this._log,
  );

  /// [batchContextSize] = max contextSize across the group), per-agent task
  /// text, the batched system prompt, fire a single LLM request, parse the
  /// `<result>` blocks, and retry the batch twice for any transport failure or
  /// missing/unparseable tracker result. Exhausted retries return failed
  /// tracker results; the caller turns that into a hard Studio error.
  Future<List<ControllerBatchResult>> runBatchGroup({
    required ControllerBatchGroup group,
    required StudioConfig config,
    required StudioPreset studioPreset,
    required StudioContext context,
    required ApiConfig apiConfig,
    required String sessionId,
    required CancelToken cancelToken,
    required int batchContextSize,
    String? apiConfigId,
    StudioTurnConfigSnapshot? turnConfig,
  }) async {
    StudioHistorySelectionPlan? historySelection;
    var recallBlockCount = 0;
    final sharedMessages = _messageBuilder.buildSharedBatchMessages(
      context: context,
      batchContextSize: batchContextSize,
      onHistorySelection: (plan) => historySelection = plan,
      onRecallBlocks: (count) => recallBlockCount = count,
    );
    final perAgentTask = <String, String>{};
    for (final agent in group.agents) {
      perAgentTask[agent.id] = _messageBuilder.buildPerAgentTaskText(
        agent: agent,
        config: config,
        studioPreset: studioPreset,
        context: context,
      );
    }
    final roleText = _messageBuilder.batchRoleText(
      config,
      studioPreset,
      context,
    );
    final systemPrompt = _batcher.buildBatchSystemPrompt(
      group: group,
      sharedMessages: sharedMessages,
      perAgentTaskText: perAgentTask,
      roleText: roleText,
    );
    final batchMessages = _messageBuilder.applyRegexesForStages(
      messages: <Map<String, dynamic>>[
        {'role': 'system', 'content': systemPrompt},
        {
          'role': 'user',
          'content':
              'Produce the required <result> blocks now, one per agent_task '
              'listed above, in order.',
        },
      ],
      stages: const {'pregen', 'specificAgent'},
      context: context,
    );
    final recallRouting = StudioRecallRouting.batch(
      context.diagnostics.memoryCoverage,
      systemPrompt,
      recallBlockCount,
    );
    // The batch runs under the first agent's identity (the API config is
    // resolved from the group's `resolved` config anyway), but with the
    // group's own budget: the summed token allowance and the lowest
    // temperature. Those are passed explicitly rather than copied onto a
    // synthetic agent — an agent carries no generation parameters of its own
    // (§4). The shared history is already trimmed to [batchContextSize] by
    // `buildSharedBatchMessages` above.
    final batchAgent = group.agents.first;
    List<ControllerBatchResult>? lastParsed;
    String? lastError;
    final diagnostics = StudioRuntimeDiagnostics.forRun(cancelToken, sessionId);
    final call = diagnostics?.newCall(
      'studio.controller',
      agentId: batchAgent.id,
    );
    LlmCaptureContext? lastCall;
    for (var attempt = 1; attempt <= 3; attempt++) {
      if (cancelToken.isCancelled) {
        throw const AgentRunFailedException(
          agentId: 'batch',
          agentName: 'Studio tracker batch',
          reason: 'cancelled',
        );
      }
      lastCall = call?.withAttempt(attempt);
      try {
        final result = await _runner.runAgent(
          agent: batchAgent,
          messages: batchMessages,
          apiConfig: apiConfig,
          sessionId: sessionId,
          isFinalResponse: false,
          cancelToken: cancelToken,
          preResolvedConfig: group.resolved,
          turnConfig: turnConfig,
          batchMaxTokens: group.batchMaxTokens,
          batchTemperature: group.batchTemperature,
          charName: context.macroContext.charName,
          userName: context.macroContext.userName,
          diagnosticContext: lastCall,
          studioHistorySelection: historySelection,
          studioRecallRouting: recallRouting,
        );
        final parsed = _batcher.parseBatchResponse(result.text, group);
        if (_allOk(parsed)) {
          if (!cancelToken.isCancelled) {
            diagnostics?.record(
              lastCall,
              StudioRuntimeOutcome.executed,
              StudioRuntimeReason.controllerAccepted,
            );
          }
          return parsed;
        }
        // Parsing rejected this attempt. Record only the decision to retry the
        // whole batch; the existing blocking outcome covers final exhaustion.
        if (attempt < 3 &&
            !cancelToken.isCancelled &&
            group.resolved.nativeSource?.isCurrent != false) {
          diagnostics?.record(
            lastCall,
            StudioRuntimeOutcome.failed,
            StudioRuntimeReason.batchResultsRejectedRetry,
          );
        }
        lastParsed = parsed;
        final failedCount = parsed
            .where((result) => result.status != 'ok')
            .length;
        lastError = '$failedCount tracker result(s) missing or invalid';
      } on AgentRunFailedException catch (error) {
        if (cancelToken.isCancelled) rethrow;
        lastError = error.reason;
        _log('batch ${group.key} attempt $attempt failed: $lastError');
      }
    }
    if (!cancelToken.isCancelled) {
      diagnostics?.record(
        lastCall,
        StudioRuntimeOutcome.blockingFailure,
        StudioRuntimeReason.requiredTrackerFailed,
      );
    }
    return lastParsed ??
        group.agents
            .map(
              (agent) => ControllerBatchResult.failed(
                agentId: agent.id,
                agentName: agent.name,
                reason: lastError ?? 'tracker batch failed after 2 retries',
              ),
            )
            .toList(growable: false);
  }

  bool _allOk(List<ControllerBatchResult> results) {
    return results.every((r) => r.status == 'ok' && r.text.isNotEmpty);
  }
}
