import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/database_compaction.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_ledger_migration.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_migration.dart';

void main() {
  testWidgets(
    'manifest storage alone waits for a ready chat and never blocks',
    (tester) async {
      final ready = ValueNotifier(false);
      addTearDown(ready.dispose);
      final changes = <bool>[];
      final pending = Completer<void>();
      var passes = 0;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatOpenManifestStorageRunnerProvider.overrideWithValue((pause) {
              expect(pause(), isFalse);
              expect(find.text('Open chat'), findsOneWidget);
              passes++;
              return pending.future;
            }),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: ready,
              builder: (_, value, _) => ChatOpenMigration(
                sessionId: 'chat',
                ready: value,
                migrateMessages: false,
                migrateLedger: false,
                migrateManifestStorage: true,
                onBlockingChanged: changes.add,
                child: const Scaffold(body: Text('Open chat')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(passes, 0);
      ready.value = true;
      await tester.pumpAndSettle();
      expect(passes, 1);
      expect(changes, isEmpty);
      expect(find.byKey(const ValueKey('migration-progress')), findsNothing);
      pending.complete();
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'paused manifest storage resumes without rerunning chat migration',
    (tester) async {
      final ready = ValueNotifier(true);
      addTearDown(ready.dispose);
      final pending = Completer<void>();
      final pauses = <bool Function()>[];
      var migrations = 0;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatOpenMigrationRunnerProvider.overrideWithValue((_, _, _) async {
              migrations++;
              return ChatMessageMigrationStatus.rows;
            }),
            chatOpenManifestStorageRunnerProvider.overrideWithValue((
              pause,
            ) async {
              pauses.add(pause);
              if (pauses.length == 1) await pending.future;
            }),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: ready,
              builder: (_, value, _) => ChatOpenMigration(
                sessionId: 'chat',
                ready: value,
                migrateMessages: true,
                migrateLedger: false,
                migrateManifestStorage: true,
                child: const Scaffold(body: Text('Open chat')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(pauses.single(), isFalse);

      // A reply can finish before the old pass yields its current batch. The
      // old callback must remain paused, and there must not be two passes.
      ready.value = false;
      await tester.pumpAndSettle();
      expect(pauses.single(), isTrue);
      ready.value = true;
      await tester.pumpAndSettle();
      expect(pauses.single(), isTrue);
      pending.complete();
      await tester.pumpAndSettle();
      expect(pauses, hasLength(2));
      expect(pauses.last(), isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(pauses, hasLength(2));
      expect(migrations, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('migrated chat stays unblocked on open and across replies', (
    tester,
  ) async {
    final ready = ValueNotifier(true);
    addTearDown(ready.dispose);
    final checked = Completer<ChatMessageMigrationStatus>();
    var checks = 0;
    var ledgerChecks = 0;
    var compactions = 0;
    final changes = <bool>[];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatOpenManifestStorageRunnerProvider.overrideWithValue((_) async {}),
          chatOpenCompactionRunnerProvider.overrideWithValue((pause, _) async {
            compactions++;
            expect(pause(), isFalse);
            return DatabaseCompactionStatus.belowThreshold;
          }),
          chatOpenMigrationRunnerProvider.overrideWithValue((_, _, _) {
            checks++;
            return checked.future;
          }),
          chatOpenLedgerMigrationRunnerProvider.overrideWithValue((
            id,
            _,
            _,
          ) async {
            ledgerChecks++;
            // The default: one attempt for the selected chat, then done.
            return ChatOpenLedgerMigrationStatus.skipped;
          }),
        ],
        child: MaterialApp(
          home: ValueListenableBuilder(
            valueListenable: ready,
            builder: (_, value, _) => ChatOpenMigration(
              sessionId: 'already-migrated',
              // This test depends on the Ledger phase, not on the build flag.
              migrateLedger: true,
              ready: value,
              onBlockingChanged: changes.add,
              child: const Scaffold(body: Text('Open chat')),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(checks, 1);
    expect(ledgerChecks, 0);
    expect(changes, isEmpty);
    checked.complete(ChatMessageMigrationStatus.rows);
    await tester.pumpAndSettle();
    expect(ledgerChecks, 1);
    for (var i = 0; i < 2; i++) {
      ready.value = false;
      await tester.pumpAndSettle();
      ready.value = true;
      await tester.pumpAndSettle();
    }
    expect(checks, 1);
    expect(ledgerChecks, 1);
    expect(compactions, 1);
    expect(changes, isEmpty);
  });

  testWidgets('compaction blocks without an escape until it finishes', (
    tester,
  ) async {
    final ready = ValueNotifier(true);
    addTearDown(ready.dispose);
    final finished = Completer<DatabaseCompactionStatus>();
    final changes = <bool>[];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    Future<void> mount() => tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatOpenManifestStorageRunnerProvider.overrideWithValue((_) async {}),
          chatOpenCompactionRunnerProvider.overrideWithValue((_, start) async {
            start();
            return finished.future;
          }),
          chatOpenMigrationRunnerProvider.overrideWithValue(
            (_, _, _) async => ChatMessageMigrationStatus.rows,
          ),
          chatOpenLedgerMigrationRunnerProvider.overrideWithValue(
            (_, _, _) async => ChatOpenLedgerMigrationStatus.published,
          ),
        ],
        child: MaterialApp(
          home: ValueListenableBuilder(
            valueListenable: ready,
            builder: (_, value, _) => ChatOpenMigration(
              sessionId: 'compacted-chat',
              migrateLedger: true,
              ready: value,
              onBlockingChanged: changes.add,
              child: const Scaffold(body: Text('Open chat')),
            ),
          ),
        ),
      ),
    );
    await mount();
    await tester.pump();
    await tester.pump();
    expect(changes, [true]);
    expect(
      find.text('chat_message_migration.compacting_title'),
      findsOneWidget,
    );
    expect(find.text('chat_message_migration.compacting'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(
            find.byKey(const ValueKey('migration-progress')),
          )
          .value,
      isNull,
    );
    // VACUUM cannot be interrupted, so the dialog offers no way out.
    expect(find.byKey(const ValueKey('continue-legacy')), findsNothing);

    finished.complete(DatabaseCompactionStatus.compacted);
    await tester.pumpAndSettle();
    expect(find.text('Open chat'), findsOneWidget);
    expect(find.text('chat_message_migration.compacting'), findsNothing);
    expect(changes, [true, false]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a failing Ledger attempt neither blocks the chat nor restarts messages',
    (tester) async {
      final ready = ValueNotifier(true);
      addTearDown(ready.dispose);
      var checks = 0;
      final changes = <bool>[];
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatOpenManifestStorageRunnerProvider.overrideWithValue(
              (_) async {},
            ),
            chatOpenCompactionRunnerProvider.overrideWithValue(
              (_, _) async => DatabaseCompactionStatus.belowThreshold,
            ),
            chatOpenMigrationRunnerProvider.overrideWithValue((_, _, _) async {
              checks++;
              return ChatMessageMigrationStatus.rows;
            }),
            chatOpenLedgerMigrationRunnerProvider.overrideWithValue((
              _,
              _,
              _,
            ) async {
              throw StateError('storage is unavailable');
            }),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: ready,
              builder: (_, value, _) => ChatOpenMigration(
                sessionId: 'chat',
                ready: value,
                onBlockingChanged: changes.add,
                child: const Scaffold(body: Text('Open chat')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (var i = 0; i < 2; i++) {
        ready.value = false;
        await tester.pumpAndSettle();
        ready.value = true;
        await tester.pumpAndSettle();
      }
      expect(checks, 1);
      expect(changes, isEmpty);
      expect(find.text('Open chat'), findsOneWidget);
      expect(find.byKey(const ValueKey('continue-legacy')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Ledger tracks only the open chat and can be paused from progress',
    (tester) async {
      final session = ValueNotifier<String?>('first');
      addTearDown(session.dispose);
      final pending = Completer<void>();
      final attempts = <String>[];
      final pauses = <bool Function()>[];
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatOpenLedgerMigrationRunnerProvider.overrideWithValue((
              id,
              pause,
              progress,
            ) async {
              attempts.add(id);
              pauses.add(pause);
              progress(1, 3);
              await pending.future;
              return ChatOpenLedgerMigrationStatus.paused;
            }),
            chatOpenManifestStorageRunnerProvider.overrideWithValue(
              (_) async {},
            ),
            chatOpenCompactionRunnerProvider.overrideWithValue((_, _) async {
              // Nothing was published, so compaction must not be requested.
              throw StateError('unexpected compaction');
            }),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: session,
              builder: (_, id, _) => ChatOpenMigration(
                sessionId: id,
                migrateLedger: true,
                migrateMessages: false,
                child: const Scaffold(body: Text('Open chat')),
              ),
            ),
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(attempts, ['first']);
      expect(pauses.single(), isFalse);
      await tester.tap(find.byKey(const ValueKey('continue-legacy')));
      await tester.pump();
      expect(pauses.single(), isTrue);
      expect(find.byKey(const ValueKey('continue-legacy')), findsNothing);
      session.value = 'second';
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(attempts, ['first', 'second']);
      expect(pauses.last(), isFalse);
      pending.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('continue-legacy')), findsNothing);
    },
  );

  testWidgets(
    'only rendered chat starts; switching and leaving stop old work',
    (tester) async {
      final attempts = <String>[];
      final pauses = <bool Function()>[];
      final migration = Completer<ChatMessageMigrationStatus>();
      final blocking = <bool>[];
      var actions = 0;
      final session = ValueNotifier<String?>(null);
      addTearDown(session.dispose);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            chatOpenManifestStorageRunnerProvider.overrideWithValue(
              (_) async {},
            ),
            chatOpenCompactionRunnerProvider.overrideWithValue(
              (_, _) async => DatabaseCompactionStatus.belowThreshold,
            ),
            chatOpenMigrationRunnerProvider.overrideWithValue((
              id,
              pause,
              progress,
            ) {
              expect(find.text('Open chat'), findsOneWidget);
              attempts.add(id);
              pauses.add(pause);
              progress(1, 3);
              return migration.future;
            }),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: session,
              builder: (_, id, _) => ChatOpenMigration(
                sessionId: id,
                onBlockingChanged: blocking.add,
                child: Scaffold(
                  body: Column(
                    children: [
                      const Text('Open chat'),
                      TextButton(
                        key: const ValueKey('chat-action'),
                        onPressed: () => actions++,
                        child: const Text('Action'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(attempts, isEmpty);
      session.value = 'first';
      await tester.pumpAndSettle();
      expect(attempts, ['first']);
      expect(blocking.last, isTrue);
      expect(pauses.first(), isFalse);
      await tester.tap(
        find.byKey(const ValueKey('chat-action')),
        warnIfMissed: false,
      );
      expect(actions, 0);
      await tester.pump();
      expect(attempts, ['first']);
      session.value = 'second';
      await tester.pumpAndSettle();
      expect(attempts, ['first', 'second']);
      expect(pauses.first(), isTrue);
      expect(pauses.last(), isFalse);
      expect(blocking.last, isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(pauses.last(), isTrue);
      expect(blocking.last, isFalse);
      session.value = 'third';
      await tester.pumpAndSettle();
      expect(attempts, ['first', 'second']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(attempts, ['first', 'second', 'third']);
      migration.complete(ChatMessageMigrationStatus.rows);
      await tester.pumpAndSettle();
      expect(blocking.last, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(pauses.last(), isTrue);
    },
  );

  testWidgets('failed migration can unlock chat without changing storage', (
    tester,
  ) async {
    var blocking = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          chatOpenManifestStorageRunnerProvider.overrideWithValue((_) async {}),
          chatOpenCompactionRunnerProvider.overrideWithValue(
            (_, _) async => DatabaseCompactionStatus.belowThreshold,
          ),
          chatOpenMigrationRunnerProvider.overrideWithValue((
            _,
            _,
            progress,
          ) async {
            progress(0, 2);
            return ChatMessageMigrationStatus.legacy;
          }),
        ],
        child: MaterialApp(
          home: ChatOpenMigration(
            sessionId: 'legacy',
            onBlockingChanged: (value) => blocking = value,
            child: const Scaffold(body: Text('Original history')),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(blocking, isTrue);
    expect(find.byKey(const ValueKey('continue-legacy')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('continue-legacy')));
    expect(blocking, isFalse);
    expect(find.text('Original history'), findsOneWidget);
  });
}
