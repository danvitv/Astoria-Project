import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../message_recall_decisions.dart';
import 'recorded_recall_facts.dart';

/// Bounded, text-free observations of the pool actually given to the packer.
/// Candidate position is its 1-based position in that pool.
abstract final class RecordedRecallFragmentDecisions {
  static const maxFragments = 24;
  static const captureDigestField = 'captureBlockDigest';
  static const retrievalPositionField = 'retrievalCandidatePosition';
  static final _digestPattern = RegExp(r'^[a-f0-9]{64}$');

  /// Local-only binding between recorded UTF-16 ranges and opted-in text.
  static String captureDigest(String block) =>
      sha256.convert(utf8.encode(block)).toString();
  static const _maximumUnits = 16777216;
  static const _decisions = {
    'packed',
    'already_visible',
    'empty_text',
    'duplicate_text',
    'group_limit',
    'budget_stopped',
    'top_k_stopped',
    'budget_and_top_k_stopped',
    'invalid_limits',
  };
  static const _estimators = {
    'custom',
    'o200k_base_estimate',
    'approx_chars_per_4',
  };

  /// Invalid new evidence is dropped without losing the legacy aggregate.
  static Map<String, Object?>? validate(
    Object? value, {
    required int candidateCount,
    required int packedCount,
    required String packingOutcome,
  }) {
    if (value is! Map<String, Object?>) return null;
    final digest = value[captureDigestField];
    if (value.length != (value.containsKey(captureDigestField) ? 7 : 6)) {
      return null;
    }
    final budget = value['budgetUnits'];
    final topK = value['topK'];
    final estimate = value['estimatedBlockUnits'];
    final estimator = value['estimator'];
    final fragments = value['fragments'];
    if (value['candidateCount'] is! int ||
        value['candidateCount'] != candidateCount ||
        budget is! int ||
        budget < -_maximumUnits ||
        budget > _maximumUnits ||
        topK is! int ||
        topK < -_maximumUnits ||
        topK > _maximumUnits ||
        estimate is! int ||
        !_count(estimate) ||
        !_estimators.contains(estimator) ||
        fragments is! List ||
        fragments.length !=
            (candidateCount > maxFragments ? maxFragments : candidateCount) ||
        ((budget <= 0 || topK <= 0) != (packingOutcome == 'invalidLimits')) ||
        (topK > 0 && packedCount > topK)) {
      return null;
    }
    final clean = <Map<String, Object?>>[];
    final seenPositions = <int, (int, int)>{};
    var previousCandidate = 0;
    for (final row in fragments) {
      if (row is! Map<String, Object?>) return null;
      final candidate = row['candidatePosition'];
      if (candidate is! int ||
          candidate <= previousCandidate ||
          candidate > candidateCount) {
        return null;
      }
      previousCandidate = candidate;
      final decision = row['packingDecision'];
      if (!_decisions.contains(decision) ||
          ((decision == 'invalid_limits') !=
              (packingOutcome == 'invalidLimits'))) {
        return null;
      }
      if (decision == 'packed') {
        final position = row['packedPosition'];
        final units = row['estimatedBlockUnits'];
        final start = row['blockStart'];
        final end = row['blockEnd'];
        if (row.length != (row.containsKey(retrievalPositionField) ? 7 : 6) ||
            position is! int ||
            position < 1 ||
            position > packedCount ||
            seenPositions.containsKey(position) ||
            units is! int ||
            !_count(units) ||
            (position == packedCount ? units != estimate : units >= budget) ||
            start is! int ||
            !_count(start) ||
            end is! int ||
            !_count(end) ||
            end <= start) {
          return null;
        }
        seenPositions[position] = (start, end);
      } else if (row.length != 2 ||
          (decision == 'budget_stopped' &&
              (estimate < budget || packedCount >= topK)) ||
          (decision == 'top_k_stopped' &&
              (packedCount != topK || estimate >= budget)) ||
          (decision == 'budget_and_top_k_stopped' &&
              (packedCount != topK || estimate < budget))) {
        return null;
      }
      final retrievalPosition = row[retrievalPositionField];
      clean.add(
        Map.unmodifiable({
          for (final entry in row.entries)
            if (entry.key != retrievalPositionField) entry.key: entry.value,
          if (retrievalPosition is int &&
              retrievalPosition >= 1 &&
              retrievalPosition <= RecallRetrievalDecisions.maxCandidates)
            retrievalPositionField: retrievalPosition,
        }),
      );
    }
    if (seenPositions.length !=
        (packedCount > maxFragments ? maxFragments : packedCount)) {
      return null;
    }
    var previousEnd = -1;
    for (final position in seenPositions.keys.toList()..sort()) {
      final (start, end) = seenPositions[position]!;
      if (start <= previousEnd) return null;
      previousEnd = end;
    }
    return Map.unmodifiable({
      for (final entry in value.entries)
        if (entry.key != captureDigestField) entry.key: entry.value,
      if (digest is String &&
          digest.length == 64 &&
          _digestPattern.hasMatch(digest))
        captureDigestField: digest,
      'fragments': List<Map<String, Object?>>.unmodifiable(clean),
    });
  }

  /// Exact offsets are exposed only into the actual displayed captured block.
  /// The reader must establish its unique linkage and unchanged sanitization.
  static Map<String, Object?>? project(
    Map<String, Object?> recallPacking, {
    required bool capturedBlockIsExact,
    required String? capturedText,
  }) {
    final packing = RecordedRecallFacts.validate(recallPacking);
    final details = packing?['fragmentDecisions'];
    if (packing == null || details is! Map<String, Object?>) return null;
    final fragments = (details['fragments'] as List)
        .cast<Map<String, Object?>>();
    final block = packing['assembledBlock'];
    final canPosition =
        capturedBlockIsExact &&
        capturedText != null &&
        details[captureDigestField] == captureDigest(capturedText) &&
        block == 'present_unchanged' &&
        packing['requestMessageIndex'] is int &&
        fragments.every(
          (row) =>
              row['blockEnd'] == null ||
              (row['blockEnd'] as int) <= capturedText.length,
        );
    // The packer carried the retrieval ordinal with the actual chunk. Check
    // it agrees with the independently recorded final ranking, never infer a
    // link for older records from the two position sequences alone.
    final retrieval = packing['retrievalDecisions'];
    final byRank = <Object?, Object?>{
      if (canPosition && retrieval is Map<String, Object?>)
        for (final row
            in (retrieval['candidates'] as List).cast<Map<String, Object?>>())
          if (row['rankedPosition'] != null)
            row['rankedPosition']: row['candidatePosition'],
    };
    return Map.unmodifiable({
      for (final entry in details.entries)
        if (entry.key != captureDigestField) entry.key: entry.value,
      'omittedCount': (details['candidateCount'] as int) - fragments.length,
      'fragments': List<Map<String, Object?>>.unmodifiable([
        for (final row in fragments)
          Map<String, Object?>.unmodifiable({
            'candidatePosition': row['candidatePosition'],
            'packingDecision': row['packingDecision'],
            if (row['packedPosition'] != null) ...{
              'packedPosition': row['packedPosition'],
              'estimatedBlockUnits': row['estimatedBlockUnits'],
              'assemblyStatus': switch (block) {
                'present_unchanged' => 'assembled_before_transport',
                'present_transformed' => 'unknown_after_transform',
                _ => 'not_assembled',
              },
              if (canPosition) ...{
                'captureStart': row['blockStart'],
                'captureEnd': row['blockEnd'],
                if (row[retrievalPositionField] != null &&
                    byRank[row['candidatePosition']] ==
                        row[retrievalPositionField])
                  retrievalPositionField: row[retrievalPositionField],
              },
            },
          }),
      ]),
    });
  }

  static bool _count(int value) => value >= 0 && value <= _maximumUnits;
}
