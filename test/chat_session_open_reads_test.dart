import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/navigation/chat_session_location.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/chat/chat_session_service.dart';

final _serviceProvider = Provider(ChatSessionService.new);

class _RecordingChatRepo extends ChatRepo {
  _RecordingChatRepo(super.db);

  final hydratedIds = <String>[];

  @override
  Future<ChatSession?> getById(String sessionId) {
    hydratedIds.add(sessionId);
    return super.getById(sessionId);
  }

  @override
  Future<T> readSessionSelection<T>(
    Future<T> Function(Future<ChatSession?> Function(String) hydrate) select,
  ) => super.readSessionSelection(
    (hydrate) => select((id) {
      hydratedIds.add(id);
      return hydrate(id);
    }),
  );

  @override
  Future<List<ChatSession>> getByCharacterId(String charId) =>
      throw StateError('Opening a session must not hydrate all chats');
}

ChatSession _session(
  int index, {
  String? id,
  String charId = 'card',
  int updatedAt = 0,
  int lastTimestamp = 2,
  Map<String, String> sessionVars = const {},
}) => ChatSession(
  id: id ?? '${charId}_$index',
  characterId: charId,
  sessionIndex: index,
  updatedAt: updatedAt,
  sessionVars: sessionVars,
  messages: [
    const ChatMessage(
      id: 'first',
      role: 'user',
      content: 'Hello',
      timestamp: 1,
    ),
    ChatMessage(
      id: 'last',
      role: 'assistant',
      content: 'Welcome back',
      timestamp: lastTimestamp,
    ),
  ],
);

void main() {
  late _RecordingChatRepo repo;
  late ProviderContainer container;
  late ChatSessionService service;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = _RecordingChatRepo(db);
    container = ProviderContainer(
      overrides: [
        appDbProvider.overrideWithValue(db),
        chatRepoProvider.overrideWithValue(repo),
      ],
    );
    ChatSessionService.clearCache();
    addTearDown(() async {
      container.dispose();
      ChatSessionService.clearCache();
      await db.close();
    });
    service = container.read(_serviceProvider);
    final chars = container.read(characterRepoProvider);
    await chars.put(
      const Character(id: 'card', name: 'Card', currentSessionIndex: 2),
    );
    await chars.put(const Character(id: 'other', name: 'Other'));
  });

  test(
    'opening repairs the index by hydrating only the newest survivor',
    () async {
      await repo.put(_session(0, updatedAt: 4));
      await repo.put(_session(1, sessionVars: const {'branchedAt': '5000'}));
      await repo.put(_session(3, lastTimestamp: 4500));
      await repo.put(_session(2, id: 'card_2', charId: 'other'));

      final opened = await service.findExistingSession('card');

      expect(opened?.id, 'card_1');
      expect(opened?.messages.map((m) => m.id), ['first', 'last']);
      expect(repo.hydratedIds, ['card_1']);
      final character = await container
          .read(characterRepoProvider)
          .getById('card');
      expect(character?.currentSessionIndex, 1);
    },
  );

  test(
    'switching opens a rebound id without loading siblings or the old owner',
    () async {
      await repo.put(_session(0));
      await repo.put(_session(1, id: 'rebound_1'));
      await repo.put(_session(2));
      await repo.put(_session(1, id: 'card_1', charId: 'other'));

      final rebound = await service.switchToSession('card', 1);
      expect(rebound.id, 'rebound_1');
      expect(rebound.messages.map((m) => m.id), ['first', 'last']);
      expect(repo.hydratedIds, ['rebound_1']);

      final direct = await service.switchToSession('card', 0);
      expect(direct.id, 'card_0');
      expect(repo.hydratedIds, ['rebound_1', 'card_0']);
    },
  );

  test(
    'exact history routes and remembered selection survive duplicate indexes',
    () async {
      const first = 'fork-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      const second = 'fork-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      await repo.put(_session(2, id: first, updatedAt: 3));
      await repo.put(_session(2, id: second, updatedAt: 4));
      await repo.put(_session(2, updatedAt: 1));

      final link = Uri.parse(chatSessionLocation('card', first, 2));
      expect(link.path, '/chat/card');
      expect(link.queryParameters['session'], '2');
      final opened = await service.switchToSession(
        'card',
        2,
        sessionId: link.queryParameters['sessionId'],
      );
      expect(opened.id, first);
      expect(repo.hydratedIds, [first]);

      ChatSessionService.clearCache(charId: 'card');
      expect((await service.findExistingSession('card'))?.id, first);
      await expectLater(service.switchToSession('card', 2), throwsStateError);
      await expectLater(
        service.switchToSession('other', 2, sessionId: second),
        throwsStateError,
      );
      expect(
        (await service.switchToSession('card', 2, sessionId: second)).id,
        second,
      );
      expect((await service.findExistingSession('card'))?.id, second);
      expect(repo.hydratedIds, [first, first, second, second]);
    },
  );
}
