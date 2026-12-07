import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_diagnostic_causal_assessment.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_studio_runtime.dart';

Map<String, Object?> generation({
  String outcome = 'completed',
  String status = 'ok',
  Map<String, Object?> callFacts = const {},
}) => {
  'finding': 'recorded_generation_runtime_outcome',
  'outcome': outcome,
  'transportStatus': status,
  'attempt': 1,
  'factConfidence': 'confirmed_by_check',
  'causalDiagnosis': 'insufficient_data',
  'scope': 'this_saved_main_call_event_only',
  'method': 'native_recorded_request_and_callbacks',
  'callFacts': callFacts,
  'runCompleteness': 'not_proven_by_retained_events',
  'actualUsageEvidence': 'unknown_not_recorded',
  'automaticRepair': false,
};

void main() {
  test('finite provider finish reason explains only its linked symptom', () {
    final assessment = RecordedDiagnosticCausalAssessment.fromRuntime(
      generation(callFacts: {'providerFinishReason': 'length'}),
    )!;

    expect(assessment.causalDiagnosis, 'probable_cause');
    expect(assessment.causalStatementCode, 'provider_finish_length');
    expect(assessment.missingEvidence, contains('independent_reproduction'));
  });

  test('recorded timeout is probable for termination, not universal cause', () {
    final assessment = RecordedDiagnosticCausalAssessment.fromRuntime(
      generation(outcome: 'failed', status: 'timeout'),
    )!;

    expect(assessment.causalDiagnosis, 'probable_cause');
    expect(assessment.causalStatementCode, 'recorded_timeout_ended_call');
    expect(assessment.toJson()['automaticRepair'], isFalse);
  });

  test('local history reduction remains insufficient as root cause', () {
    final assessment = RecordedDiagnosticCausalAssessment.fromRuntime(
      generation(
        callFacts: {
          'contextPlanning': {'reductionReason': 'sliding_budget_limit'},
        },
      ),
    )!;

    expect(assessment.causalDiagnosis, 'insufficient_data');
    expect(
      assessment.causalStatementCode,
      'history_reduction_not_proven_as_root_cause',
    );
  });

  test('recorded Studio required tracker failure is finite and probable', () {
    final assessment = RecordedDiagnosticCausalAssessment.fromRuntime({
      'finding': 'recorded_studio_runtime_outcome',
      'attempt': 1,
      'factConfidence': 'confirmed_by_check',
      'causalDiagnosis': 'insufficient_data',
      'scope': 'this_saved_runtime_event_only',
      'method': 'native_recorded_runtime_branch',
      'runCompleteness': 'not_proven_by_retained_events',
      'reason': 'required_tracker_failed',
      'stage': 'tracker',
      'callFacts': const <String, Object?>{},
      'automaticRepair': false,
    })!;

    expect(assessment.causalDiagnosis, 'probable_cause');
    expect(
      assessment.causalStatementCode,
      'recorded_studio_required_tracker_failed',
    );
  });

  group('recorded Studio tracker batch retry', () {
    const retryRow = <String, Object?>{
      'kind': 'result_selected',
      'parser_name': 'studio_runtime_v1',
      'parser_code': 'batch_results_rejected_retry',
      'status': 'failed',
      'stage': 'studio.controller',
      'attempt': 1,
      'truncated': 0,
      '_diagnosticIdentityValid': 1,
    };

    for (final attempt in [1, 2]) {
      test('rejected controller attempt $attempt explains the retry', () {
        final runtime = RecordedStudioRuntime.fromColumns({
          ...retryRow,
          'attempt': attempt,
        })!;
        final assessment = RecordedDiagnosticCausalAssessment.fromRuntime(
          runtime,
        )!;

        expect(assessment.causalDiagnosis, 'probable_cause');
        expect(
          assessment.observedFactCode,
          'recorded_studio_controller_batch_retry_decision',
        );
        expect(
          assessment.causalStatementCode,
          'recorded_studio_required_tracker_results_triggered_batch_retry',
        );
        expect(
          assessment.missingEvidence,
          containsAll([
            'complete_linked_run',
            'why_required_tracker_results_were_unusable',
          ]),
        );
        expect(
          assessment.nextSafeStep,
          'inspect_linked_studio_phase_and_adjacent_attempts',
        );
        expect(assessment.toJson()['automaticRepair'], isFalse);
      });
    }

    // Change one recognized field at a time to exercise the assessor's guards.
    for (final (field, value) in const <(String, Object)>[
      ('reason', 'controller_results_accepted'),
      ('eventUnit', 'controller_invocation_outcome'),
      ('stage', 'studio.final'),
      ('outcome', 'executed'),
      ('attempt', 3),
    ]) {
      test('does not assess a retry with $field=$value', () {
        final runtime = RecordedStudioRuntime.fromColumns(retryRow)!;
        final assessment = RecordedDiagnosticCausalAssessment.fromRuntime({
          ...runtime,
          field: value,
        })!;

        expect(assessment.causalDiagnosis, 'insufficient_data');
        expect(
          assessment.causalStatementCode,
          'retained_evidence_does_not_establish_root_cause',
        );
      });
    }
  });
}
