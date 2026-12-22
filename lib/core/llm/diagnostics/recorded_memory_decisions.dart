/// One ordinary assembly pass. Never serialize subjects, claims, item IDs,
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
    required String stateRouting,
    required int? budgetTokens,
  }) {
    final knowledge = coverage['knowledgeFilter'];
    final entries = coverage['entryIds'];
    if (knowledge is! Map<String, Object?> || entries is! List) return null;
    final canon = coverage['effectiveCanonPacking'];
    final decisions = canon is Map ? canon['decisions'] : null;
    int count(List<dynamic> rows, String reason) =>
        rows.where((row) => row is Map && row['reason'] == reason).length;
    return validate({
      ...knowledge,
      'stateRouting': stateRouting,
      'scored': coverage['candidatesTotal'],
      'sourceWindowExcluded': coverage['excludedBySourceWindow'],
      'packedEntries': entries.length,
      'budgetUnits': ?budgetTokens,
      'budgetTrimmed': coverage['budgetTrimmed'],
      'memoryMacroMissing': coverage['memoryMacroMissing'],
      if (canon is Map && decisions is List) ...{
        'canonSelected': count(decisions, 'selected'),
        'canonDeferred': count(decisions, 'budgetDeferred'),
        'canonDeduped': count(decisions, 'deduped'),
        'canonUsedUnits': canon['usedTokens'],
        'canonNominalUnits': canon['nominalTokens'],
        'recallReclaimedUnits': canon['reclaimedRecallBudgetTokens'],
      },
    });
  }

  static Map<String, Object?>? validate(Object? value) {
    if (value is! Map<String, Object?>) return null;
    final counts = {
      ..._counts,
      if (value.containsKey('excludedFacts')) ..._projection,
      if (value.containsKey('canonSelected')) ..._canon,
      if (value.containsKey('budgetUnits')) 'budgetUnits',
    };
    if (value.length != counts.length + _flags.length + 2 ||
        !_flags.every((k) => value[k] is bool) ||
        !counts.every(
          (k) => switch (value[k]) {
            int n => n >= 0 && n <= 16777216,
            _ => false,
          },
        ) ||
        !const {
          'no_state_content',
          'existing_marker_skip',
          'hard_block',
        }.contains(value['stateRouting'])) {
      return null;
    }
    int n(String key) => value[key] as int;
    final subjects = n('subjects');
    final valid = switch (value['viewpoint']) {
      'links_filter_inactive' =>
        subjects == 0 &&
            n('deniedEvents') == 0 &&
            !value.containsKey('excludedFacts'),
      'manual' ||
      'ledger_present_focus' ||
      'character_fallback' => subjects == 1,
      'ledger_all_present' ||
      'ledger_unresolved_focus_all_present' => subjects > 0,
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
        n('sourceWindowExcluded') > n('scored')) {
      return null;
    }
    return Map.unmodifiable(value);
  }

  /// Only accepts the same validated call's packing and exact-offset projection.
  static Map<String, Object?> assessment(
    Map<String, Object?> packing,
    Map<String, Object?>? fragments,
  ) {
    final memory = validate(packing['memoryDecisions']);
    final rows = (fragments?['fragments'] as List?)
        ?.cast<Map<String, Object?>>();
    final exact = [
      for (final row in rows ?? const <Map<String, Object?>>[])
        if (row['captureStart'] is int) row['candidatePosition'],
    ];
    bool positive(String key) => ((memory?[key] as int?) ?? 0) > 0;
    return {
      'observations': ?memory,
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
        if (memory == null) 'memory_decisions_unavailable',
        if (memory?['canonSelected'] == null) 'canon_packing_unavailable',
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
