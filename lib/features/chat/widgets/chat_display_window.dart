import '../../../core/models/chat_message.dart';
import '../chat_state.dart';

typedef ChatDisplaySlice = ({int startIndex, List<ChatMessage> messages});

/// Presentation only: never supplies partial history to a chat action.
///
/// `ChatState` remains authoritative for messages, including live edits and
/// optimistic writes. A send may publish its earlier scrollback offset, so the
/// display retains its own lower bound until a different session is shown.
final class ChatDisplayWindow {
  String? _sessionId;
  int? _start;
  ChatDisplaySlice? _display;

  ChatDisplaySlice project(
    ChatState state, {
    required bool fullSearch,
    String? anchorId,
  }) {
    final all = state.messages;
    if (_sessionId != state.session?.id) {
      _sessionId = state.session?.id;
      _start = null;
      _display = null;
    }
    final canonicalStart = state.visibleStartIndex < all.length
        ? state.visibleStartIndex
        : 0;
    var start = _start ?? canonicalStart;
    final previous = _display;
    if (start > 0 &&
        previous != null &&
        previous.startIndex == start &&
        previous.messages.isNotEmpty &&
        start < all.length &&
        all[start].id != previous.messages.first.id) {
      // A bulk delete can remove older IDs without mounting their bodies.
      // Rebase the page on the surviving first displayed message.
      final firstId = previous.messages.first.id;
      final rebased = all.indexWhere((message) => message.id == firstId);
      if (rebased >= 0 && rebased < start) start = rebased;
    }
    if (canonicalStart < start) start = canonicalStart;
    if (fullSearch) {
      // The existing JS highlights are globally numbered in DOM order.
      // Expose the whole transcript once; closing search must not yank the
      // reader away from the match they just navigated to.
      start = 0;
    } else if (anchorId != null && anchorId.isNotEmpty && start > 0) {
      final anchor = all.indexWhere((message) => message.id == anchorId);
      if (anchor >= 0 && anchor < start) {
        // Include a page of context leading up to the requested notification.
        start = (anchor - ChatState.olderPageSize + 1).clamp(0, start);
      }
    }
    _start = start;
    return _display = (
      startIndex: start,
      messages: start == 0 ? all : all.sublist(start),
    );
  }

  bool loadOlder(ChatDisplaySlice display) {
    // A queued callback from an older widget/session cannot page the new one.
    if (_display != display || _start != display.startIndex || _start == 0) {
      return false;
    }
    _start = (display.startIndex - ChatState.olderPageSize).clamp(
      0,
      display.startIndex,
    );
    return true;
  }
}
