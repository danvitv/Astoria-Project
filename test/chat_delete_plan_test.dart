import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_checkpoint_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/features/chat/chat_message_service.dart';

final _messageServiceProvider = Provider(ChatMessageService.new);

ChatSession _session(int messageCount) => ChatSession(
  id: 's1',
  characterId: 'c1',
  sessionIndex: 0,
  messages: [
    for (var i = 0; i < messageCount; i++)
      ChatMessage(
        id: 'm$i',
        role: i.isEven ? 'user' : 'assistant',
        content: 'message $i',
      ),
  ],
);

void main() {
  test('plans a suffix with invalid indices and an empty message ID', () {
    final seed = _session(4);
    final session = seed.copyWith(
      sessionVars: {ChatSessionX.deletedMessagesVarKey: '3'},
      messages: [
        ...seed.messages.take(3),
        seed.messages.last.copyWith(id: ''),
      ],
    );

    final plan = MessageDeletionPlan.forSelection(session, {
      3,
      -1,
      2,
      9,
    }, timestamp: () => 42)!;

    expect(plan.session.messages, seed.messages.take(2).toList());
    expect(plan.session.updatedAt, 42);
    expect(plan.session.deletedMessageCount, 5);
    expect(plan.deletedIndices, {2, 3});
    expect(plan.deletedMessageIds, {'m2'});
    expect(plan.invalidatedMessageIds, {'m2'});
  });

  test('planDeleteMessages shortens the session without a write', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    final session = _session(5);
    await container.read(chatRepoProvider).put(session);

    final plan = container.read(_messageServiceProvider).planDeleteMessages(
      session,
      {3, 4},
    );

    expect(plan, isNotNull);
    expect(plan!.session.messages.map((m) => m.id), ['m0', 'm1', 'm2']);
    expect(plan.session.deletedMessageCount, 2);
    expect(plan.deletedIndices, unorderedEquals([3, 4]));
    expect(plan.earliestDeletedIndex, 3);
    // Everything from the earliest deletion on is causally invalidated.
    expect(plan.invalidatedMessageIds, unorderedEquals(['m3', 'm4']));

    // Planning is pure: the row on disk is untouched until the commit runs.
    final persisted = await container.read(chatRepoProvider).getById('s1');
    expect(persisted?.messages.map((m) => m.id), [
      'm0',
      'm1',
      'm2',
      'm3',
      'm4',
    ]);
  });

  test('planDeleteMessages returns null when nothing is in range', () {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    final service = container.read(_messageServiceProvider);
    expect(service.planDeleteMessages(_session(3), const <int>{}), isNull);
    expect(service.planDeleteMessages(_session(3), const {7, -1}), isNull);
  });

  test('commitDeleteMessages persists exactly the planned session', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    final session = _session(5);
    await container.read(chatRepoProvider).put(session);

    final service = container.read(_messageServiceProvider);
    final plan = service.planDeleteMessages(session, {3, 4})!;
    final committed = await service.commitDeleteMessages(session, plan);

    // `commitDeleteMessages` ends in a re-read of the row it just wrote
    // (#376), so what comes back is the durable session rather than the
    // planned instance. The contract this guards is that the two carry the
    // same list — the optimistic paint is exactly what got persisted.
    expect(committed.id, plan.session.id);
    expect(
      committed.messages.map((m) => m.id),
      plan.session.messages.map((m) => m.id),
    );
    final persisted = await container.read(chatRepoProvider).getById('s1');
    expect(persisted?.messages.map((m) => m.id), ['m0', 'm1', 'm2']);
    expect(persisted?.deletedMessageCount, 2);
  });

  test(
    'a reply that lands while the delete commits rejects the stale plan',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });

      final session = _session(3);
      final chatRepo = container.read(chatRepoProvider);
      await chatRepo.put(session);

      final service = container.read(_messageServiceProvider);
      final plan = service.planDeleteMessages(session, {2})!;

      // What the delete's own transaction is slow enough to race with on a long
      // chat: a reply finishing its stream, landing on the durable row through
      // the atomic append path while the plan is already in flight.
      await chatRepo.mutateMessages(
        sessionId: 's1',
        updatedAt: 2,
        mutate: (messages) => [
          ...messages,
          const ChatMessage(id: 'm-new', role: 'assistant', content: 'landed'),
        ],
      );

      await expectLater(
        service.commitDeleteMessages(session, plan),
        throwsStateError,
      );

      final persisted = await chatRepo.getById('s1');
      expect(
        persisted?.messages.map((m) => m.id),
        ['m0', 'm1', 'm2', 'm-new'],
        reason:
            'a stale suffix plan cannot delete a message ahead of a new reply',
      );
      expect(persisted?.deletedMessageCount, 0);
    },
  );

  test('a changed surviving swipe rejects the old rollback base', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    final session = _session(3);
    final chatRepo = container.read(chatRepoProvider);
    await chatRepo.put(session);
    final service = container.read(_messageServiceProvider);
    final plan = service.planDeleteMessages(session, {2})!;
    await chatRepo.mutateMessages(
      sessionId: session.id,
      updatedAt: 2,
      mutate: (messages) => [
        messages[0],
        messages[1].copyWith(swipeId: 1),
        messages[2],
      ],
    );

    await expectLater(
      service.commitDeleteMessages(session, plan),
      throwsStateError,
    );
    final persisted = await chatRepo.getById(session.id);
    expect(persisted?.messages.map((m) => m.id), ['m0', 'm1', 'm2']);
    expect(persisted?.messages[1].swipeId, 1);
    expect(persisted?.deletedMessageCount, 0);
  });

  test(
    'row-backed chat rejects a stale suffix and accepts a fresh plan',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });

      final session = _session(3);
      final repo = container.read(chatRepoProvider);
      expect(await repo.insertIfAbsent(session), isTrue);
      final service = container.read(_messageServiceProvider);
      final stalePlan = service.planDeleteMessages(session, {2})!;
      final current = (await repo.mutateMessages(
        sessionId: session.id,
        updatedAt: 2,
        mutate: (messages) => [
          ...messages,
          const ChatMessage(id: 'reply', role: 'assistant', content: 'Landed'),
        ],
      ))!;

      await expectLater(
        service.commitDeleteMessages(session, stalePlan),
        throwsStateError,
      );
      expect(await repo.getById(session.id), current);

      final freshPlan = service.planDeleteMessages(current, {2, 3})!;
      final committed = await service.commitDeleteMessages(current, freshPlan);
      expect(committed.messages.map((message) => message.id), ['m0', 'm1']);
      expect(committed.deletedMessageCount, 2);
      expect(await repo.getById(session.id), committed);
    },
  );

  test(
    'a concurrent prefix edit is retained in the committed result',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });

      final session = _session(3);
      final chatRepo = container.read(chatRepoProvider);
      await chatRepo.put(session);
      final service = container.read(_messageServiceProvider);
      final plan = service.planDeleteMessages(session, {2})!;
      await chatRepo.mutateMessages(
        sessionId: session.id,
        updatedAt: 2,
        mutate: (messages) => [
          messages[0].copyWith(content: 'updated prefix'),
          ...messages.skip(1),
        ],
      );

      final committed = await service.commitDeleteMessages(session, plan);
      expect(committed.messages.map((m) => m.content), [
        'updated prefix',
        'message 1',
      ]);
      expect(committed.deletedMessageCount, 1);
    },
  );

  test('a message with no id is still deleted', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    addTearDown(() async {
      container.dispose();
      await db.close();
    });

    // Written before messages carried ids. Deleting by id cannot address it,
    // so the commit trims the validated durable suffix by position.
    const session = ChatSession(
      id: 's1',
      characterId: 'c1',
      sessionIndex: 0,
      messages: [
        ChatMessage(id: 'm0', role: 'user', content: 'first'),
        ChatMessage(id: 'm1', role: 'user', content: 'second'),
        ChatMessage(id: '', role: 'assistant', content: 'legacy'),
      ],
    );
    await container.read(chatRepoProvider).put(session);

    final service = container.read(_messageServiceProvider);
    final plan = service.planDeleteMessages(session, {2})!;
    await service.commitDeleteMessages(session, plan);

    final persisted = await container.read(chatRepoProvider).getById('s1');
    expect(persisted?.messages.map((m) => m.content), ['first', 'second']);
  });

  test(
    'tail deletion preserves completed reconciliation range and checkpoint',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(() async {
        container.dispose();
        await db.close();
      });

      final session = _session(6);
      await container.read(chatRepoProvider).put(session);
      await _seedReconciliation(container, session);

      final service = container.read(_messageServiceProvider);
      final plan = service.planDeleteMessages(session, {4, 5})!;
      await service.commitDeleteMessages(session, plan);

      expect(
        await container
            .read(ledgerReconciliationCheckpointRepoProvider)
            .get(session.id),
        isNotNull,
      );
      expect(
        (await container
                .read(ledgerReconciliationRunRepoProvider)
                .getHead(session.id))
            ?.id,
        'run-1',
      );
      expect(
        (await db.select(db.cardEvolutionCollectorRuns).get()).map(
          (row) => row.id,
        ),
        ['collector-1'],
      );
    },
  );

  for (final testCase in const [
    (name: 'inside', deletedIndex: 2),
    (name: 'before', deletedIndex: 0),
  ]) {
    test(
      '${testCase.name} range deletion invalidates reconciliation and checkpoint',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final container = ProviderContainer(
          overrides: [appDbProvider.overrideWithValue(db)],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
        });

        final session = _session(6);
        await container.read(chatRepoProvider).put(session);
        await _seedReconciliation(container, session);

        final service = container.read(_messageServiceProvider);
        final plan = service.planDeleteMessages(session, {
          for (var i = testCase.deletedIndex; i < session.messages.length; i++)
            i,
        })!;
        await service.commitDeleteMessages(session, plan);

        expect(
          await container
              .read(ledgerReconciliationCheckpointRepoProvider)
              .get(session.id),
          isNull,
        );
        expect(
          await container
              .read(ledgerReconciliationRunRepoProvider)
              .getHead(session.id),
          isNull,
        );
        final invalidations = await db
            .select(db.ledgerReconciliationRunInvalidations)
            .get();
        expect(invalidations.map((row) => row.runId), ['run-1']);
        expect(await db.select(db.cardEvolutionCollectorRuns).get(), isEmpty);
      },
    );
  }
}

Future<void> _seedReconciliation(
  ProviderContainer container,
  ChatSession session,
) async {
  final messages = session.messages.sublist(1, 4);
  const checkpoint = LedgerReconciliationCheckpoint(
    sessionId: 's1',
    startMessageId: 'm1',
    endMessageId: 'm3',
    endSwipeId: 0,
    endAgentSwipeId: 0,
    messageIds: ['m1', 'm2', 'm3'],
    rangeHash: 'checkpoint-hash',
  );
  await container
      .read(ledgerReconciliationCheckpointRepoProvider)
      .upsert(checkpoint);
  final run = LedgerReconciliationRun(
    id: 'run-1',
    sessionId: session.id,
    ordinal: 1,
    anchors: [
      for (final message in messages)
        ReconciliationAnchor(
          messageId: message.id,
          swipeId: message.swipeId,
          agentSwipeId: message.agentSwipeId,
          role: message.role,
          contentHash: computeHash(message.content),
        ),
    ],
    acceptedManifestRefs: const [],
    effectiveCanonStamp: 'canon',
    effectiveCanonRevision: 1,
    effectiveCanonHash: 'canon-hash',
    canonicalResult: const {'facts': <String>[]},
    predecessorChainHash: '',
    contractVersion: 1,
    opsApplied: const [],
    createdAt: 1,
  );
  final result = await container
      .read(ledgerReconciliationRunRepoProvider)
      .append(run);
  expect(result, isA<ReconciliationRunAppended>());
  final db = container.read(appDbProvider);
  await db
      .into(db.cardEvolutionCollectorRuns)
      .insert(
        CardEvolutionCollectorRunsCompanion.insert(
          id: 'collector-1',
          sessionId: session.id,
          characterId: session.characterId,
          collectorOrdinal: 1,
          reconciliationRunId: run.id,
          reconciliationRunOrdinal: run.ordinal,
          reconciliationChainHash: run.chainHash,
          rangeHash: run.rangeHash,
          inputHash: 'input-hash',
          ownerId: 'owner',
          status: 'completed',
          leaseExpiresAt: 1,
          createdAt: 1,
        ),
      );
}
