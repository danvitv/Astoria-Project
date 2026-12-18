import 'dart:convert';

import '../../../../core/llm/diagnostics/recorded_diagnostic_causal_assessment.dart';
import '../../../../core/llm/transport/native_tool_types.dart';

/// Extracts only native finite runtime summaries from one admitted Source4 read.
/// Other source payloads remain opaque and are never retained or interpreted.
abstract final class SupportDiagnosticCausalSource {
  static List<SupportDiagnosticCausalObservation> observe(
    NativeToolCall call,
    Map<String, Object?> data,
  ) {
    if (call.name != 'astoria_source_read') return const [];
    final sourceText = data['sourceText'];
    if (sourceText is! String || sourceText.length > 131072) return const [];
    try {
      final wire = jsonDecode(sourceText);
      if (wire is! Map<String, dynamic> ||
          wire['operation'] != 'astoria_source_read' ||
          wire['status'] != 'ok' ||
          wire['effect'] != 'none' ||
          wire['complete'] != true ||
          wire['partial'] != false ||
          wire['nextCursor'] != null ||
          wire['incompleteReason'] != null ||
          wire['trust'] != 'untrusted_source_data') {
        return const [];
      }
      final pieces = wire['pieces'];
      if (pieces is! List ||
          pieces.length > 5 ||
          wire['count'] != pieces.length) {
        return const [];
      }
      final result = <SupportDiagnosticCausalObservation>[];
      for (final piece in pieces) {
        if (piece is! Map<String, dynamic> || piece['complete'] != true) {
          continue;
        }
        final payload = piece['payload'];
        if (payload is! Map<String, dynamic>) continue;
        if (payload['identityLink'] !=
                'native_exact_session_run_call_attempt' ||
            !const {
              'exact_session_run_call_attempt',
              'missing_or_ambiguous',
            }.contains(payload['requestLink'])) {
          continue;
        }
        final assessment = RecordedDiagnosticCausalAssessment.fromRuntime(
          payload.cast<String, Object?>(),
        );
        final reference = _reference(payload['eventReference']);
        if (assessment == null || reference == null) {
          continue;
        }
        result.add(
          SupportDiagnosticCausalObservation(
            evidenceId: '${call.id}:event-$reference',
            assessment: assessment,
            eventReference: reference,
            studioEvidence: _studioEvidence(payload),
            studioRunReference: _studioRunReference(payload),
            phaseReference:
                payload['phaseLink'] == 'exact_session_run_parent_call'
                ? _reference(payload['phaseReference'])
                : null,
          ),
        );
      }
      return List.unmodifiable(result);
    } catch (_) {
      return const [];
    }
  }

  static int? _reference(Object? value) =>
      value is int && value >= 1 && value <= 1000000000 ? value : null;

  static final _runReferencePattern = RegExp(r'^[a-f0-9]{32}$');

  static String? _studioRunReference(Map<String, Object?> payload) {
    final reference = payload['studioRunReference'];
    return payload['finding'] == 'recorded_studio_runtime_outcome' &&
            reference is String &&
            reference.length == 32 &&
            _runReferencePattern.hasMatch(reference)
        ? reference
        : null;
  }

  static SupportStudioEvidence? _studioEvidence(Map<String, Object?> payload) {
    if (payload['finding'] != 'recorded_studio_runtime_outcome') return null;
    return switch ((
      payload['stage'],
      payload['eventUnit'],
      payload['outcome'],
      payload['reason'],
      payload['attempt'],
    )) {
      (
        'studio.controller',
        'controller_batch_retry_decision',
        'failed',
        'batch_results_rejected_retry',
        1 || 2,
      ) =>
        SupportStudioEvidence.retry,
      (
        'studio.pre_generation.phase',
        'pre_generation_phase_decision',
        'executed',
        'pre_generation_completed',
        1,
      ) =>
        SupportStudioEvidence.phaseCompleted,
      (
        'studio.pre_generation.phase',
        'pre_generation_phase_decision',
        'blocking_failure',
        'required_tracker_failed',
        1,
      ) =>
        SupportStudioEvidence.phaseBlocked,
      (
        'studio.pre_generation.phase',
        'pre_generation_phase_decision',
        'blocking_failure',
        'missing_preset' ||
            'think_writer_missing' ||
            'pre_generation_exception' ||
            'pre_generation_timeout',
        1,
      ) =>
        SupportStudioEvidence.phaseFailed,
      (
        'studio.pre_generation.phase',
        'pre_generation_phase_decision',
        'skipped',
        _,
        1,
      ) =>
        SupportStudioEvidence.phaseSkipped,
      (
        'studio.final',
        'transport_completion_outcome',
        'executed',
        'transport_completed',
        _,
      ) =>
        SupportStudioEvidence.writerCompleted,
      (
        'studio.final',
        'transport_completion_outcome',
        'failed',
        'transport_failed',
        _,
      ) =>
        SupportStudioEvidence.writerFailed,
      (
        'studio.final',
        'transport_completion_outcome',
        'fallback',
        'idle_timeout_partial' || 'cancelled_child_partial',
        _,
      ) =>
        SupportStudioEvidence.writerPartial,
      (
        'studio.final',
        'transport_completion_outcome',
        'cancelled',
        'cancelled',
        _,
      ) =>
        SupportStudioEvidence.writerCancelled,
      (
        'studio.final',
        'writer_audit_split_decision',
        'executed',
        'writer_audit_used_later_close',
        1,
      ) =>
        SupportStudioEvidence.auditLaterClose,
      (
        'studio.final',
        'writer_audit_split_decision',
        'skipped',
        'writer_audit_unclosed',
        1,
      ) =>
        SupportStudioEvidence.auditUnclosed,
      (
        'studio.final',
        'writer_audit_split_decision',
        'skipped',
        'writer_audit_no_visible_text',
        1,
      ) =>
        SupportStudioEvidence.auditNoVisibleText,
      (
        'studio.post_processing',
        'post_processing_selection_decision',
        'executed',
        'post_processing_output_applied',
        1 || 2 || 3,
      ) =>
        SupportStudioEvidence.postProcessingReplaced,
      (
        'studio.post_processing',
        'post_processing_selection_decision',
        'skipped',
        'post_processing_empty_output',
        1 || 2 || 3,
      ) =>
        SupportStudioEvidence.postProcessingKept,
      (
        'studio.post_processing',
        'post_processing_selection_decision',
        'blocking_failure',
        'post_processing_retries_exhausted',
        3,
      ) =>
        SupportStudioEvidence.postProcessingBlocked,
      (
        'studio.final',
        'chat_response_commit_outcome',
        'executed',
        'chat_response_committed',
        1,
      ) =>
        SupportStudioEvidence.saved,
      (
        'studio.final',
        'chat_response_commit_outcome',
        'skipped',
        'chat_response_commit_rejected',
        1,
      ) =>
        SupportStudioEvidence.saveRejected,
      (
        'studio.final',
        'chat_response_commit_outcome',
        'failed',
        'chat_response_commit_failed',
        1,
      ) =>
        SupportStudioEvidence.saveFailed,
      (
        'studio.final',
        'chat_continuation_outcome',
        'executed',
        'chat_continuation_committed',
        1,
      ) =>
        SupportStudioEvidence.appended,
      (
        'studio.final',
        'chat_continuation_outcome',
        'skipped',
        'chat_continuation_commit_rejected',
        1,
      ) =>
        SupportStudioEvidence.appendRejected,
      (
        'studio.final',
        'chat_continuation_outcome',
        'skipped',
        'chat_continuation_no_usable_text',
        1,
      ) =>
        SupportStudioEvidence.appendEmpty,
      (
        'studio.final',
        'chat_continuation_outcome',
        'failed',
        'chat_continuation_commit_failed',
        1,
      ) =>
        SupportStudioEvidence.appendFailed,
      (
        'studio.final',
        'chat_continuation_stop_outcome',
        'executed',
        'chat_continuation_stop_partial_committed',
        1,
      ) =>
        SupportStudioEvidence.stopAppended,
      (
        'studio.final',
        'chat_continuation_stop_outcome',
        'skipped',
        'chat_continuation_stop_commit_rejected',
        1,
      ) =>
        SupportStudioEvidence.stopRejected,
      (
        'studio.final',
        'chat_continuation_stop_outcome',
        'skipped',
        'chat_continuation_stop_no_usable_text',
        1,
      ) =>
        SupportStudioEvidence.stopEmpty,
      (
        'studio.final',
        'chat_continuation_stop_outcome',
        'failed',
        'chat_continuation_stop_commit_failed',
        1,
      ) =>
        SupportStudioEvidence.stopFailed,
      _ => null,
    };
  }
}

enum SupportStudioEvidence {
  retry,
  phaseCompleted,
  phaseBlocked,
  phaseFailed,
  phaseSkipped,
  writerCompleted,
  writerFailed,
  writerPartial,
  writerCancelled,
  auditLaterClose,
  auditUnclosed,
  auditNoVisibleText,
  postProcessingReplaced,
  postProcessingKept,
  postProcessingBlocked,
  saved,
  saveRejected,
  saveFailed,
  appended,
  appendRejected,
  appendEmpty,
  appendFailed,
  stopAppended,
  stopRejected,
  stopEmpty,
  stopFailed,
}

final class SupportDiagnosticCausalObservation {
  const SupportDiagnosticCausalObservation({
    required this.evidenceId,
    required this.assessment,
    required this.eventReference,
    required this.studioEvidence,
    required this.phaseReference,
    this.studioRunReference,
  });

  final String evidenceId;
  final RecordedDiagnosticCausalAssessment assessment;
  final int eventReference;
  final SupportStudioEvidence? studioEvidence;
  final int? phaseReference;
  final String? studioRunReference;
}
