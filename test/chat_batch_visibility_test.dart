import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/chat/chat_state.dart';
import 'package:glaze_flutter/features/chat/controllers/chat_message_selection_controller.dart';

import 'helpers/chat_source_mutation_fixture.dart';

const _session = ChatSession(
  id: 'game',
  characterId: 'character',
  sessionIndex: 0,
  updatedAt: 12,
  messages: [
    ChatMessage(id: 'a', role: 'user', content: 'A'),
    ChatMessage(id: 'b', role: 'assistant', content: 'B', isHidden: true),
    ChatMessage(id: 'c', role: 'user', content: 'C'),
    ChatMessage(id: 'd', role: 'assistant', content: 'D'),
  ],
);

List<bool> _visibility(ChatSession session) => [
  for (final message in session.messages) message.isHidden,
];

Future<void> _seedRowBacked(GameSourceFixture fixture) async {
  expect(
    await fixture.container.read(chatRepoProvider).insertIfAbsent(_session),
    isTrue,
  );
  fixture.harness.state = const ChatState(session: _session);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'toolbar sets a mixed selection in one optimistic row-backed action',
    () async {
      final f = await GameSourceFixture.create();
      final gate = Completer<void>();
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await f.harness.queue.settle();
        await f.close();
      });
      await _seedRowBacked(f);
      final repo = f.container.read(chatRepoProvider);
      final storage = ChatMessageStorageRepo(f.db);
      final before = (await storage.stateFor(_session.id))!;
      final blocker = f.harness.queue.run(() => gate.future);
      final selection = ChatMessageSelectionController()
        ..updateSelection(['a', 'b', 'd']);
      var actions = 0;
      Future<void> setHidden(Set<String> ids, {required bool hidden}) {
        actions++;
        expect(selection.isSelectionMode, isFalse);
        expect(ids, {'a', 'b', 'd'});
        return f.harness.ops.setMessagesHidden(
          _session.id,
          ids,
          hidden: hidden,
        );
      }

      expect(selection.allSelectedHidden(_session.messages), isFalse);
      final pending = selection.hideSelected(_session.messages, setHidden);
      expect(actions, 1);
      expect(_visibility(f.harness.state.session!), [true, true, false, true]);
      expect(f.pending('d'), isTrue);
      expect(f.pending('c'), isFalse);
      expect(_visibility((await repo.getById(_session.id))!), [
        false,
        true,
        false,
        false,
      ]);

      gate.complete();
      await blocker;
      await pending;
      final hidden = (await repo.getById(_session.id))!;
      expect(_visibility(hidden), [true, true, false, true]);
      expect(
        (await storage.stateFor(_session.id))!.revision,
        before.revision + 1,
      );
      expect(f.pending('d'), isFalse);

      selection.updateSelection(['a', 'b', 'd']);
      expect(selection.allSelectedHidden(hidden.messages), isTrue);
      await selection.hideSelected(hidden.messages, setHidden);
      expect(actions, 2);
      expect(_visibility((await repo.getById(_session.id))!), [
        false,
        false,
        false,
        false,
      ]);
      expect(
        (await storage.stateFor(_session.id))!.revision,
        before.revision + 2,
      );
    },
  );

  test(
    'a queued action applies by ID to the latest rows and skips durable no-ops',
    () async {
      final f = await GameSourceFixture.create();
      addTearDown(f.close);
      await _seedRowBacked(f);
      final repo = f.container.read(chatRepoProvider);
      final storage = ChatMessageStorageRepo(f.db);
      final priorWrite = f.harness.queue.run(
        () => repo.mutateMessages(
          sessionId: _session.id,
          updatedAt: 20,
          mutate: (messages) => [
            messages[2].copyWith(content: 'edited'),
            messages[0].copyWith(isHidden: true),
            messages[1],
            messages[3],
          ],
        ),
      );
      final pending = f.harness.ops.setMessagesHidden(_session.id, {
        'a',
        'missing',
      }, hidden: true);
      final updated = (await priorWrite)!;
      final revision = (await storage.stateFor(_session.id))!.revision;
      await pending;
      final durable = (await repo.getById(_session.id))!;
      expect(durable.messages.map((m) => m.id), ['c', 'a', 'b', 'd']);
      expect(durable.messages.first.content, 'edited');
      expect(_visibility(durable), [false, true, true, false]);
      expect(durable.updatedAt, updated.updatedAt);
      expect((await storage.stateFor(_session.id))!.revision, revision);
      expect(f.harness.state.messages.first.content, 'edited');

      await f.harness.ops.setMessagesHidden(_session.id, {'c'}, hidden: true);
      final reordered = (await repo.getById(_session.id))!;
      expect(_visibility(reordered), [true, true, true, false]);

      f.events.clear();
      await f.harness.ops.setMessagesHidden(_session.id, {
        'a',
        'missing',
      }, hidden: true);
      await f.harness.ops.setMessagesHidden('other', {'d'}, hidden: true);
      expect(f.events, isEmpty);
    },
  );

  test('a failing row update rolls back the whole optimistic action', () async {
    final f = await GameSourceFixture.create();
    addTearDown(f.close);
    await _seedRowBacked(f);
    final repo = f.container.read(chatRepoProvider);
    final storage = ChatMessageStorageRepo(f.db);
    final before = (await storage.stateFor(_session.id))!;
    await f.db.customStatement('''
      CREATE TRIGGER reject_visibility_update
      BEFORE UPDATE ON chat_message_rows WHEN OLD.message_id = 'd'
      BEGIN SELECT RAISE(ABORT, 'fixture write failure'); END
    ''');

    final pending = f.harness.ops.setMessagesHidden(_session.id, {
      'a',
      'd',
    }, hidden: true);
    expect(_visibility(f.harness.state.session!), [true, true, false, true]);
    await pending;
    expect(_visibility(f.harness.state.session!), _visibility(_session));
    expect(
      _visibility((await repo.getById(_session.id))!),
      _visibility(_session),
    );
    expect((await storage.stateFor(_session.id))!.revision, before.revision);
    expect(f.pending('a'), isFalse);
  });
}
