import 'studio_runtime_call_facts.dart';

/// Recognizes only the closed orchestration vocabulary, never saved settings,
/// output/error prose, or arbitrary JSON claiming an outcome.
abstract final class RecordedStudioRuntime {
  static Map<String, Object?>? fromColumns(Map<String, Object?> row) {
    if (row['parser_name'] != 'studio_runtime_v1' ||
        row['status_code'] != null ||
        row['truncated'] != 0 ||
        row['_diagnosticIdentityValid'] != 1) {
      return null;
    }
    final attempt = row['attempt'];
    if (attempt is! int || attempt < 1 || attempt > 3) return null;
    final stage = row['stage'];
    if (!const {
      'studio.pre_generation.phase',
      'studio.controller',
      'studio.final',
      'studio.post_processing',
    }.contains(stage)) {
      return null;
    }
    final phase = stage == 'studio.pre_generation.phase';
    final status = row['status'];
    final reason = row['parser_code'];
    final expectedKind = phase
        ? status == 'blocking_failure'
              ? 'pipeline_failed'
              : 'pipeline_completed'
        : 'result_selected';
    if (row['kind'] != expectedKind) return null;
    final valid = switch ((status, reason)) {
      ('executed', 'pre_generation_completed') => phase,
      (
        'skipped',
        'no_enabled_agents' ||
            'no_final_agent' ||
            'no_pre_generation_controllers',
      ) =>
        phase,
      (
        'blocking_failure',
        'missing_preset' ||
            'think_writer_missing' ||
            'pre_generation_exception' ||
            'pre_generation_timeout',
      ) =>
        phase,
      ('executed', 'controller_results_accepted') =>
        stage == 'studio.controller',
      ('failed', 'batch_results_rejected_retry') =>
        stage == 'studio.controller' && attempt < 3,
      ('blocking_failure', 'required_tracker_failed') =>
        phase || stage == 'studio.controller',
      ('skipped', 'cache_hit') => stage == 'studio.controller',
      ('executed', 'post_processing_output_applied') ||
      (
        'skipped',
        'post_processing_empty_output',
      ) => stage == 'studio.post_processing',
      ('blocking_failure', 'post_processing_retries_exhausted') =>
        stage == 'studio.post_processing' && attempt == 3,
      ('executed', 'writer_audit_used_later_close') ||
      (
        'skipped',
        'writer_audit_unclosed' || 'writer_audit_no_visible_text',
      ) => stage == 'studio.final' && attempt == 1,
      ('executed', 'chat_response_committed') ||
      ('skipped', 'chat_response_commit_rejected') ||
      ('failed', 'chat_response_commit_failed') ||
      ('executed', 'chat_continuation_committed') ||
      (
        'skipped',
        'chat_continuation_commit_rejected' ||
            'chat_continuation_no_usable_text',
      ) ||
      ('failed', 'chat_continuation_commit_failed') ||
      ('executed', 'chat_continuation_stop_partial_committed') ||
      (
        'skipped',
        'chat_continuation_stop_commit_rejected' ||
            'chat_continuation_stop_no_usable_text',
      ) ||
      (
        'failed',
        'chat_continuation_stop_commit_failed',
      ) => stage == 'studio.final' && attempt == 1,
      ('executed', 'transport_completed') ||
      ('failed', 'transport_failed') ||
      (
        'fallback',
        'idle_timeout_partial' || 'cancelled_child_partial',
      ) => !phase,
      ('cancelled', 'cancelled') => true,
      _ => false,
    };
    if (!valid) return null;
    final auditDecision = switch (reason) {
      'writer_audit_used_later_close' => 'used_later_closing_tag',
      'writer_audit_unclosed' => 'missing_closing_tag',
      'writer_audit_no_visible_text' => 'no_visible_text_after_audit',
      _ => null,
    };
    final responseCommit = switch (reason) {
      'chat_response_committed' => 'committed_to_local_chat',
      'chat_response_commit_rejected' => 'local_chat_commit_rejected',
      'chat_response_commit_failed' => 'local_chat_commit_failed',
      _ => null,
    };
    final postProcessingDecision = switch (reason) {
      'post_processing_output_applied' => 'replaced_pipeline_response',
      'post_processing_empty_output' => 'kept_previous_pipeline_response',
      'post_processing_retries_exhausted' => 'blocked_pipeline_response',
      _ => null,
    };
    final continuationOutcome = switch (reason) {
      'chat_continuation_committed' => 'appended_to_existing_local_message',
      'chat_continuation_commit_rejected' => 'local_chat_commit_rejected',
      'chat_continuation_commit_failed' => 'local_chat_commit_failed',
      'chat_continuation_no_usable_text' => 'no_usable_text_to_append',
      _ => null,
    };
    final continuationStopOutcome = switch (reason) {
      'chat_continuation_stop_partial_committed' =>
        'partial_appended_to_existing_local_message',
      'chat_continuation_stop_commit_rejected' => 'local_chat_commit_rejected',
      'chat_continuation_stop_commit_failed' => 'local_chat_commit_failed',
      'chat_continuation_stop_no_usable_text' => 'no_usable_text_to_append',
      _ => null,
    };
    var callFacts =
        !phase &&
            const {
              'transport_completed',
              'transport_failed',
              'idle_timeout_partial',
              'cancelled_child_partial',
              'cancelled',
            }.contains(reason)
        ? StudioRuntimeCallFacts.fromSavedPayload(row['payload_json'])
        : null;
    if (callFacts?.containsKey('recallPacking') == true) callFacts = null;
    if (callFacts != null) {
      final branch =
          (callFacts['streamObservation'] as Map)['completionBranch'];
      final consistent = switch ((reason, branch)) {
        ('transport_completed', 'complete') ||
        ('transport_failed', 'error' || 'timeout') ||
        ('idle_timeout_partial', 'idle_timeout') ||
        ('cancelled_child_partial', 'cancel_with_streamed_text') ||
        ('cancelled', 'cancelled') => true,
        _ => false,
      };
      if (!consistent) callFacts = null;
      final routing = callFacts?['studioRecallRouting'];
      if (routing is Map<String, Object?> &&
          !switch ((stage, routing['lane'])) {
            ('studio.final', null) ||
            ('studio.controller', 'think' || 'tracker' || 'controller_batch') ||
            ('studio.post_processing', 'post_processing') => true,
            _ => false,
          }) {
        callFacts = Map.unmodifiable(
          Map<String, Object?>.of(callFacts!)
            ..remove('studioRecallRouting')
            ..['contextEvidence'] =
                'constructed_studio_request_budget_not_provider_accounting',
        );
      }
    }
    return {
      'finding': 'recorded_studio_runtime_outcome',
      'outcome': status,
      'reason': reason,
      'stage': stage,
      'attempt': attempt,
      'factConfidence': 'confirmed_by_check',
      'causalDiagnosis': 'insufficient_data',
      'scope': 'this_saved_runtime_event_only',
      'method': 'native_recorded_runtime_branch',
      'eventUnit': phase
          ? 'pre_generation_phase_decision'
          : reason == 'cache_hit'
          ? 'controller_cache_decision'
          : reason == 'batch_results_rejected_retry'
          ? 'controller_batch_retry_decision'
          : auditDecision != null
          ? 'writer_audit_split_decision'
          : postProcessingDecision != null
          ? 'post_processing_selection_decision'
          : responseCommit != null
          ? 'chat_response_commit_outcome'
          : continuationOutcome != null
          ? 'chat_continuation_outcome'
          : continuationStopOutcome != null
          ? 'chat_continuation_stop_outcome'
          : reason == 'controller_results_accepted' ||
                reason == 'required_tracker_failed'
          ? 'controller_invocation_outcome'
          : 'transport_completion_outcome',
      'transportEvidence': 'not_proven_by_runtime_event',
      'runCompleteness': 'not_proven_by_retained_events',
      'automaticRepair': false,
      'auditDecision': ?auditDecision,
      'responseSelection': ?postProcessingDecision,
      'responseCommit': ?responseCommit,
      'continuationOutcome': ?continuationOutcome,
      'continuationStopOutcome': ?continuationStopOutcome,
      'callFacts': ?callFacts,
    };
  }
}
