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
      _ => null,
    };
  }
}

enum SupportStudioEvidence { retry, phaseCompleted, phaseBlocked }

final class SupportDiagnosticCausalObservation {
  const SupportDiagnosticCausalObservation({
    required this.evidenceId,
    required this.assessment,
    required this.eventReference,
    required this.studioEvidence,
    required this.phaseReference,
  });

  final String evidenceId;
  final RecordedDiagnosticCausalAssessment assessment;
  final int eventReference;
  final SupportStudioEvidence? studioEvidence;
  final int? phaseReference;
}
