import 'dart:convert';

import 'chat_message.dart';

/// Compares the exact reply and variation evidence used by generation guards.
bool sameGenerationAnchor(ChatMessage expected, ChatMessage current) {
  return expected.content == current.content &&
      expected.swipeId == current.swipeId &&
      expected.agentSwipeId == current.agentSwipeId &&
      jsonEncode(expected.swipes) == jsonEncode(current.swipes) &&
      jsonEncode(expected.swipesMeta) == jsonEncode(current.swipesMeta) &&
      jsonEncode(
            expected.agentSwipes.map((swipe) => swipe.toJson()).toList(),
          ) ==
          jsonEncode(
            current.agentSwipes.map((swipe) => swipe.toJson()).toList(),
          );
}
