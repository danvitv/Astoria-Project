import '../../../core/models/chat_message.dart';

/// Whether the variation restored from [original] is an error variation.
///
/// Error state is tracked per swipe (`swipesMeta[i]['isError']`, see
/// `ChatMessageService.setSwipe`), so a rollback has to read the marker of the
/// swipe it puts back rather than blanket-clearing the flag. Falls back to
/// [ChatMessage.isError] on the snapshot when the meta list carries no marker
/// (legacy messages, or a single-swipe message written before the per-swipe
/// markers existed).
bool restoredVariationIsError(
  ChatMessage original,
  List<Map<String, dynamic>> restoredSwipesMeta,
) {
  final idx = original.swipeId;
  if (idx >= 0 && idx < restoredSwipesMeta.length) {
    final marked = restoredSwipesMeta[idx]['isError'];
    if (marked is bool) return marked;
  }
  return original.isError;
}

/// A marker takes precedence over the legacy message-level flag, which only
/// describes the active outer variation.
bool variationIsError(ChatMessage message, int index) {
  if (index >= 0 && index < message.swipesMeta.length) {
    final marked = message.swipesMeta[index]['isError'];
    if (marked is bool) return marked;
  }
  return index == message.swipeId && message.isError;
}

Map<String, dynamic> errorVariationMeta(Map<String, dynamic> meta) =>
    {...meta, 'isError': true}
      ..remove('agentSwipes')
      ..remove('agentSwipeId');

/// Plans the outer slot of a full regeneration without mutating its rollback
/// snapshot. Replace an error in place to keep sibling variation IDs stable
/// (including their persisted lorebook provenance).
({List<String> swipes, List<Map<String, dynamic>> meta, int index})
planFullRegenSlot(
  ChatMessage original,
  String text,
  Map<String, dynamic> resultMeta,
) {
  final swipes = original.swipes.isEmpty
      ? [original.content]
      : [...original.swipes];
  final active = original.swipeId.clamp(0, swipes.length - 1);
  final meta = [
    for (var i = 0; i < swipes.length; i++)
      i < original.swipesMeta.length
          ? Map<String, dynamic>.from(original.swipesMeta[i])
          : <String, dynamic>{},
  ];
  if (variationIsError(original, active)) {
    swipes[active] = text;
    meta[active] = resultMeta;
    return (swipes: swipes, meta: meta, index: active);
  }

  final activeMeta = meta[active];
  final nested = original.agentSwipes.map((swipe) => swipe.toJson()).toList();
  if (original.agentSwipeId >= 0 && original.agentSwipeId < nested.length) {
    nested[original.agentSwipeId]['time'] ??= original.time;
  }
  meta[active] = {
    ...activeMeta,
    if (!activeMeta.containsKey('genTime')) 'genTime': original.genTime,
    if (!activeMeta.containsKey('reasoning')) 'reasoning': original.reasoning,
    if (!activeMeta.containsKey('tokens')) 'tokens': original.tokens,
    if (!activeMeta.containsKey('time')) 'time': original.time,
    if (!activeMeta.containsKey('studioOutputs'))
      'studioOutputs': original.studioOutputs,
    if (!activeMeta.containsKey('continuationOffset') &&
        original.continuationOffset != null)
      'continuationOffset': original.continuationOffset,
    if (!activeMeta.containsKey('guidanceText') &&
        original.guidanceText != null)
      'guidanceText': original.guidanceText,
    if (!activeMeta.containsKey('guidanceType') &&
        original.guidanceText != null)
      'guidanceType': original.guidanceType,
    if (!activeMeta.containsKey('triggeredLorebooks') &&
        original.triggeredLorebooks.isNotEmpty)
      'triggeredLorebooks': original.triggeredLorebooks
          .map((entry) => entry.toJson())
          .toList(),
    if (!activeMeta.containsKey('triggeredMemories') &&
        original.triggeredMemories.isNotEmpty)
      'triggeredMemories': original.triggeredMemories
          .map((entry) => entry.toJson())
          .toList(),
    if (nested.isNotEmpty) 'agentSwipes': nested,
    if (nested.isNotEmpty)
      'agentSwipeId': original.agentSwipeId.clamp(0, nested.length - 1),
  };
  final index = swipes.length;
  swipes.add(text);
  meta.add(resultMeta);
  return (swipes: swipes, meta: meta, index: index);
}
