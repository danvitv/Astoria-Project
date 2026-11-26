import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/database_compaction.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/features/chat/services/all_chats_migration.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_migration.dart';
import 'package:glaze_flutter/core/navigation/router.dart'
    show rootNavigatorKey;
import 'package:shared_preferences/shared_preferences.dart';

const _ampleSpace = 1024 * 1024 * 1024;

/// The startup shape: the widget that asks is above `MaterialApp`.
class _RootHost extends ConsumerStatefulWidget {
  const _RootHost();

  @override
  ConsumerState<_RootHost> createState() => _RootHostState();
}

class _RootHostState extends ConsumerState<_RootHost> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(offerAllChatsMigration(ref, context));
    });
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    navigatorKey: rootNavigatorKey,
    home: const Scaffold(body: Text('home')),
  );
}

void main() {
  late AppDatabase db;
  late LedgerReconciliationRunRepo repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = LedgerReconciliationRunRepo(db);
  });
  tearDown(() => db.close());

  Future<void> seedChat(String sessionId, {int messages = 3}) =>
      db.customStatement(
        'INSERT INTO chat_sessions (session_id, character_id, session_index,'
        ' messages_json) VALUES (?, ?, 0, ?)',
        [
          sessionId,
          'character',
          jsonEncode([
            for (var i = 0; i < messages; i++)
              {
                'id': 'message-$i',
                'role': i.isEven ? 'user' : 'assistant',
                'content': 'text $i of $sessionId',
                if (i.isEven) 'swipes': ['text $i of $sessionId'],
                'agentSwipes': <String>[],
              },
          ]),
        ],
      );

  Future<void> seedLedger(String sessionId, {int runs = 2}) async {
    LedgerReconciliationRun? previous;
    for (var i = 0; i < runs; i++) {
      final ordinal = i + 1;
      final run = LedgerReconciliationRun(
        id: '$sessionId-run-$ordinal',
        sessionId: sessionId,
        ordinal: ordinal,
        anchors: [
          ReconciliationAnchor(
            messageId: 'message-1',
            swipeId: 0,
            agentSwipeId: 0,
            role: 'assistant',
            contentHash: computeHash('text 1 of $sessionId'),
          ),
        ],
        acceptedManifestRefs: const [],
        effectiveCanonStamp: 'stamp',
        effectiveCanonRevision: ordinal,
        effectiveCanonHash: 'canon-$ordinal',
        canonicalResult: {
          'facts': ['fact-$ordinal'],
        },
        predecessorChainHash: previous?.chainHash ?? '',
        contractVersion: 1,
        opsApplied: const [],
        createdAt: ordinal,
      );
      expect(await repo.append(run), isA<ReconciliationRunAppended>());
      await repo.recordEffect(
        runId: run.id,
        sessionId: sessionId,
        before: const ReconciliationStateSnapshot(
          ledgerJson: '[]',
          knowledgeJson: '[{"id":"existing"}]',
        ),
        after: ReconciliationStateSnapshot(
          ledgerJson: '[]',
          knowledgeJson: '[{"id":"kept","text":"${'k' * 4096}"}]'.replaceFirst(
            'kept',
            'kept-$ordinal',
          ),
        ),
        createdAt: ordinal,
      );
      previous = run;
    }
  }

  Future<int> count(String table) async =>
      (await db.customSelect('SELECT count(*) AS n FROM $table').getSingle())
          .read<int>('n');

  Future<ReconciliationStateStorageRow?> marker(String sessionId) => (db.select(
    db.reconciliationStateStorageRows,
  )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();

  group('AllChatsMigration', () {
    test('one pass moves every chat and every Ledger history', () async {
      await seedChat('alpha');
      await seedChat('beta');
      await seedLedger('alpha');
      await seedLedger('beta');
      final migration = AllChatsMigration(
        db,
        freeBytes: () async => _ampleSpace,
      );
      expect(await migration.pending(), (chats: 2, ledgers: 2));

      final phases = <AllChatsMigrationPhase>[];
      final report = await migration.run(
        shouldPause: () => false,
        migrateMessages: true,
        migrateLedger: true,
        onProgress: (progress) => phases.add(progress.phase),
      );

      expect(report, isA<AllChatsMigrationReport>());
      expect(
        (report.chats, report.ledgers, report.failures, report.paused),
        (2, 2, 0, false),
      );
      expect(report.touchedAnything, isTrue);
      expect(phases, [
        AllChatsMigrationPhase.messages,
        AllChatsMigrationPhase.messages,
        AllChatsMigrationPhase.ledger,
        AllChatsMigrationPhase.ledger,
      ]);
      expect(await migration.pending(), (chats: 0, ledgers: 0));
      expect(await count('chat_message_rows'), 6);
      for (final session in ['alpha', 'beta']) {
        final state = (await marker(session))!;
        expect((state.isPublished, state.migratedRunCount), (true, 2));
      }
    });

    test('a paused pass keeps its progress and the next one resumes', () async {
      await seedChat('alpha');
      await seedChat('beta');
      await seedLedger('alpha');
      await seedLedger('beta');
      final migration = AllChatsMigration(
        db,
        freeBytes: () async => _ampleSpace,
      );
      var pause = false;

      final paused = await migration.run(
        shouldPause: () => pause,
        migrateMessages: true,
        migrateLedger: true,
        onProgress: (progress) {
          if (progress.phase == AllChatsMigrationPhase.messages &&
              progress.done == 1) {
            pause = true;
          }
        },
      );
      expect((paused.chats, paused.ledgers, paused.paused), (1, 0, true));
      expect(await migration.pending(), (chats: 1, ledgers: 2));

      final resumed = await migration.run(
        shouldPause: () => false,
        migrateMessages: true,
        migrateLedger: true,
      );
      expect(
        (resumed.chats, resumed.ledgers, resumed.failures, resumed.paused),
        (1, 2, 0, false),
      );
      expect(await migration.pending(), (chats: 0, ledgers: 0));
    });

    test('a paused pass before the first step changes nothing', () async {
      await seedChat('alpha');
      await seedLedger('alpha');
      final report =
          await AllChatsMigration(db, freeBytes: () async => _ampleSpace).run(
            shouldPause: () => true,
            migrateMessages: true,
            migrateLedger: true,
          );
      expect((report.chats, report.ledgers, report.paused), (0, 0, true));
      expect(report.touchedAnything, isFalse);
      expect(await AllChatsMigration(db).pending(), (chats: 1, ledgers: 1));
    });

    test('a disabled phase is left alone', () async {
      await seedChat('alpha');
      await seedLedger('alpha');
      final report =
          await AllChatsMigration(db, freeBytes: () async => _ampleSpace).run(
            shouldPause: () => false,
            migrateMessages: false,
            migrateLedger: true,
          );
      expect((report.chats, report.ledgers, report.paused), (0, 1, false));
      expect(await AllChatsMigration(db).pending(), (chats: 1, ledgers: 0));
    });
  });

  group('offerAllChatsMigration', () {
    late List<bool> compactionCalls;
    late List<({bool messages, bool ledger})> runs;
    late int pendingReads;

    Future<void> mount(
      WidgetTester tester, {
      required ({int chats, int ledgers}) work,
      bool onboardingComplete = true,
      bool answered = false,
      Future<AllChatsMigrationReport> Function({
        required bool Function() shouldPause,
      })?
      runner,
    }) async {
      SharedPreferences.setMockInitialValues({
        'onboarding_complete': onboardingComplete,
        AllChatsMigration.promptKey: answered,
      });
      compactionCalls = [];
      runs = [];
      pendingReads = 0;
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            allChatsMigrationPendingProvider.overrideWithValue(() async {
              pendingReads++;
              return work;
            }),
            allChatsMigrationRunnerProvider.overrideWithValue(({
              required shouldPause,
              required migrateMessages,
              required migrateLedger,
              onProgress,
            }) async {
              expect(migrateMessages, isTrue);
              runs.add((messages: migrateMessages, ledger: migrateLedger));
              return runner != null
                  ? runner(shouldPause: shouldPause)
                  : const AllChatsMigrationReport(
                      chats: 2,
                      ledgers: 1,
                      failures: 0,
                      paused: false,
                    );
            }),
            chatOpenManifestStorageRunnerProvider.overrideWithValue((_) async {}),
            chatOpenCompactionRunnerProvider.overrideWithValue((
              shouldPause,
              onRebuildStart,
            ) async {
              // Runs between frames: record instead of asserting here.
              compactionCalls.add(!shouldPause());
              return DatabaseCompactionStatus.belowThreshold;
            }),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: Consumer(
                builder: (context, ref, _) => TextButton(
                  key: const ValueKey('start'),
                  onPressed: () => offerAllChatsMigration(ref, context),
                  child: const Text('start'),
                ),
              ),
            ),
          ),
        ),
      );
    }

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 6; i++) {
        await tester.pump();
      }
    }

    testWidgets('confirm moves every chat and asks for compaction', (
      tester,
    ) async {
      final finished = Completer<AllChatsMigrationReport>();
      await mount(
        tester,
        work: (chats: 3, ledgers: 1),
        runner: ({required shouldPause}) => finished.future,
      );
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('all-chats-migration-prompt')),
        findsOne,
      );
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AllChatsMigration.promptKey), isFalse);

      await tester.tap(
        find.byKey(const ValueKey('all-chats-migration-confirm')),
      );
      await settle(tester);
      expect(find.byKey(const ValueKey('all-chats-migration')), findsOne);
      expect(
        find.byKey(const ValueKey('all-chats-migration-progress')),
        findsOne,
      );
      expect(
        find.text('chat_message_migration.all_chats_running_title'),
        findsOne,
      );
      expect(runs, [(messages: true, ledger: true)]);
      expect(compactionCalls, isEmpty);
      // Nothing is recorded while the pass is still running.
      expect(prefs.getBool(AllChatsMigration.promptKey), isFalse);

      finished.complete(
        const AllChatsMigrationReport(
          chats: 3,
          ledgers: 1,
          failures: 0,
          paused: false,
        ),
      );
      await settle(tester);
      expect(compactionCalls, [true]);
      expect(find.byKey(const ValueKey('all-chats-migration')), findsNothing);
      expect(find.byKey(const ValueKey('start')), findsOne);
      expect(prefs.getBool(AllChatsMigration.promptKey), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('cancel keeps the migration for the moment a chat opens', (
      tester,
    ) async {
      await mount(tester, work: (chats: 3, ledgers: 1));
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      await tester.tap(
        find.byKey(const ValueKey('all-chats-migration-cancel')),
      );
      await settle(tester);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AllChatsMigration.promptKey), isTrue);
      expect(runs, isEmpty);
      expect(compactionCalls, isEmpty);
      expect(find.byKey(const ValueKey('all-chats-migration')), findsNothing);
      expect(find.byKey(const ValueKey('start')), findsOne);

      // Asked once per installation.
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      expect(
        find.byKey(const ValueKey('all-chats-migration-prompt')),
        findsNothing,
      );
      expect(pendingReads, 1);
    });

    testWidgets('dismissing the question counts as declining', (tester) async {
      await mount(tester, work: (chats: 1, ledgers: 0));
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      await tester.tapAt(const Offset(5, 5));
      await settle(tester);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AllChatsMigration.promptKey), isTrue);
      expect(runs, isEmpty);
    });

    testWidgets(
      'the question is asked from the root widget above MaterialApp',
      (tester) async {
        // Same shape as the app: GlazeApp builds MaterialApp and asks from its
        // own context, where no Navigator can be found by looking upwards.
        SharedPreferences.setMockInitialValues({'onboarding_complete': true});
        runs = [];
        compactionCalls = [];
        pendingReads = 0;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allChatsMigrationPendingProvider.overrideWithValue(() async {
                pendingReads++;
                return (chats: 1, ledgers: 0);
              }),
              allChatsMigrationRunnerProvider.overrideWithValue(
                ({
                  required shouldPause,
                  required migrateMessages,
                  required migrateLedger,
                  onProgress,
                }) async => fail('the question was not answered'),
              ),
              chatOpenManifestStorageRunnerProvider.overrideWithValue((_) async {}),
              chatOpenCompactionRunnerProvider.overrideWithValue((_, _) async {
                fail('nothing was migrated');
              }),
            ],
            child: const _RootHost(),
          ),
        );
        await settle(tester);
        expect(pendingReads, 1);
        expect(
          find.byKey(const ValueKey('all-chats-migration-prompt')),
          findsOne,
        );
        expect(tester.takeException(), isNull);

        await tester.tap(
          find.byKey(const ValueKey('all-chats-migration-cancel')),
        );
        await settle(tester);
        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getBool(AllChatsMigration.promptKey), isTrue);
        expect(find.text('home'), findsOne);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('nothing to move records the answer without a question', (
      tester,
    ) async {
      await mount(tester, work: (chats: 0, ledgers: 0));
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AllChatsMigration.promptKey), isTrue);
      expect(
        find.byKey(const ValueKey('all-chats-migration-prompt')),
        findsNothing,
      );
      expect(runs, isEmpty);
    });

    testWidgets('the welcome screens and an answered install are never asked', (
      tester,
    ) async {
      await mount(
        tester,
        work: (chats: 5, ledgers: 5),
        onboardingComplete: false,
      );
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      var prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AllChatsMigration.promptKey), isFalse);
      expect(pendingReads, 0);

      await mount(tester, work: (chats: 5, ledgers: 5), answered: true);
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      prefs = await SharedPreferences.getInstance();
      expect(pendingReads, 0);
      expect(
        find.byKey(const ValueKey('all-chats-migration-prompt')),
        findsNothing,
      );
    });

    const cutShort = AllChatsMigrationReport(
      chats: 1,
      ledgers: 0,
      failures: 0,
      paused: true,
    );
    const complete = AllChatsMigrationReport(
      chats: 3,
      ledgers: 1,
      failures: 0,
      paused: false,
    );

    /// The real chain of states: resumed -> inactive -> hidden -> paused.
    void leave() {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.hidden,
      );
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.paused,
      );
    }

    void returnToApp() {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.hidden,
      );
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.inactive,
      );
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
    }

    Future<void> confirm(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('start')));
      await settle(tester);
      await tester.tap(
        find.byKey(const ValueKey('all-chats-migration-confirm')),
      );
      await settle(tester);
    }

    testWidgets('a pass cut short waits on screen for the user to return', (
      tester,
    ) async {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      final first = Completer<AllChatsMigrationReport>();
      var passes = 0;
      await mount(
        tester,
        work: (chats: 3, ledgers: 1),
        runner: ({required shouldPause}) =>
            ++passes == 1 ? first.future : Future.value(complete),
      );
      await confirm(tester);
      expect(runs, hasLength(1));

      // The user switches to another window or the phone locks.
      leave();
      await tester.pump();
      expect(find.text('chat_message_migration.all_chats_paused'), findsOne);
      first.complete(cutShort);
      await settle(tester);
      // Nothing is published by a paused step, so no compaction is asked; the
      // screen stays and the question is not answered behind the user's back.
      expect(find.byKey(const ValueKey('all-chats-migration')), findsOne);
      expect(find.text('chat_message_migration.all_chats_paused'), findsOne);
      expect(compactionCalls, isEmpty);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getBool(AllChatsMigration.promptKey), isFalse);

      returnToApp();
      await settle(tester);
      expect(passes, 2);
      expect(compactionCalls, [true]);
      expect(find.byKey(const ValueKey('all-chats-migration')), findsNothing);
      expect(prefs.getBool(AllChatsMigration.promptKey), isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a resume during the last paused step continues at once', (
      tester,
    ) async {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      var passes = 0;
      await mount(
        tester,
        work: (chats: 3, ledgers: 1),
        runner: ({required shouldPause}) async {
          if (++passes > 1) return complete;
          // The user leaves and comes back while the current chat is still
          // being written; the runner only notices the pause when it ends.
          leave();
          returnToApp();
          expect(shouldPause(), isFalse);
          return cutShort;
        },
      );
      await confirm(tester);
      await settle(tester);
      expect(passes, 2);
      expect(compactionCalls, [true]);
      expect(find.byKey(const ValueKey('all-chats-migration')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('losing window focus does not pause the pass', (tester) async {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      await mount(
        tester,
        work: (chats: 3, ledgers: 1),
        runner: ({required shouldPause}) async {
          // A desktop window reports lost focus this way; it is not the
          // background.
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.inactive,
          );
          expect(shouldPause(), isFalse);
          return complete;
        },
      );
      await confirm(tester);
      await settle(tester);
      expect(runs, hasLength(1));
      expect(
        find.text('chat_message_migration.all_chats_paused'),
        findsNothing,
      );
      expect(compactionCalls, [true]);
      expect(find.byKey(const ValueKey('all-chats-migration')), findsNothing);
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      );
      expect(tester.takeException(), isNull);
    });
  });
}
