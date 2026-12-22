import 'recorded_memory_decisions.dart';
import 'recorded_memory_entries.dart';

/// Transient provenance for the dedicated Recall slot, never serialized into
/// a provider request. Positions are collected as the builder emits messages.
final class StudioRecallRouting {
  const StudioRecallRouting(this.coverage, this.source, this.positions)
    : batchBlockCount = null;

  const StudioRecallRouting.batch(this.coverage, String systemPrompt, int count)
    : source = systemPrompt,
      positions = const [],
      batchBlockCount = count;

  final Map<String, dynamic> coverage;
  final String? source;
  final List<int> positions;
  final int? batchBlockCount;

  Map<String, Object?>? observe(
    List<Map<String, dynamic>> request, {
    String? lane,
  }) {
    final recall = coverage['rawRecall'];
    final packing = recall is Map ? recall['finalPacking'] : null;
    if (packing is! Map || packing['selected'] is! List) return null;
    final budget = coverage['budgetTokens'];
    final memory = RecordedMemoryDecisions.capture(
      coverage,
      mode: MemoryDecisionMode.studio,
      entriesEvidence: coverage[RecordedMemoryEntries.field],
      budgetTokens: budget is int ? budget : null,
    );
    if (batchBlockCount case final count?) {
      if (lane != 'controller_batch' ||
          request.firstOrNull?['role'] != 'system') {
        return null;
      }
      return validate({
        'memoryDecisions': ?memory,
        'lane': lane,
        'candidateCount': packing['candidates'],
        'packedFragmentCount': (packing['selected'] as List).length,
        'packingReason': packing['reason'],
        'routedBlockCount': count,
        // XML escaping is part of the original serialization. If any part
        // changes later, do not try to find the private excerpt by text.
        if (count == 0 || request.first['content'] == source)
          'unchangedBlockCount': count,
      });
    }
    if (lane == 'controller_batch') return null;
    var unchanged = 0;
    for (final position in positions) {
      if (position < 0 || position >= request.length || source == null) {
        return null;
      }
      final message = request[position];
      if (message['role'] == 'system' && message['content'] == source) {
        unchanged++;
      }
    }
    return validate({
      'memoryDecisions': ?memory,
      'candidateCount': packing['candidates'],
      'packedFragmentCount': (packing['selected'] as List).length,
      'packingReason': packing['reason'],
      'routedBlockCount': positions.length,
      'unchangedBlockCount': unchanged,
      'lane': ?lane,
    });
  }

  static Map<String, Object?>? validate(Object? value) {
    if (value is! Map<String, Object?>) return null;
    final batch = value['lane'] == 'controller_batch';
    final unverifiedBatch = batch && !value.containsKey('unchangedBlockCount');
    final hasMemory = value.containsKey('memoryDecisions');
    if (value.length - (hasMemory ? 1 : 0) !=
            (value.containsKey('lane') && !unverifiedBatch ? 6 : 5) ||
        (value.containsKey('lane') &&
            !const {
              'think',
              'tracker',
              'post_processing',
              'controller_batch',
            }.contains(value['lane']))) {
      return null;
    }
    final candidates = value['candidateCount'];
    final packed = value['packedFragmentCount'];
    final reason = value['packingReason'];
    final routed = value['routedBlockCount'];
    final unchanged = value['unchangedBlockCount'];
    if (candidates is! int ||
        candidates < 0 ||
        candidates > 100000 ||
        packed is! int ||
        packed < 0 ||
        packed > candidates ||
        routed is! int ||
        routed < 0 ||
        routed > 4096 ||
        (unverifiedBatch
            ? routed == 0
            : unchanged is! int ||
                  unchanged < 0 ||
                  unchanged > routed ||
                  (batch && unchanged != routed)) ||
        !const {
          'success',
          'legacyContent',
          'empty',
          'invalidLimits',
        }.contains(reason) ||
        (reason == 'success') != (packed > 0) ||
        (reason == 'legacyContent' && candidates != 0) ||
        (routed > 0 && reason != 'success' && reason != 'legacyContent')) {
      return null;
    }
    if (!hasMemory) return Map.unmodifiable(value);
    return Map.unmodifiable({
      for (final entry in value.entries)
        if (entry.key != 'memoryDecisions') entry.key: entry.value,
      'memoryDecisions': ?RecordedMemoryDecisions.validate(
        value['memoryDecisions'],
        mode: MemoryDecisionMode.studio,
      ),
    });
  }
}
