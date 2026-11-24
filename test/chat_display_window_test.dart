import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/features/chat/bridge/chat_bridge_controller.dart';
import 'package:glaze_flutter/features/chat/chat_state.dart';
import 'package:glaze_flutter/features/chat/widgets/chat_display_window.dart';
import 'package:glaze_flutter/features/chat/widgets/chat_message_sync.dart';

ChatState _state(String id) => ChatState(
  session: ChatSession(
    id: id,
    characterId: 'char',
    sessionIndex: 0,
    messages: [
      for (var i = 0; i < 65; i++)
        ChatMessage(id: '$id-$i', role: 'user', content: '$i', timestamp: i),
    ],
  ),
  visibleStartIndex: 45,
);

void main() {
  test('opens the tail and prepends one page without changing owner state', () {
    final display = ChatDisplayWindow();
    final owner = _state('session');
    final tail = display.project(owner, fullSearch: false);
    expect(tail.startIndex, 45);
    expect(
      tail.messages.map((m) => m.id),
      owner.messages.skip(45).map((m) => m.id),
    );
    expect(display.loadOlder(tail), isTrue);
    expect(display.loadOlder(tail), isFalse);
    final older = display.project(owner, fullSearch: false);
    expect(older.startIndex, 25);
    expect(older.messages.first, same(owner.messages[25]));
    expect(owner.messages.length, 65);
    expect(owner.visibleStartIndex, 45);
  });

  test('search covers the full transcript without collapsing on close', () {
    final display = ChatDisplayWindow();
    final owner = _state('session');
    final tail = display.project(owner, fullSearch: false);
    expect(display.project(owner, fullSearch: true).messages, owner.messages);
    expect(display.project(owner, fullSearch: false).startIndex, 0);
    final other = display.project(_state('other'), fullSearch: false);
    expect(other.startIndex, 45);
    expect(display.loadOlder(tail), isFalse);
  });

  test('an older anchor expands the window but a stale ID does not', () {
    final display = ChatDisplayWindow();
    final owner = _state('session');
    expect(
      display
          .project(owner, fullSearch: false, anchorId: 'other-30')
          .startIndex,
      45,
    );
    final result = display.project(
      owner,
      fullSearch: false,
      anchorId: 'session-30',
    );
    expect(result.startIndex, 11);
    expect(result.messages[30 - result.startIndex].id, 'session-30');
  });

  test('deletion above the page keeps its first visible message', () {
    final window = ChatDisplayWindow();
    final owner = _state('session');
    final tail = window.project(owner, fullSearch: false);
    final trimmed = owner.copyWith(
      session: owner.session!.copyWith(messages: owner.messages.sublist(3)),
    );
    final projected = window.project(trimmed, fullSearch: false);
    expect(projected.startIndex, 42);
    expect(projected.messages.first, same(tail.messages.first));
  });

  test(
    'only a pure page uses prepend; concurrent append uses anchor reset',
    () async {
      final messages = _state('session').messages;
      final tail = messages.sublist(45);
      final extended = messages.sublist(25);
      final bridge = _RecordingBridge();
      Future<void> sync(List<ChatMessage> current) =>
          const ChatMessageSync().sync(
            bridge: bridge,
            oldMsgs: tail,
            newMsgs: current,
            oldVisibleStartIndex: 45,
            visibleStartIndex: 25,
            busy: true,
            sessionSwitching: false,
          );
      await sync(extended);
      expect(bridge.prepend, (start: 25, count: 20));
      expect(bridge.replacement, isNull);
      await sync([
        ...extended,
        messages.last.copyWith(id: 'new-durable-message'),
      ]);
      expect(bridge.replacement, (start: 25, count: 41, preserve: true));
    },
  );
}

class _RecordingBridge implements ChatBridgeController {
  ({int start, int count})? prepend;
  ({int start, int count, bool preserve})? replacement;

  @override
  Future<void> prependMessages(
    List<ChatMessage> messages, {
    int visibleStartIndex = 0,
  }) async {
    prepend = (start: visibleStartIndex, count: messages.length);
  }

  @override
  Future<void> setMessages(
    List<ChatMessage> messages, {
    int visibleStartIndex = 0,
    bool preserveScroll = false,
  }) async {
    replacement = (
      start: visibleStartIndex,
      count: messages.length,
      preserve: preserveScroll,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
