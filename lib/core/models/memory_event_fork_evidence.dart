import 'dart:convert';

import 'chat_message.dart';
import 'memory_source_manifest.dart';

/// Complete transitive story input of a reviewed request. Null means some
/// input was not bounded; cited sources alone never supply this evidence.
abstract final class MemoryEventForkEvidence {
  // Earlier versions did not cover all prompt-visible source text, including
  // Memory Book keywords. They cannot authorize inheritance or a new proof.
  static const _chronologyVersion = 3;

  static String? encode(
    List<ChatMessage> history,
    Iterable<MemorySourceStamp> sources,
  ) {
    final byId = <String, MemorySourceStamp>{};
    for (final stamp in sources) {
      final previous = byId[stamp.messageId];
      if (previous != null && !previous.matchesStamp(stamp)) return null;
      byId[stamp.messageId] = stamp;
    }
    if (byId.isEmpty || byId.containsKey('')) return null;
    final ordered = <MemorySourceStamp>[];
    final seen = <String>{};
    for (final message in history) {
      final stamp = byId[message.id];
      if (stamp == null) continue;
      if (!seen.add(message.id) || !stamp.matches(message)) return null;
      ordered.add(stamp);
    }
    if (ordered.length != byId.length) return null;
    return jsonEncode({
      'version': _chronologyVersion,
      'messages': [for (final stamp in ordered) stamp.toJson()],
    });
  }

  static List<MemorySourceStamp>? decode(String? json) {
    if (json == null) return null;
    try {
      final data = jsonDecode(json);
      if (data is! Map || data['version'] != _chronologyVersion) return null;
      final raw = data['messages'];
      if (raw is! List || raw.isEmpty) return null;
      final stamps = [
        for (final item in raw)
          MemorySourceStamp.fromJson(item as Map<String, dynamic>),
      ];
      if (stamps.map((stamp) => stamp.messageId).toSet().length !=
              stamps.length ||
          stamps.any(
            (stamp) =>
                stamp.messageId.isEmpty ||
                stamp.swipeId < 0 ||
                stamp.agentSwipeId < 0 ||
                !RegExp(r'^[a-f0-9]{64}$').hasMatch(stamp.contentHash),
          )) {
        return null;
      }
      return stamps;
    } on Object {
      return null;
    }
  }

  static bool verifies(String? json, List<ChatMessage> history) {
    final stamps = decode(json);
    return stamps != null && encode(history, stamps) == json;
  }
}

extension on MemorySourceStamp {
  bool matchesStamp(MemorySourceStamp other) =>
      messageId == other.messageId &&
      swipeId == other.swipeId &&
      agentSwipeId == other.agentSwipeId &&
      contentHash == other.contentHash;
}
