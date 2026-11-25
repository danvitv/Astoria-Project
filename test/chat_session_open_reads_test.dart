import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/llm/studio/studio_writer_checkpoint.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/state/active_regex_provider.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/chat/chat_screen.dart';
import 'package:glaze_flutter/features/chat/chat_session_service.dart';
import 'package:glaze_flutter/features/chat/chat_provider.dart';
import 'package:glaze_flutter/features/chat/widgets/chat_opening_preview.dart';

final _serviceProvider = Provider(ChatSessionService.new);

class _RecordingChatRepo extends ChatRepo {
  _RecordingChatRepo(super.db);

  final hydratedIds = <String>[];
  Completer<void>? holdHydration;

  @override
  Future<ChatSession?> getById(String sessionId) {
    hydratedIds.add(sessionId);
    return super.getById(sessionId);
  }

  @override
  Future<T> readSessionSelection<T>(
    Future<T> Function(Future<ChatSession?> Function(String) hydrate) select,
  ) => super.readSessionSelection(
    (hydrate) => select((id) async {
      hydratedIds.add(id);
      if (holdHydration case final hold?) await hold.future;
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

ChatSession _longSession({String prefix = 'original'}) => ChatSession(
  id: 'card_2',
  characterId: 'card',
  sessionIndex: 2,
  messages: List.generate(
    43,
    (index) => ChatMessage(
      id: 'm$index',
      role: 'assistant',
      content: '$prefix $index',
    ),
  ),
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
        displayRegexesProvider.overrideWith((_) => const []),
        chatPagedOpeningEnabledProvider.overrideWithValue(true),
      ],
    );
    ChatSessionService.clearCache();
    ChatScreen.debugCanonicalOpeningTarget = null;
    addTearDown(() async {
      ChatScreen.debugCanonicalOpeningTarget = null;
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

  const request = (charId: 'card', sessionIndex: null as int?);

  test(
    'only the exact row-backed requested session can provide a preview',
    () async {
      await repo.insertIfAbsent(
        _longSession().copyWith(id: 'card_1', sessionIndex: 1),
      );
      await repo.put(_longSession()); // Imported/legacy storage.

      expect(await service.readOpeningPage(request), isNull);
      final explicit = await service.readOpeningPage((
        charId: 'card',
        sessionIndex: 1,
      ));
      expect(explicit?.sessionIndex, 1);
      expect(explicit?.totalCount, 43);
      expect(repo.hydratedIds, isEmpty);
      final character = await container
          .read(characterRepoProvider)
          .getById('card');
      expect(character?.currentSessionIndex, 2);
    },
  );

  test(
    'opening and older pages never hydrate the canonical transcript',
    () async {
      final source = _longSession();
      final messages = [...source.messages];
      messages[24] = messages[24].copyWith(isHidden: true);
      messages[25] = messages[25].copyWith(
        content: '<think>secret</think>visible',
      );
      messages[26] = messages[26].copyWith(content: '<script>omitted</script>');
      messages[27] = messages[27].copyWith(
        content: '[IMG:RESULT:/private.png|test]',
      );
      messages[28] = messages[28].copyWith(isTyping: true);
      messages[29] = messages[29].copyWith(isError: true);
      messages[22] = messages[22].copyWith(content: '![cover](/private.png)');
      expect(
        await repo.insertIfAbsent(source.copyWith(messages: messages)),
        isTrue,
      );

      final tail = (await service.readOpeningPage(request))!;
      expect(tail.totalCount, 43);
      expect(tail.startIndex, 23);
      expect(tail.messages.length, 20);
      expect(tail.messages.take(7).map((m) => m.text), [
        'original 23',
        null,
        'visible',
        null,
        null,
        null,
        null,
      ]);

      final older = (await service.readOlderOpeningPage(tail))!;
      expect(older.startIndex, 3);
      expect(older.messages.first.text, 'original 3');
      expect(older.messages.last.text, isNull);
      final first = (await service.readOlderOpeningPage(older))!;
      expect(first.startIndex, 0);
      expect(first.messages.map((m) => m.text), [
        'original 0',
        'original 1',
        'original 2',
      ]);
      expect(first.hasOlder, isFalse);
      expect(repo.hydratedIds, isEmpty);

      final full = await service.findExistingSession('card');
      expect(full?.messages, messages);
    },
  );

  test('same-count edits retire the previous preview cursor', () async {
    final session = _longSession();
    expect(await repo.insertIfAbsent(session), isTrue);
    final tail = (await service.readOpeningPage(request))!;
    await repo.put(
      session.copyWith(
        messages: [
          session.messages.first.copyWith(content: 'edited'),
          ...session.messages.skip(1),
        ],
      ),
    );
    expect(await service.readOlderOpeningPage(tail), isNull);
    expect(repo.hydratedIds, isEmpty);
  });

  test('a rich older row hides only its own text, without hydrating', () async {
    final source = _longSession();
    final messages = [...source.messages];
    messages[22] = messages[22].copyWith(content: '![cover](/private.png)');
    await repo.insertIfAbsent(source.copyWith(messages: messages));

    final tail = (await service.readOpeningPage(request))!;
    expect(tail.plainMessages.last.text, 'original 42');
    final older = (await service.readOlderOpeningPage(tail))!;
    final texts = older.plainMessages.map((message) => message.text).toList();
    expect(texts.where((text) => text == null), hasLength(1));
    expect(texts.where((text) => text != null), isNotEmpty);
    expect(repo.hydratedIds, isEmpty);
  });

  testWidgets(
    'a formatted row shows a placeholder instead of hiding the page',
    (tester) async {
      final source = _longSession();
      final messages = [...source.messages];
      final last = messages.length - 1;
      messages[last - 1] = messages[last - 1].copyWith(
        content: '<details>private</details>',
      );
      messages[last] = messages[last].copyWith(
        content: '*smiles softly* Well!',
      );
      await tester.runAsync(
        () => repo.insertIfAbsent(source.copyWith(messages: messages)),
      );
      final router = GoRouter(
        initialLocation: '/chat/card',
        routes: [
          GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
          GoRoute(
            path: '/chat/:charId',
            builder: (_, state) => ChatScreen(
              charId: state.pathParameters['charId']!,
              initialSessionIndex: int.tryParse(
                state.uri.queryParameters['session'] ?? '',
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      Future<void> settleSqlite() async {
        await tester.runAsync(() => service.readOpeningPage(request));
        await tester.pump();
      }

      await settleSqlite();
      await settleSqlite();
      // Source text without user display transforms is shown unstyled; a row
      // the list must not render carries no text at all.
      expect(find.text('*smiles softly* Well!'), findsOneWidget);
      expect(find.text('chat_opening_formatted'), findsOneWidget);
      expect(find.textContaining('private'), findsNothing);
      expect(repo.hydratedIds, isEmpty);
    },
  );

  test('interrupted Writer goes directly to canonical recovery', () async {
    final source = _longSession();
    await repo.insertIfAbsent(
      source.copyWith(
        sessionVars: {StudioWriterCheckpoint.pendingSessionKey: '{}'},
      ),
    );
    expect(await service.readOpeningPage(request), isNull);
    expect(repo.hydratedIds, isEmpty);
  });

  testWidgets(
    'tapping a paged row starts one canonical read and targets that message',
    (tester) async {
      await tester.runAsync(() => repo.insertIfAbsent(_longSession()));
      final router = GoRouter(
        initialLocation: '/chat/card',
        routes: [
          GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
          GoRoute(
            path: '/chat/:charId',
            builder: (_, state) => ChatScreen(
              charId: state.pathParameters['charId']!,
              initialSessionIndex: int.tryParse(
                state.uri.queryParameters['session'] ?? '',
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      Future<void> settleSqlite() async {
        await tester.runAsync(() => service.readOpeningPage(request));
        await tester.pump();
      }

      await settleSqlite();
      await settleSqlite();
      final hold = repo.holdHydration = Completer<void>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      // The tapped row is inside the newest page; no earlier page is read.
      await tester.tap(find.text('original 40'));
      await tester.pump();
      await tester.runAsync(() async {
        for (var i = 0; i < 20 && repo.hydratedIds.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      // No database round trip here: the held selection is the test's
      // only reader until the canonical read is released below.
      await tester.pump();
      expect(container.exists(chatProvider('card')), isTrue);
      expect(repo.hydratedIds, ['card_2']);
      expect(ChatScreen.debugCanonicalOpeningTarget, 'm40');
      await tester.pumpWidget(const SizedBox.shrink());
      final canonical = await tester.runAsync(() async {
        hold.complete();
        return container.read(chatProvider('card').future);
      });
      expect(canonical?.session?.messages, _longSession().messages);
      expect(repo.hydratedIds, ['card_2']);
      expect(
        (await container.read(characterRepoProvider).getById('card'))
            ?.currentSessionIndex,
        2,
      );
    },
  );

  testWidgets(
    'ChatScreen pages from SQLite before Continue starts one canonical read',
    (tester) async {
      await tester.runAsync(() => repo.insertIfAbsent(_longSession()));
      final router = GoRouter(
        initialLocation: '/chat/card',
        routes: [
          GoRoute(path: '/', builder: (_, _) => const SizedBox.shrink()),
          GoRoute(
            path: '/chat/:charId',
            builder: (_, state) => ChatScreen(
              charId: state.pathParameters['charId']!,
              initialSessionIndex: int.tryParse(
                state.uri.queryParameters['session'] ?? '',
              ),
            ),
          ),
        ],
      );
      addTearDown(router.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );

      Future<void> settleSqlite() async {
        await tester.runAsync(() async {
          // Queue a round trip after the widget's active SQLite read.
          await service.readOpeningPage(request);
        });
        await tester.pump();
      }

      await settleSqlite();
      await settleSqlite();
      expect(find.text('original 42'), findsOneWidget);
      expect(container.exists(chatProvider('card')), isFalse);
      expect(repo.hydratedIds, isEmpty);

      final list = find.byType(ListView);
      final olderButton = find.text('catalog_load_more');
      await tester.scrollUntilVisible(
        olderButton,
        300,
        scrollable: find
            .descendant(of: list, matching: find.byType(Scrollable))
            .first,
      );
      await tester.tap(olderButton);
      await settleSqlite();
      await tester.scrollUntilVisible(
        find.text('original 20'),
        150,
        scrollable: find
            .descendant(of: list, matching: find.byType(Scrollable))
            .first,
      );
      expect(container.exists(chatProvider('card')), isFalse);
      expect(repo.hydratedIds, isEmpty);

      // An unrelated index change retires the preview without opening the
      // canonical owner or restoring the old session preference.
      final chars = container.read(characterRepoProvider);
      await tester.runAsync(() async {
        await chars.put(
          const Character(id: 'card', name: 'Card', currentSessionIndex: 1),
        );
      });
      await settleSqlite();
      expect(find.text('btn_reload'), findsOneWidget);
      expect(find.text('original 20'), findsNothing);
      expect(container.exists(chatProvider('card')), isFalse);
      expect(repo.hydratedIds, isEmpty);
      await tester.runAsync(() async {
        expect((await chars.getById('card'))?.currentSessionIndex, 1);
        await chars.put(
          const Character(id: 'card', name: 'Card', currentSessionIndex: 2),
        );
      });
      await tester.tap(find.text('btn_reload'));
      for (
        var i = 0;
        i < 8 && find.text('original 42').evaluate().isEmpty;
        i++
      ) {
        await tester.pump();
        await settleSqlite();
      }
      expect(find.text('original 42'), findsOneWidget);

      final hold = repo.holdHydration = Completer<void>();
      addTearDown(() {
        if (!hold.isCompleted) hold.complete();
      });
      expect(ChatScreen.debugCanonicalOpeningTarget, isNull);
      await tester.tap(find.text('chat_message_migration.ledger_continue'));
      await tester.pump();
      await tester.runAsync(() async {
        // Wait for the real owner's selection, without mounting the platform view.
        for (var i = 0; i < 20 && repo.hydratedIds.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      });
      expect(container.exists(chatProvider('card')), isTrue);
      expect(repo.hydratedIds, ['card_2']);
      expect(container.read(chatProvider('card')).value?.session, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      final canonical = await tester.runAsync(() async {
        hold.complete();
        return container.read(chatProvider('card').future);
      });
      expect(canonical?.session?.messages, _longSession().messages);
      expect(repo.hydratedIds, ['card_2']);
    },
  );

  test(
    'a deleted and recreated session cannot reuse an old preview cursor',
    () async {
      expect(await repo.insertIfAbsent(_longSession()), isTrue);
      final tail = (await service.readOpeningPage(request))!;
      await repo.delete('card_2');
      expect(
        await repo.insertIfAbsent(_longSession(prefix: 'replacement')),
        isTrue,
      );
      expect(await service.readOlderOpeningPage(tail), isNull);
      expect(repo.hydratedIds, isEmpty);
    },
  );

  testWidgets('preview has a full-chat gateway but no interactive chat owner', (
    tester,
  ) async {
    final page = await tester.runAsync(() async {
      await repo.insertIfAbsent(_longSession());
      return service.readOpeningPage(request);
    });
    var openCount = 0;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          home: Scaffold(
            body: ChatOpeningPreview(
              initialPage: page!,
              onOpen: () => openCount++,
              onRefresh: () {},
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      // Queue a DB round trip behind the initial preview validation.
      await service.isOpeningPageCurrent(page);
    });
    await tester.pump();
    expect(find.text('original 42'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(container.exists(chatProvider('card')), isFalse);
    expect(repo.hydratedIds, isEmpty);

    await tester.tap(find.byType(FilledButton));
    expect(openCount, 1);
    final hidden = await tester.runAsync(
      () => repo.mutateMessage(
        sessionId: _longSession().id,
        messageId: _longSession().messages.last.id,
        updatedAt: 2,
        mutate: (message) => message.copyWith(isHidden: true),
      ),
    );
    expect(hidden?.messages.last.isHidden, isTrue);
    await tester.pump();
    expect(find.text('original 42'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
