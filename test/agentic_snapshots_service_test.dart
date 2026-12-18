import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_snapshot_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/tracker.dart';
import 'package:glaze_flutter/core/models/tracker_snapshot.dart';
import 'package:glaze_flutter/features/chat/services/agentic_snapshots_service.dart';

final class _SnapshotReadProbe extends QueryInterceptor {
  int legacyReads = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (statement.contains('SELECT s.messages_json FROM chat_sessions s')) {
      legacyReads++;
    }
    return executor.runSelect(statement, args);
  }
}

void main() {
  late AppDatabase db;
  late TrackerSnapshotRepo snapshotRepo;
  late ChatRepo chatRepo;
  late AgenticSnapshotsService service;
  late _SnapshotReadProbe probe;

  setUp(() {
    probe = _SnapshotReadProbe();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(probe));
    snapshotRepo = TrackerSnapshotRepo(db);
    chatRepo = ChatRepo(db);
    service = AgenticSnapshotsService(snapshotRepo);
  });

  tearDown(() => db.close());

  Future<void> seedSnapshot({
    required String sessionId,
    required String messageId,
    required int createdAt,
    required List<Tracker> trackers,
    bool committed = true,
    int swipeId = 0,
    int agentSwipeId = 0,
  }) {
    return snapshotRepo.upsert(
      TrackerSnapshot(
        sessionId: sessionId,
        messageId: messageId,
        swipeId: swipeId,
        agentSwipeId: agentSwipeId,
        trackers: trackers,
        committed: committed,
        createdAt: createdAt,
      ),
    );
  }

  test('loads tentative snapshots without mutating them', () async {
    await chatRepo.put(
      const ChatSession(
        id: 'session',
        characterId: 'character',
        sessionIndex: 0,
        messages: [
          ChatMessage(id: 'first', role: 'assistant', content: 'First'),
          ChatMessage(id: 'user', role: 'user', content: 'User'),
          ChatMessage(id: 'message', role: 'assistant', content: 'Second'),
        ],
      ),
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'message',
      createdAt: 1,
      trackers: const [],
      committed: false,
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'message',
      createdAt: 2,
      trackers: const [],
      committed: false,
      agentSwipeId: 1,
    );
    final snapshots = (await service.openPager('session').next()).items;
    expect(
      snapshots
          .singleWhere((item) => item.snapshot.agentSwipeId == 0)
          .snapshot
          .committed,
      isFalse,
    );
    expect(
      snapshots
          .singleWhere((item) => item.snapshot.agentSwipeId == 1)
          .snapshot
          .committed,
      isFalse,
    );
    expect(snapshots.map((item) => item.startMessageNumber), everyElement(1));
    expect(snapshots.map((item) => item.endMessageNumber), everyElement(3));
  });

  test('sorts by chat range and keeps endpoint variants adjacent', () async {
    await chatRepo.put(
      const ChatSession(
        id: 'session',
        characterId: 'character',
        sessionIndex: 0,
        messages: [
          ChatMessage(id: 'a1', role: 'assistant', content: 'A1'),
          ChatMessage(id: 'u2', role: 'user', content: 'U2'),
          ChatMessage(id: 'a3', role: 'assistant', content: 'A3'),
          ChatMessage(id: 'u4', role: 'user', content: 'U4'),
          ChatMessage(id: 'a5', role: 'assistant', content: 'A5'),
          ChatMessage(id: 'u6', role: 'user', content: 'U6'),
          ChatMessage(id: 'a7', role: 'assistant', content: 'A7'),
        ],
      ),
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'a5',
      createdAt: 100,
      trackers: const [],
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'a7',
      createdAt: 10,
      trackers: const [],
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'a5',
      createdAt: 200,
      trackers: const [],
      agentSwipeId: 1,
      committed: false,
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'a3',
      createdAt: 300,
      trackers: const [],
    );
    await seedSnapshot(
      sessionId: 'session',
      messageId: 'deleted',
      createdAt: 400,
      trackers: const [],
    );

    final snapshots = (await service.openPager('session').next()).items;

    expect(snapshots.map((item) => item.snapshot.messageId), [
      'a7',
      'a5',
      'a5',
      'a3',
      'deleted',
    ]);
    expect(
      snapshots
          .where((item) => item.snapshot.messageId == 'a5')
          .map((item) => item.snapshot.createdAt),
      [200, 100],
    );
  });

  for (final rowBacked in [false, true]) {
    test('pages and classifies anchors (rows: $rowBacked)', () async {
      const id = 'paging';
      final messages = [
        for (var i = 1; i <= 26; i++)
          ChatMessage(id: 'm$i', role: 'assistant', content: 'test'),
        const ChatMessage(id: 'dup', role: 'assistant', content: 'first'),
        const ChatMessage(id: '', role: 'user', content: 'empty'),
        const ChatMessage(id: 'dup', role: 'assistant', content: 'second'),
      ];
      final session = ChatSession(
        id: id,
        characterId: 'character',
        sessionIndex: 0,
        messages: messages,
      );
      await chatRepo.put(session);
      final migration = ChatMessageMigrationRepo(db);
      expect(await migration.status(id), ChatMessageMigrationStatus.legacy);
      if (rowBacked) {
        await migration.migrate(
          id,
          freeBytes: () async => 1 << 30,
          shouldPause: () => false,
          onProgress: (_, _) {},
        );
        expect(await migration.status(id), ChatMessageMigrationStatus.rows);
      }
      Future<void> add(String id, {int swipe = 0, int agent = 0}) =>
          seedSnapshot(
            sessionId: session.id,
            messageId: id,
            createdAt: 1,
            trackers: const [],
            swipeId: swipe,
            agentSwipeId: agent,
          );
      for (var i = 1; i <= 26; i++) {
        await add('m$i');
      }
      await add('dup');
      await add('missing');
      await add('');
      // Count reads by the pager, not by the migration that prepared the DB.
      probe.legacyReads = 0;
      final pager = service.openPager(id);
      final first = await pager.next();
      expect(first.items.length, 10);
      expect(first.items.first.endMessageNumber, 26);
      expect(first.items.last.endMessageNumber, 17);
      expect(first.remaining, 19);
      await add('m26', swipe: 1);
      final second = await pager.next();
      expect(second.restarted, isFalse);
      expect(second.items.first.endMessageNumber, 16);
      expect(second.items.length, 19);
      expect(probe.legacyReads, rowBacked ? 0 : 1);
      expect(second.remaining, 0);
      expect(second.items.last.anchor, SnapshotAnchorStatus.baseline);
      final byId = {
        for (final item in second.items) item.snapshot.messageId: item,
      };
      expect(
        byId['dup']!.anchor,
        rowBacked
            ? SnapshotAnchorStatus.ambiguous
            : SnapshotAnchorStatus.ambiguousLegacy,
      );
      expect(byId['dup']!.endMessageNumber, isNull);
      expect(byId['missing']!.anchor, SnapshotAnchorStatus.missing);

      final invalidated = pager.changes.first;
      await add('m26', swipe: 2);
      await invalidated;
      final refreshed = await pager.next(refresh: true, visibleCount: 29);
      expect(refreshed.restarted, isFalse);
      expect(refreshed.items.length, 29);
      expect(refreshed.items.first.snapshot.swipeId, 2);
      expect(refreshed.remaining, 2);
      expect(probe.legacyReads, rowBacked ? 0 : 1);

      await chatRepo.put(session.copyWith(messages: messages.skip(1).toList()));
      final restarted = await pager.next(refresh: true, visibleCount: 29);
      expect(restarted.restarted, isTrue);
      expect(restarted.items.length, 10);
      expect(restarted.items.first.snapshot.swipeId, 2);
      expect(restarted.items.first.endMessageNumber, 25);
      expect(restarted.remaining, 21);
      expect(probe.legacyReads, rowBacked ? 0 : 2);

      await add('m16', swipe: 1);
      await add('m16', swipe: 1, agent: 1);
      final focused = await pager.next(startAt: ('m16', 1, 0));
      final target = focused.items.first;
      expect(target.snapshot.messageId, 'm16');
      expect(target.snapshot.swipeId, 1);
      expect(target.snapshot.agentSwipeId, 0);
      expect(focused.items[1].snapshot.swipeId, 0);
      expect(focused.skippedNewer, 13);
      final older = await pager.next();
      expect(
        older.items.first.endMessageNumber,
        lessThan(focused.items.last.endMessageNumber!),
      );
      expect(older.items, hasLength(focused.remaining));

      for (final unavailable in ['missing', 'dup']) {
        final fallback = await pager.next(startAt: (unavailable, 0, 0));
        expect(fallback.items.first.snapshot.messageId, 'm26');
        expect(fallback.skippedNewer, 0);
      }
    });
  }
}
