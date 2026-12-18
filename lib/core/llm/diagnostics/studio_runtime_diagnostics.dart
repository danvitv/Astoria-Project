import 'dart:async';

import 'package:dio/dio.dart';

import '../../utils/id_generator.dart';
import '../transport/llm_call_event.dart';
import '../transport/llm_capture_context.dart';
import 'studio_runtime_call_facts.dart';

/// Closed runtime vocabulary. No prompt, model name, route, credential, output
/// or exception prose enters these events, including native saved connections.
enum StudioRuntimeOutcome {
  executed('executed'),
  skipped('skipped'),
  blockingFailure('blocking_failure'),
  fallback('fallback'),
  failed('failed'),
  cancelled('cancelled');

  const StudioRuntimeOutcome(this.wire);
  final String wire;
}

enum StudioRuntimeReason {
  controllerAccepted('controller_results_accepted'),
  batchResultsRejectedRetry('batch_results_rejected_retry'),
  phaseCompleted('pre_generation_completed'),
  transportCompleted('transport_completed'),
  auditLaterClose('writer_audit_used_later_close'),
  auditUnclosed('writer_audit_unclosed'),
  auditNoVisibleText('writer_audit_no_visible_text'),
  cacheHit('cache_hit'),
  noEnabledAgents('no_enabled_agents'),
  noFinalAgent('no_final_agent'),
  noControllers('no_pre_generation_controllers'),
  missingPreset('missing_preset'),
  thinkWriterMissing('think_writer_missing'),
  requiredTrackerFailed('required_tracker_failed'),
  phaseException('pre_generation_exception'),
  phaseTimeout('pre_generation_timeout'),
  idlePartial('idle_timeout_partial'),
  childCancelledPartial('cancelled_child_partial'),
  transportFailed('transport_failed'),
  postProcessingApplied('post_processing_output_applied'),
  postProcessingEmpty('post_processing_empty_output'),
  postProcessingExhausted('post_processing_retries_exhausted'),
  responseCommitted('chat_response_committed'),
  responseCommitRejected('chat_response_commit_rejected'),
  responseCommitFailed('chat_response_commit_failed'),
  continuationCommitted('chat_continuation_committed'),
  continuationCommitRejected('chat_continuation_commit_rejected'),
  continuationCommitFailed('chat_continuation_commit_failed'),
  continuationNoText('chat_continuation_no_usable_text'),
  continuationStopCommitted('chat_continuation_stop_partial_committed'),
  continuationStopRejected('chat_continuation_stop_commit_rejected'),
  continuationStopFailed('chat_continuation_stop_commit_failed'),
  continuationStopNoText('chat_continuation_stop_no_usable_text'),
  cancelled('cancelled');

  const StudioRuntimeReason(this.wire);
  final String wire;
}

/// Original-token/original-sink metadata recorder, not a generation executor.
/// A sink switch retires this run rather than delivering an old run to a new DB.
/// Limits are diagnostic-only: exhaustion cannot change a generation result.
final class StudioRuntimeDiagnostics {
  StudioRuntimeDiagnostics._(this.sessionId, this._sink)
    : pipelineRunId = 'studio-pipeline-${generateId()}',
      _sinkRevision = LlmCallEventCapture.sinkRevision,
      _phaseCallId = 'studio-phase-${generateId()}';

  static final _runs = Expando<StudioRuntimeDiagnostics>('Studio diagnostics');
  static StudioRuntimeDiagnostics? forRun(CancelToken token, String sessionId) {
    final existing = _runs[token];
    if (existing != null) {
      return existing.sessionId == sessionId && existing.isCurrent
          ? existing
          : null;
    }
    final sink = LlmCallEventCapture.sink;
    if (sink == null) return null;
    return _runs[token] = StudioRuntimeDiagnostics._(sessionId, sink);
  }

  final String sessionId, pipelineRunId, _phaseCallId;
  final LlmCallEventSink _sink;
  final int _sinkRevision;
  int _records = 0;
  bool _retired = false;
  LlmCaptureContext? _startedWriterCall;
  bool get isCurrent {
    if (_sinkRevision != LlmCallEventCapture.sinkRevision ||
        !identical(LlmCallEventCapture.sink, _sink)) {
      _retired = true;
    }
    return !_retired;
  }

  LlmCaptureContext get phaseContext => LlmCaptureContext(
    stage: 'studio.pre_generation.phase',
    sessionId: sessionId,
    pipelineRunId: pipelineRunId,
    callId: _phaseCallId,
    attempt: 1,
  );

  LlmCaptureContext newCall(String stage, {String? agentId}) =>
      LlmCaptureContext(
        stage: stage,
        sessionId: sessionId,
        pipelineRunId: pipelineRunId,
        callId: 'studio-call-${generateId()}',
        parentCallId: _phaseCallId,
        agentId: agentId,
        attempt: 1,
      );

  bool _owns(LlmCaptureContext context) =>
      context.sessionId == sessionId &&
      context.pipelineRunId == pipelineRunId &&
      context.callId != null &&
      context.attempt != null &&
      context.attempt! > 0;

  bool _ownsWriterCall(LlmCaptureContext context) =>
      context.stage == 'studio.final' &&
      context.attempt == 1 &&
      isCurrent &&
      _owns(context);

  StudioResponseCommitEvidence? responseCommitEvidence(
    LlmCaptureContext context,
  ) => _ownsWriterCall(context)
      ? StudioResponseCommitEvidence._(this, context)
      : null;

  void noteWriterCallStarted(LlmCaptureContext context) {
    if (_ownsWriterCall(context)) _startedWriterCall = context;
  }

  /// Stop can settle before the Writer returns its result. Look up only the
  /// already-started call of the cancelled parent token, without creating a run.
  static void Function(StudioContinuationStop)? takeContinuationStopEvidence(
    CancelToken token,
    String sessionId,
  ) {
    final run = _runs[token];
    final call = run?._startedWriterCall;
    if (run == null ||
        call == null ||
        run.sessionId != sessionId ||
        !run.isCurrent) {
      return null;
    }
    run._startedWriterCall = null;
    return (result) {
      final (outcome, reason) = switch (result) {
        StudioContinuationStop.committed => (
          StudioRuntimeOutcome.executed,
          StudioRuntimeReason.continuationStopCommitted,
        ),
        StudioContinuationStop.rejected => (
          StudioRuntimeOutcome.skipped,
          StudioRuntimeReason.continuationStopRejected,
        ),
        StudioContinuationStop.failed => (
          StudioRuntimeOutcome.failed,
          StudioRuntimeReason.continuationStopFailed,
        ),
        StudioContinuationStop.noUsableText => (
          StudioRuntimeOutcome.skipped,
          StudioRuntimeReason.continuationStopNoText,
        ),
      };
      run.record(call, outcome, reason);
    };
  }

  void record(
    LlmCaptureContext? context,
    StudioRuntimeOutcome outcome,
    StudioRuntimeReason reason, {
    Map<String, dynamic> callFacts = const {},
  }) {
    if (context == null || !isCurrent || !_owns(context) || _records >= 128) {
      return;
    }
    _records++;
    // Invoke synchronously so the existing repo serial queue retains the exact
    // event order. Failure is observational only and contains no raw exception.
    try {
      final result = _sink.recordCallEvent(
        LlmCallEvent(
          id: 'llm-event-${generateId()}',
          createdAt: DateTime.now().toUtc(),
          context: context,
          // Existing append-only schema vocabulary; no migration/generation.
          kind: context.stage == 'studio.pre_generation.phase'
              ? outcome == StudioRuntimeOutcome.blockingFailure
                    ? 'pipeline_failed'
                    : 'pipeline_completed'
              : 'result_selected',
          status: outcome.wire,
          parserName: 'studio_runtime_v1',
          parserCode: reason.wire,
          payload: StudioRuntimeCallFacts.validate(callFacts) == null
              ? const {}
              : Map.unmodifiable(callFacts),
        ),
      );
      if (result is Future<void>) {
        unawaited(result.catchError((Object _) {}));
      }
    } catch (_) {
      // Diagnostics must not bypass required-tracker failure or fail the turn.
    }
  }
}

/// One observation for the original writer result. Never used to authorize a
/// write; only the chat commit caller settles it after the repository returns.
final class StudioResponseCommitEvidence {
  StudioResponseCommitEvidence._(this._runtime, this._context);

  final StudioRuntimeDiagnostics _runtime;
  final LlmCaptureContext _context;
  bool _settled = false;

  void settle(
    String sessionId,
    StudioResponseCommit result, {
    bool continuation = false,
  }) {
    if (_settled || sessionId != _context.sessionId) return;
    _settled = true;
    final (outcome, reason) = switch (result) {
      StudioResponseCommit.committed => (
        StudioRuntimeOutcome.executed,
        continuation
            ? StudioRuntimeReason.continuationCommitted
            : StudioRuntimeReason.responseCommitted,
      ),
      StudioResponseCommit.rejected => (
        StudioRuntimeOutcome.skipped,
        continuation
            ? StudioRuntimeReason.continuationCommitRejected
            : StudioRuntimeReason.responseCommitRejected,
      ),
      StudioResponseCommit.failed => (
        StudioRuntimeOutcome.failed,
        continuation
            ? StudioRuntimeReason.continuationCommitFailed
            : StudioRuntimeReason.responseCommitFailed,
      ),
    };
    _runtime.record(_context, outcome, reason);
  }

  void settleContinuationNoText(String sessionId) {
    if (_settled || sessionId != _context.sessionId) return;
    _settled = true;
    _runtime.record(
      _context,
      StudioRuntimeOutcome.skipped,
      StudioRuntimeReason.continuationNoText,
    );
  }
}

enum StudioResponseCommit { committed, rejected, failed }

enum StudioContinuationStop { committed, rejected, failed, noUsableText }
