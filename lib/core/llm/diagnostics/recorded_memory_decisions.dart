import 'recorded_memory_entries.dart';

enum MemoryDecisionMode { ordinary, studio }

/// One assembly pass. Never serialize subjects, claims, item IDs,
/// tracker values, selection identities, or a copy of the coverage map.
abstract final class RecordedMemoryDecisions {
  static const _counts = {
    'subjects',
    'deniedEvents',
    'deniedSpeech',
    'invalidEvents',
    'excludedEntries',
    'restrictedSourceIds',
    'historyRemoved',
    'scored',
    'sourceWindowExcluded',
    'packedEntries',
  };
  static const _projection = {
    'excludedFacts',
    'excludedTrackerKeys',
    'excludedTransitions',
  };
  static const _canon = {
    'canonSelected',
    'canonDeferred',
    'canonDeduped',
    'canonUsedUnits',
    'canonNominalUnits',
    'recallReclaimedUnits',
  };
  static const _flags = {
    'recallSourceFence',
    'budgetTrimmed',
    'memoryMacroMissing',
  };

  static Map<String, Object?>? capture(
    Map<String, dynamic> coverage, {
    required MemoryDecisionMode mode,
    bool fallback = false,
    Object? entriesEvidence,
    required int? budgetTokens,
  }) {
    final knowledge = coverage['knowledgeFilter'];
    final entries = coverage['entryIds'];
    if (knowledge is! Map<String, Object?> || entries is! List) return null;
    final canon = mode == MemoryDecisionMode.studio
        ? coverage['effectiveCanonPacking']
        : null;
    final decisions = canon is Map ? canon['decisions'] : null;
    int count(List<dynamic> rows, String reason) =>
        rows.where((row) => row is Map && row['reason'] == reason).length;
    return validate({
      ...knowledge,
      if (!fallback) RecordedMemoryEntries.field: ?entriesEvidence,
      'mode': mode.name,
      if (fallback) 'assembly': 'no_preset',
      'scored': coverage['candidatesTotal'],
      if (!fallback) 'sourceWindowExcluded': coverage['excludedBySourceWindow'],
      if (!fallback) 'packedEntries': entries.length,
      'budgetUnits': ?budgetTokens,
      if (!fallback) 'budgetTrimmed': coverage['budgetTrimmed'],
      if (!fallback && mode == MemoryDecisionMode.ordinary)
        'memoryMacroMissing': coverage['memoryMacroMissing'],
      if (canon is Map && decisions is List) ...{
        'canonSelected': count(decisions, 'selected'),
        'canonDeferred': count(decisions, 'budgetDeferred'),
        'canonDeduped': count(decisions, 'deduped'),
        'canonUsedUnits': canon['usedTokens'],
        'canonNominalUnits': canon['nominalTokens'],
        'recallReclaimedUnits': canon['reclaimedRecallBudgetTokens'],
      },
    }, mode: mode);
  }

  static Map<String, Object?>? validate(
    Object? value, {
    MemoryDecisionMode mode = MemoryDecisionMode.ordinary,
  }) {
    if (value is! Map<String, Object?>) return null;
    final studio = mode == MemoryDecisionMode.studio;
    // Old ordinary records may contain scene-derived decisions. Drop that
    // optional unit rather than relabelling its viewpoint or losing Recall.
    final legacy = !value.containsKey('mode');
    if (legacy
        ? studio || value['stateRouting'] != 'no_state_content'
        : value['mode'] != mode.name) {
      return null;
    }
    final fallback = !studio && !legacy && value['assembly'] == 'no_preset';
    final counts = {
      ..._counts,
      if (studio && value.containsKey('excludedFacts')) ..._projection,
      if (studio && value.containsKey('canonSelected')) ..._canon,
      if (value.containsKey('budgetUnits')) 'budgetUnits',
    };
    final flags = {..._flags};
    if (studio || fallback) flags.remove('memoryMacroMissing');
    if (fallback) {
      flags.remove('budgetTrimmed');
      counts.removeAll({'sourceWindowExcluded', 'packedEntries'});
    }
    final hasEntries =
        !fallback && !legacy && value.containsKey(RecordedMemoryEntries.field);
    if (value.length !=
            counts.length +
                flags.length +
                (fallback ? 3 : 2) +
                (hasEntries ? 1 : 0) ||
        !flags.every((k) => value[k] is bool) ||
        !counts.every(
          (k) => switch (value[k]) {
            int n => n >= 0 && n <= 16777216,
            _ => false,
          },
        )) {
      return null;
    }
    int n(String key) => value[key] as int;
    final subjects = n('subjects');
    final valid = switch (value['viewpoint']) {
      'links_filter_inactive' =>
        subjects == 0 &&
            n('deniedEvents') == 0 &&
            !value.containsKey('excludedFacts'),
      'ledger_present_focus' => studio && subjects == 1,
      'manual' || 'character_fallback' => subjects == 1,
      'ledger_all_present' ||
      'ledger_unresolved_focus_all_present' => studio && subjects > 0,
      _ => false,
    };
    if (!valid ||
        n('deniedEvents') < n('deniedSpeech') + n('invalidEvents') ||
        (n('deniedEvents') == 0) != (n('excludedEntries') == 0) ||
        (n('excludedEntries') == 0 && n('restrictedSourceIds') != 0) ||
        (n('restrictedSourceIds') == 0 &&
            (n('historyRemoved') != 0 || value['recallSourceFence'] == true)) ||
        (counts.contains('recallReclaimedUnits') &&
            n('recallReclaimedUnits') > 5000) ||
        (!fallback && n('sourceWindowExcluded') > n('scored'))) {
      return null;
    }
    return Map.unmodifiable({
      if (hasEntries)
        RecordedMemoryEntries.field: ?RecordedMemoryEntries.validate(value),
      'mode': mode.name,
      'viewpoint': value['viewpoint'],
      if (fallback) 'assembly': 'no_preset',
      for (final key in [...counts, ...flags]) key: value[key],
    });
  }

  /// Only accepts the same validated call's packing and exact-offset projection.
  static Map<String, Object?> assessment(
    Map<String, Object?> packing,
    Map<String, Object?>? fragments, {
    String? Function(String)? revisionReference,
    MemoryDecisionMode mode = MemoryDecisionMode.ordinary,
  }) {
    final validated = validate(packing['memoryDecisions'], mode: mode);
    final memory = validated == null ? null : Map.of(validated);
    final evidence =
        memory?.remove(RecordedMemoryEntries.field)
            as List<Map<String, Object?>>?;
    final decisions = [
      for (final row in evidence ?? const <Map<String, Object?>>[])
        if (revisionReference?.call(row['digest'] as String) case final ref?)
          {
            'revisionReference': ref,
            for (final e in row.entries)
              if (e.key != 'digest') e.key: e.value,
          },
    ];
    final rows = (fragments?['fragments'] as List?)
        ?.cast<Map<String, Object?>>();
    final exact = [
      for (final row in rows ?? const <Map<String, Object?>>[])
        if (row['captureStart'] is int) row['candidatePosition'],
    ];
    bool positive(String key) => ((memory?[key] as int?) ?? 0) > 0;
    return {
      'mode': mode.name,
      'scope': mode == MemoryDecisionMode.studio
          ? 'prepared_context_only'
          : 'local_assembly_only',
      'observations': ?memory,
      if (decisions.isNotEmpty) ...{
        'entryDecisions': decisions,
        'unreportedCount':
            (memory!['scored'] as int) +
            (memory['excludedEntries'] as int) -
            decisions.length,
      },
      'exactRecallCandidatePositions': exact,
      'hypotheses': [
        if (positive('deniedSpeech')) 'speech_not_understood_by_all_viewpoints',
        if (positive('excludedEntries'))
          'viewpoint_filter_may_explain_omission',
        if (positive('sourceWindowExcluded')) 'source_already_visible',
        if (memory?['budgetTrimmed'] == true) 'memory_budget_pressure',
        if (memory?['memoryMacroMissing'] == true) 'missing_memory_macro',
        if (positive('canonDeferred')) 'canon_budget_pressure',
        if (positive('canonDeduped')) 'canon_duplicate_suppression',
        if (exact.isNotEmpty) 'possible_recall_route_check_excerpt_first',
      ],
      'unknown': [
        if (decisions.isEmpty && memory?['assembly'] != 'no_preset')
          'entry_decisions_unavailable',
        if (memory == null) 'memory_decisions_unavailable',
        if (mode == MemoryDecisionMode.studio &&
            memory?['canonSelected'] == null)
          'canon_packing_unavailable',
        if (rows == null || fragments?['omittedCount'] != 0)
          'fragment_coverage_incomplete',
        if (exact.isEmpty) 'no_exact_captured_fragment_link',
        'subject_and_secret_identity',
        'provider_receipt_and_model_reasoning',
      ],
      'alternatives': [
        'independent_retelling',
        'other_prompt_blocks',
        'model_inference',
      ],
      'nextCheck': exact.isEmpty
          ? 'verify_turn_and_retained_request_coverage'
          : 'compare_same_record_fragment_offsets_with_captured_text',
    };
  }
}
