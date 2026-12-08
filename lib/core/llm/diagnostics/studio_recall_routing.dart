/// Transient provenance for the dedicated Recall slot, never serialized into
/// a provider request. Positions are collected as the builder emits messages.
final class StudioRecallRouting {
  const StudioRecallRouting(this.coverage, this.source, this.positions);

  final Map<String, dynamic> coverage;
  final String? source;
  final List<int> positions;

  Map<String, Object?>? observe(
    List<Map<String, dynamic>> request, {
    String? lane,
  }) {
    final recall = coverage['rawRecall'];
    final packing = recall is Map ? recall['finalPacking'] : null;
    if (packing is! Map || packing['selected'] is! List) return null;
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
      'candidateCount': packing['candidates'],
      'packedFragmentCount': (packing['selected'] as List).length,
      'packingReason': packing['reason'],
      'routedBlockCount': positions.length,
      'unchangedBlockCount': unchanged,
      'lane': ?lane,
    });
  }

  static Map<String, Object?>? validate(Object? value) {
    if (value is! Map<String, Object?> ||
        value.length != (value.containsKey('lane') ? 6 : 5) ||
        (value.containsKey('lane') &&
            !const {
              'think',
              'tracker',
              'post_processing',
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
        unchanged is! int ||
        unchanged < 0 ||
        unchanged > routed ||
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
    return Map.unmodifiable(value);
  }
}
