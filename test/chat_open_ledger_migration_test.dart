import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_ledger_migration.dart';

const _ampleSpace = 1024 * 1024 * 1024;

void main() {
  late AppDatabase db;
  late LedgerReconciliationRunRepo repo;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = LedgerReconciliationRunRepo(db);
  });
  tearDown(() => db.close());

  Future<ReconciliationStateStorageRow?> marker(String sessionId) =>
      (db.select(db.reconciliationStateStorageRows)
            ..where((t) => t.sessionId.equals(sessionId)))
          .getSingleOrNull();

  test('interruption resumes the selected chat from its durable prefix', () async {
    await _seedSession(db, 'selected');
    await _seedSession(db, 'other');
    final first = await _append(repo, 'selected');
    final second = await _append(repo, 'selected', previous: first);
    final other = await _append(repo, 'other');
    final expected = await repo.readEffect(second.id);
    final otherExpected = await repo.readEffect(other.id);

    var pause = false;
    final firstProgress = <(int, int)>[];
    final interrupted = await ChatOpenLedgerMigration(
      db,
      freeBytes: () async => _ampleSpace,
    ).migrateOnOpen(
      'selected',
      shouldPause: () => pause,
      onProgress: (staged, total) {
        firstProgress.add((staged, total));
        pause = staged == 1;
      },
    );
    expect(interrupted, ChatOpenLedgerMigrationStatus.paused);
    expect(firstProgress, [(0, 2), (1, 2)]);
    final staged = (await marker('selected'))!;
    expect(staged.migratedRunCount, 1);
    expect(staged.isPublished, isFalse);
    expect(await repo.readEffect(second.id), expected);

    final resumedProgress = <(int, int)>[];
    final resumed = await ChatOpenLedgerMigration(
      db,
      freeBytes: () async => _ampleSpace,
    ).migrateOnOpen(
      'selected',
      shouldPause: () => false,
      onProgress: (staged, total) => resumedProgress.add((staged, total)),
    );
    expect(resumed, ChatOpenLedgerMigrationStatus.published);
    expect(resumedProgress, [(1, 2), (2, 2)]);
    expect((await marker('selected'))!.isPublished, isTrue);
    expect(await marker('other'), isNull);
    expect(await repo.readEffect(second.id), expected);
    expect(await repo.readEffect(other.id), otherExpected);
    expect(
      await ChatOpenLedgerMigration(db, freeBytes: _unexpectedProbe)
          .migrateOnOpen('selected', shouldPause: () => false),
      ChatOpenLedgerMigrationStatus.skipped,
    );
  });

  test('missing, empty and effectless chats need no staging or space probe', () async {
    await _seedSession(db, 'empty');
    await _seedSession(db, 'no-effects');
    await _append(repo, 'no-effects', withEffect: false);
    final runner = ChatOpenLedgerMigration(db, freeBytes: _unexpectedProbe);
    for (final id in ['missing', 'empty', 'no-effects']) {
      expect(
        await runner.migrateOnOpen(
          id,
          shouldPause: () => false,
          onProgress: (_, _) => fail('Unexpected progress for $id'),
        ),
        ChatOpenLedgerMigrationStatus.skipped,
      );
      expect(await marker(id), isNull);
    }
  });

  test('a quick switch waits for the old step and rechecks pause', () async {
    await _seedSession(db, 'old');
    await _seedSession(db, 'selected');
    await _append(repo, 'old');
    await _append(repo, 'selected');
    final oldProbeEntered = Completer<void>();
    final oldProbe = Completer<int>();
    var oldPaused = false;
    final old = ChatOpenLedgerMigration(
      db,
      freeBytes: () {
        oldProbeEntered.complete();
        return oldProbe.future;
      },
    ).migrateOnOpen('old', shouldPause: () => oldPaused);
    await oldProbeEntered.future;
    oldPaused = true;

    var waitingPaused = false;
    final obsolete = ChatOpenLedgerMigration(db, freeBytes: _unexpectedProbe)
        .migrateOnOpen('selected', shouldPause: () => waitingPaused);
    waitingPaused = true;
    var selectedProbes = 0;
    final selected = ChatOpenLedgerMigration(
      db,
      freeBytes: () async {
        selectedProbes++;
        return _ampleSpace;
      },
    ).migrateOnOpen('selected', shouldPause: () => false);
    expect(selectedProbes, 0);
    oldProbe.complete(_ampleSpace);

    expect(await old, ChatOpenLedgerMigrationStatus.paused);
    expect(await obsolete, ChatOpenLedgerMigrationStatus.paused);
    expect(await selected, ChatOpenLedgerMigrationStatus.published);
    expect(await marker('old'), isNull);
    expect((await marker('selected'))!.isPublished, isTrue);
  });

  test('low headroom before publication keeps the staged legacy fallback', () async {
    await _seedSession(db, 'selected');
    final run = await _append(repo, 'selected');
    final expected = await repo.readEffect(run.id);
    var probes = 0;
    final result = await ChatOpenLedgerMigration(
      db,
      freeBytes: () async => ++probes == 1 ? _ampleSpace : 0,
    ).migrateOnOpen('selected', shouldPause: () => false);
    expect(result, ChatOpenLedgerMigrationStatus.insufficientSpace);
    final staged = (await marker('selected'))!;
    expect(staged.migratedRunCount, 1);
    expect(staged.isPublished, isFalse);
    expect(await repo.readEffect(run.id), expected);
  });

  test('a new head defers publication without chasing the growing chain', () async {
    await _seedSession(db, 'selected');
    final first = await _append(repo, 'selected');
    var probes = 0;
    final status = await ChatOpenLedgerMigration(
      db,
      freeBytes: () async {
        if (++probes == 2) await _append(repo, 'selected', previous: first);
        return _ampleSpace;
      },
    ).migrateOnOpen('selected', shouldPause: () => false);
    expect(status, ChatOpenLedgerMigrationStatus.deferred);
    final staged = (await marker('selected'))!;
    expect(staged.migratedRunCount, 1);
    expect(staged.isPublished, isFalse);
    expect(
      await ChatOpenLedgerMigration(db, freeBytes: () async => _ampleSpace)
          .migrateOnOpen('selected', shouldPause: () => false),
      ChatOpenLedgerMigrationStatus.published,
    );
  });

  test('failed retirement leaves exact legacy evidence and can be retried', () async {
    await _seedSession(db, 'selected');
    final run = await _append(repo, 'selected');
    final expected = await repo.readEffect(run.id);
    await db.customStatement('''
      CREATE TEMP TRIGGER deny_retirement BEFORE UPDATE
      ON ledger_reconciliation_effects
      BEGIN SELECT RAISE(ABORT, 'injected retirement failure'); END
    ''');
    final runner = ChatOpenLedgerMigration(db, freeBytes: () async => _ampleSpace);
    await expectLater(
      runner.migrateOnOpen('selected', shouldPause: () => false),
      throwsA(anything),
    );
    expect((await marker('selected'))!.isPublished, isFalse);
    expect(await repo.readEffect(run.id), expected);

    await db.customStatement('DROP TRIGGER deny_retirement');
    expect(
      await runner.migrateOnOpen('selected', shouldPause: () => false),
      ChatOpenLedgerMigrationStatus.published,
    );
    expect(await repo.readEffect(run.id), expected);
  });
}

Future<int> _unexpectedProbe() async => fail('Unexpected free-space probe');

Future<void> _seedSession(AppDatabase db, String sessionId) => db.customStatement(
  '''
  INSERT INTO chat_sessions (session_id, character_id, session_index, messages_json)
  VALUES (?, ?, 0, '[{"id":"message","role":"assistant","content":"canonical","swipes":["canonical"],"agentSwipes":[]},{"id":"user","role":"user","content":"accepted"}]')
  ''',
  [sessionId, 'character-$sessionId'],
);

Future<LedgerReconciliationRun> _append(
  LedgerReconciliationRunRepo repo,
  String sessionId, {
  LedgerReconciliationRun? previous,
  bool withEffect = true,
}) async {
  final ordinal = (previous?.ordinal ?? 0) + 1;
  final run = LedgerReconciliationRun(
    id: '$sessionId-run-$ordinal',
    sessionId: sessionId,
    ordinal: ordinal,
    anchors: [
      ReconciliationAnchor(
        messageId: 'message',
        swipeId: 0,
        agentSwipeId: 0,
        role: 'assistant',
        contentHash: computeHash('canonical'),
      ),
    ],
    acceptedManifestRefs: const [],
    effectiveCanonStamp: 'stamp',
    effectiveCanonRevision: 1,
    effectiveCanonHash: 'canon',
    canonicalResult: {'facts': ['fact-$ordinal']},
    predecessorChainHash: previous?.chainHash ?? '',
    contractVersion: 1,
    opsApplied: const [],
    createdAt: ordinal,
  );
  expect(await repo.append(run), isA<ReconciliationRunAppended>());
  if (withEffect) {
    await repo.recordEffect(
      runId: run.id,
      sessionId: sessionId,
      before: const ReconciliationStateSnapshot(
        ledgerJson: '[]',
        knowledgeJson: '[{"id":"existing"}]',
      ),
      after: const ReconciliationStateSnapshot(
        ledgerJson: '[]',
        knowledgeJson: '[]',
      ),
      createdAt: ordinal,
    );
  }
  return run;
}
