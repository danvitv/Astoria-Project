import '../message_recall_decisions.dart';
import '../message_recall_result.dart';
import 'recorded_recall_fragment_decisions.dart';
import 'recorded_memory_decisions.dart';

/// Counts only. Never copies the search query, source text, IDs or scores.
abstract final class RecordedRecallFacts {
  static const _rankingCounts = {
    'normalizedOnlyOverlapCandidates',
    'lexicalAdmissionsBelowThreshold',
  };
  static const _rankingFields = {'lexicalAntecedentAdded', ..._rankingCounts};
  static const _optionalFields = {
    'memoryDecisions',
    'fragmentDecisions',
    'retrievalDecisions',
    ..._rankingFields,
  };
  static const _packingReasons = {
    'success',
    'legacyContent',
    'empty',
    'invalidLimits',
  };
  static const _blockStates = {
    'present_unchanged',
    'present_transformed',
    'absent',
  };

  static Map<String, Object?>? fromPacking({
    required Object? recall,
    required Map<String, dynamic> packing,
    required String? originalBlock,
    required String? finalBlock,
    required int? requestMessageIndex,
    Map<String, Object?>? fragmentDecisions,
    Map<String, Object?>? memoryDecisions,
  }) {
    final retrieval = recall is Map ? recall : const <String, Object?>{};
    final rawCounters = retrieval['counters'];
    final counters = rawCounters is Map
        ? rawCounters
        : const <String, Object?>{};
    final antecedent = counters['lexicalAntecedentAdded'];
    final selected = packing['selected'];
    return validate({
      'retrievalOutcome': retrieval['reason'] ?? 'not_recorded',
      'retrievedCandidates': retrieval['candidateCount'],
      if (antecedent == 0 || antecedent == 1)
        'lexicalAntecedentAdded': antecedent == 1,
      for (final key in _rankingCounts)
        if (_count(counters[key])) key: counters[key],
      'packingOutcome': packing['reason'],
      'packingCandidates': packing['candidates'],
      'alreadyVisibleExcluded': packing['visibleRejected'],
      'duplicatesExcluded': packing['duplicates'],
      'selectedBeforeTransforms': selected is List ? selected.length : null,
      'fragmentDecisions': ?fragmentDecisions,
      'memoryDecisions': ?memoryDecisions,
      'retrievalDecisions': retrieval['retrievalDecisions'],
      'requestMessageIndex': finalBlock == null || finalBlock.trim().isEmpty
          ? null
          : requestMessageIndex,
      'assembledBlock': finalBlock == null || finalBlock.trim().isEmpty
          ? 'absent'
          : finalBlock == originalBlock
          ? 'present_unchanged'
          : 'present_transformed',
    });
  }

  static Map<String, Object?>? validate(Object? value) {
    if (value is! Map<String, Object?>) return null;
    // Fallback never runs the packer: there are no candidate/rejection counts.
    if (value['packingOutcome'] == 'no_preset') {
      if (value['assembledBlock'] != 'absent' ||
          value.keys.any(
            (key) => !const {
              'packingOutcome',
              'assembledBlock',
              'memoryDecisions',
              'requestMessageIndex',
            }.contains(key),
          ) ||
          value['requestMessageIndex'] != null) {
        return null;
      }
      final memory = RecordedMemoryDecisions.validate(value['memoryDecisions']);
      return Map.unmodifiable({
        'packingOutcome': 'no_preset',
        'assembledBlock': 'absent',
        if (memory?['assembly'] == 'no_preset') 'memoryDecisions': memory,
      });
    }
    final baseLength = value.keys
        .where((key) => !_optionalFields.contains(key))
        .length;
    if ((baseLength != 8 && baseLength != 9) ||
        (value.containsKey('lexicalAntecedentAdded') &&
            value['lexicalAntecedentAdded'] is! bool) ||
        _rankingCounts.any(
          (key) => value.containsKey(key) && !_count(value[key]),
        )) {
      return null;
    }
    final retrieval = value['retrievalOutcome'];
    final retrieved = value['retrievedCandidates'];
    final packing = value['packingOutcome'];
    final candidates = value['packingCandidates'];
    final visible = value['alreadyVisibleExcluded'];
    final duplicates = value['duplicatesExcluded'];
    final selected = value['selectedBeforeTransforms'];
    final block = value['assembledBlock'];
    final index = value['requestMessageIndex'];
    if (baseLength == 9 &&
        (!value.containsKey('requestMessageIndex') ||
            (index != null &&
                (block == 'absent' ||
                    index is! int ||
                    index < 0 ||
                    index >= 4096)))) {
      return null;
    }
    if (retrieval == 'not_recorded'
        ? !value.containsKey('retrievedCandidates') || retrieved != null
        : !MessageRecallReason.values.any(
                (reason) => reason.name == retrieval,
              ) ||
              !_count(retrieved)) {
      return null;
    }
    if (!_packingReasons.contains(packing) ||
        !_blockStates.contains(block) ||
        candidates is! int ||
        !_count(candidates) ||
        visible is! int ||
        !_count(visible) ||
        duplicates is! int ||
        !_count(duplicates) ||
        selected is! int ||
        !_count(selected) ||
        visible + duplicates + selected > candidates ||
        (packing == 'success') != (selected > 0) ||
        (packing == 'legacyContent' && candidates != 0) ||
        ((packing == 'invalidLimits' || packing == 'empty') &&
            block != 'absent')) {
      return null;
    }
    final fragmentDecisions = RecordedRecallFragmentDecisions.validate(
      value['fragmentDecisions'],
      candidateCount: candidates,
      packedCount: selected,
      packingOutcome: packing as String,
    );
    final retrievalDecisions =
        retrieved is int &&
            const {
              'success',
              'belowThreshold',
              'dimensionMismatch',
              'noUsableCandidates',
            }.contains(retrieval)
        ? _validateRetrieval(value['retrievalDecisions'], retrieved)
        : null;
    return Map<String, Object?>.unmodifiable({
      for (final entry in value.entries)
        if (entry.key != 'memoryDecisions' &&
            entry.key != 'fragmentDecisions' &&
            entry.key != 'retrievalDecisions')
          entry.key: entry.value,
      'fragmentDecisions': ?fragmentDecisions,
      if (value['memoryDecisions'] is! Map ||
          (value['memoryDecisions'] as Map)['assembly'] == null)
        'memoryDecisions': ?RecordedMemoryDecisions.validate(
          value['memoryDecisions'],
        ),
      'retrievalDecisions': ?retrievalDecisions,
    });
  }

  /// The trace is a bounded prefix, independent of the packing/capture pool.
  /// A malformed trace must not hide otherwise valid aggregate or packing facts.
  static Map<String, Object?>? _validateRetrieval(
    Object? value,
    int retrieved,
  ) {
    if (value is! Map<String, Object?> || value.length != 2) return null;
    final count = value['consideredCount'];
    final rows = value['candidates'];
    if (count is! int ||
        !_count(count) ||
        count == 0 ||
        count < retrieved ||
        rows is! List) {
      return null;
    }
    const cap = RecallRetrievalDecisions.maxCandidates;
    if (rows.length != (count > cap ? cap : count)) return null;
    final clean = <Map<String, Object?>>[];
    final ranks = <int>{};
    for (final (index, row) in rows.indexed) {
      if (row is! Map<String, Object?> ||
          row['candidatePosition'] is! int ||
          row['candidatePosition'] != index + 1) {
        return null;
      }
      final decision = RecallRetrievalDecision.values
          .where((item) => item.wireName == row['retrievalDecision'])
          .firstOrNull;
      if (decision == null) return null;
      final hasRank = switch (decision) {
        RecallRetrievalDecision.semantic ||
        RecallRetrievalDecision.lexical ||
        RecallRetrievalDecision.continuityPair => true,
        _ => false,
      };
      final rank = row['rankedPosition'];
      if (row.length != (hasRank ? 3 : 2) ||
          (decision == RecallRetrievalDecision.continuityPair && rank != 1) ||
          (hasRank &&
              (rank is! int ||
                  rank < 1 ||
                  rank > retrieved ||
                  !ranks.add(rank)))) {
        return null;
      }
      clean.add(
        Map.unmodifiable({
          'candidatePosition': index + 1,
          'retrievalDecision': decision.wireName,
          if (hasRank) 'rankedPosition': rank,
        }),
      );
    }
    if (count == rows.length && ranks.length != retrieved) return null;
    return Map.unmodifiable({
      'consideredCount': count,
      'candidates': List<Map<String, Object?>>.unmodifiable(clean),
    });
  }

  static bool _count(Object? value) =>
      value is int && value >= 0 && value <= 16777216;
}
