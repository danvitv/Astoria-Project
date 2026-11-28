import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_snapshot_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/tracker_snapshot.dart';
import 'package:glaze_flutter/features/chat/services/agentic_snapshots_service.dart';
import 'package:glaze_flutter/features/chat/widgets/agentic_operations_log_dialog.dart';
import 'package:glaze_flutter/features/chat/widgets/agentic_snapshots_tab.dart';

void main() {
  testWidgets('snapshots refresh when active and catch up when reopened', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    const id = 'chat';
    final repo = TrackerSnapshotRepo(db);
    Future<void> add(int swipe) => repo.upsert(
      TrackerSnapshot(
        sessionId: id,
        messageId: 'message',
        swipeId: swipe,
        agentSwipeId: 0,
        trackers: const [],
        committed: true,
        createdAt: swipe,
      ),
    );

    await tester.runAsync(() async {
      await ChatRepo(db).insertIfAbsent(
        const ChatSession(
          id: id,
          characterId: 'character',
          sessionIndex: 0,
          messages: [
            ChatMessage(id: 'message', role: 'assistant', content: 'Example'),
          ],
        ),
      );
      await add(1);
    });

    final active = ValueNotifier(true);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          agenticSnapshotsServiceProvider.overrideWithValue(
            AgenticSnapshotsService(repo),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: AgenticSessionScope(
              sessionId: id,
              child: ValueListenableBuilder(
                valueListenable: active,
                builder: (_, active, _) => AgenticSnapshotsTab(active: active),
              ),
            ),
          ),
        ),
      ),
    );

    Finder row(int swipe) => find.byKey(ValueKey(('message', swipe, 0)));
    await tester.pumpAndSettle();
    expect(row(1), findsOneWidget);

    await add(2);
    await tester.pumpAndSettle();
    expect(row(2), findsOneWidget);

    active.value = false;
    await tester.pump();
    await add(3);
    await tester.pumpAndSettle();
    expect(row(3), findsNothing);

    active.value = true;
    await tester.pumpAndSettle();
    expect(row(3), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
