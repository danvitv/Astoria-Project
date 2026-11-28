import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_debug_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_checkpoint_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_snapshot_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/tracker_snapshot.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/features/chat/services/reconciler_view_service.dart';

void main() {
  late AppDatabase db;
  late LedgerReconciliationRunRepo runRepo;
  late ReconcilerViewService service;
  late _TranscriptQueryProbe probe;

  setUp(() {
    probe = _TranscriptQueryProbe();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(probe));
    runRepo = LedgerReconciliationRunRepo(db);
    service = ReconcilerViewService(
      runRepo: runRepo,
      debugRepo: LedgerDebugRunRepo(db),
      checkpointRepo: LedgerReconciliationCheckpointRepo(db),
      snapshotRepo: TrackerSnapshotRepo(db),
    );
  });

  tearDown(() => db.close());

  test(
    'projects message ordinals and keeps invalidated physical runs',
    () async {
      await _seedSession(db);
      final run = _run();
      expect(await runRepo.append(run), isA<ReconciliationRunAppended>());
      await LedgerReconciliationCheckpointRepo(db).upsert(
        const LedgerReconciliationCheckpoint(
          sessionId: 'session',
          startMessageId: 'a1',
          endMessageId: 'a2',
          endSwipeId: 0,
          endAgentSwipeId: 0,
          messageIds: ['a1', 'u1', 'a2'],
          rangeHash: 'range',
        ),
      );
      await db.customStatement(
        'INSERT INTO reconciliation_run_invalidations '
        '(session_id, run_id, cause_message_id, reason, created_at) '
        "VALUES ('session', 'run-01', 'a1', 'manual replacement', 20)",
      );

      final snapshot = await service.load('session');

      expect(snapshot.chainIsValid, isTrue);
      final evidence = await service.loadEvidence('session');
      final view = ReconciliationRunView(
        snapshot.commits.rows.single,
        integrity: snapshot.integrity,
        evidence: evidence,
      );
      expect(view.firstMessageOrdinal, 1);
      expect(view.lastMessageOrdinal, 3);
      expect(evidence.messageOrdinals[snapshot.checkpoint!.endMessageId], 3);
      expect(view.status, ReconciliationRunViewStatus.invalidated);
      expect(view.row.invalidationReason, 'manual replacement');
    },
  );

  for (final rowBacked in [false, true]) {
    test(
      'reports the exact missing Ledger endpoint (row-backed: $rowBacked)',
      () async {
        final messages = [
          const {'id': 'a1', 'role': 'assistant', 'content': 'Opening'},
          for (var i = 2; i <= 7; i++) ...[
            {'id': 'u$i', 'role': 'user', 'content': 'User $i'},
            {'id': 'a$i', 'role': 'assistant', 'content': 'Assistant $i'},
          ],
        ];
        await db.customStatement(
          'INSERT INTO chat_sessions '
          '(session_id, character_id, session_index, messages_json) '
          'VALUES (?, ?, ?, ?)',
          ['due', 'character', 0, jsonEncode(messages)],
        );
        if (rowBacked) {
          await db.transaction(
            () => ChatMessageStorageRepo(db).createForSession(
              sessionId: 'due',
              messages: [for (final row in messages) ChatMessage.fromJson(row)],
              updatedAt: 1,
            ),
          );
        }

        probe.reads = 0;
        var snapshot = await service.loadEvidence('due');
        expect(probe.reads, 1);
        expect(snapshot.reconciliationDue, isTrue);
        expect(snapshot.missingLedgerTarget?.id, 'a6');

        await TrackerSnapshotRepo(db).upsert(
          const TrackerSnapshot(
            sessionId: 'due',
            messageId: 'a6',
            swipeId: 0,
            agentSwipeId: 0,
            trackers: [],
            committed: true,
            createdAt: 1,
          ),
        );
        snapshot = await service.loadEvidence('due');
        expect(snapshot.missingLedgerTarget, isNull);
        expect(snapshot.reconciliationDue, isTrue);
      },
    );
  }

  test('refreshing history also verifies newly appended runs', () async {
    await _seedSession(db);
    final container = ProviderContainer(
      overrides: [reconcilerViewServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    final history = reconcilerViewProvider('session');
    final evidence = reconcilerEvidenceProvider('session');
    final subscription = container.listen(evidence, (_, _) {});
    addTearDown(subscription.close);
    final initial = await container.read(evidence.future);
    expect(initial.logicalIds, isEmpty);
    expect(initial.reconciliationDue, isFalse);

    final run = _run();
    expect(await runRepo.append(run), isA<ReconciliationRunAppended>());
    container.invalidate(history);
    final refreshed = await container.read(evidence.future);
    expect(refreshed.logicalIds, {run.id});
  });

  test(
    'returns reconciliation debug rows without normal Ledger rows',
    () async {
      final debugRepo = LedgerDebugRunRepo(db);
      await debugRepo.record(
        const LedgerDebugRun(
          sessionId: 'session',
          kind: LedgerDebugRunKind.normal,
          status: 'ok',
        ),
      );
      await debugRepo.record(
        const LedgerDebugRun(
          sessionId: 'session',
          kind: LedgerDebugRunKind.reconciliation,
          status: 'error',
          parseFailure: 'malformedJson',
        ),
      );

      final snapshot = await service.load('session');

      expect(snapshot.debugRuns.rows, hasLength(1));
      expect(snapshot.debugRuns.rows.single.parseFailure, 'malformedJson');
    },
  );

  test('opening reads no transcript; evidence reads it once', () async {
    await _seedSession(db);
    expect(await runRepo.append(_run()), isA<ReconciliationRunAppended>());
    probe.reads = 0;
    probe.manifestReads.clear();
    final opening = await service.load('session');
    expect(probe.reads, 0);
    final view = ReconciliationRunView(
      opening.commits.rows.single,
      integrity: opening.integrity,
    );
    expect(opening.chainIsValid, isTrue);
    expect(view.status, ReconciliationRunViewStatus.unchecked);
    expect(view.firstMessageOrdinal, isNull);
    final evidence = await service.loadEvidence('session');
    expect(probe.reads, 1);
    expect(probe.manifestReads, hasLength(1));
    expect(probe.manifestReads.single, contains('manifest_hash'));
    expect(probe.manifestReads.single, isNot(contains('manifest_json')));
    expect(probe.manifestReads.single, isNot(contains('select *')));
    expect(evidence.logicalIds, {_run().id});
    expect(evidence.messageOrdinals['a2'], 3);
  });

  test(
    'commit keyset, head outside page, and corruption outside first page',
    () async {
      await _seedSession(db);
      var predecessor = '';
      for (var i = 1; i <= 31; i++) {
        final run = _run(
          ordinal: i,
          predecessor: predecessor,
          createdAt: i == 31 ? 0 : 10,
        );
        expect(await runRepo.append(run), isA<ReconciliationRunAppended>());
        predecessor = run.chainHash;
      }
      const empty = ReconciliationStateSnapshot(
        ledgerJson: '[]',
        knowledgeJson: '[]',
      );
      await runRepo.recordEffect(
        runId: 'run-31',
        sessionId: 'session',
        before: empty,
        after: empty,
        createdAt: 1,
      );
      final first = await service.load('session');
      expect(first.commits.rows.map((row) => row.id), [
        for (var i = 30; i > 20; i--) 'run-$i',
      ]);
      expect(first.commits.remaining, 21);
      final anchor = first.commits.rows.last;
      final second = await service.loadMoreCommits('session', (
        createdAt: anchor.createdAt,
        id: anchor.id,
      ));
      expect(second.rows, hasLength(20));
      expect(second.rows.first.id, 'run-20');
      expect(second.remaining, 1);
      expect({
        ...first.commits.rows.map((row) => row.id),
        ...second.rows.map((row) => row.id),
      }, hasLength(30));
      final evidence = await service.loadEvidence('session');
      expect(evidence.logicalIds, hasLength(31));
      expect(evidence.regenerationTarget?.id, 'run-31');
      expect(
        await service.effectDetail((sessionId: 'other', id: 'run-31')),
        isNull,
      );
      expect(
        await service.effectDetail((sessionId: 'session', id: 'run-31')),
        isNotNull,
      );

      expect(
        await runRepo.append(
          _run(ordinal: 32, predecessor: predecessor, createdAt: 11),
        ),
        isA<ReconciliationRunAppended>(),
      );
      final afterInsert = await service.loadMoreCommits('session', (
        createdAt: anchor.createdAt,
        id: anchor.id,
      ));
      expect(afterInsert.rows, second.rows);
      expect(afterInsert.remaining, second.remaining);

      await db.customStatement(
        'DROP TRIGGER reconciliation_successful_runs_no_update',
      );
      await db.customStatement(
        "UPDATE reconciliation_successful_runs SET canonical_result_json = '{}' WHERE id = 'run-31'",
      );
      final corrupt = await service.load('session');
      expect(corrupt.chainIsValid, isFalse);
      expect(
        corrupt.commits.rows.map((row) => row.id),
        isNot(contains('run-31')),
      );
      expect(
        (await service.loadEvidence('session')).regenerationTarget,
        isNull,
      );
    },
  );

  test('orphan invalidation fails the opening physical audit', () async {
    await db.customStatement(
      'INSERT INTO reconciliation_run_invalidations '
      '(session_id, run_id, cause_message_id, reason, created_at) '
      "VALUES ('session', 'unknown', 'a1', 'legacy mutation', 20)",
    );
    final opened = await service.load('session');
    final full = await runRepo.readSessionAudit('session');
    expect(opened.chainIsValid, isFalse);
    expect(
      (opened.integrity as ReconciliationRunChainGap).reason,
      (full.integrity as ReconciliationRunChainGap).reason,
    );
  });

  test('debug limit counts only reconciliation in the retained window', () async {
    for (var i = 1; i <= 55; i++) {
      await db.customStatement(
        'INSERT INTO ledger_debug_runs '
        '(id, session_id, kind, status, created_at, response_text, repair_response_text) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [
          'd$i',
          'session',
          i.isEven ? 'normal' : 'reconciliation',
          'ok',
          1,
          'raw $i',
          'repair $i',
        ],
      );
    }
    final baseline =
        (await LedgerDebugRunRepo(db).recentForSession('session', limit: 50))
            .where((row) => row.kind == 'reconciliation')
            .map((row) => row.id)
            .toList();
    final first = (await service.load('session')).debugRuns;
    expect(first.rows.map((row) => row.id), baseline.take(10));
    expect(first.remaining, baseline.length - 10);
    final cursor = first.rows.last;
    final second = await service.loadMoreDebugRuns('session', (
      createdAt: cursor.createdAt,
      id: cursor.id,
    ));
    expect(second.rows.map((row) => row.id), baseline.skip(10));
    expect(second.remaining, 0);
    final detail = await service.debugDetail((
      sessionId: 'session',
      id: second.rows.last.id,
    ));
    expect(detail?.responseText, startsWith('raw '));
    expect(detail?.repairResponseText, startsWith('repair '));
    expect(
      await service.debugDetail((sessionId: 'other', id: second.rows.last.id)),
      isNull,
    );
    expect(
      await service.debugDetail((sessionId: 'session', id: 'd52')),
      isNull,
    );
  });
}

class _TranscriptQueryProbe extends QueryInterceptor {
  int reads = 0;
  final manifestReads = <String>[];
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    final sql = statement.toLowerCase();
    if (sql.contains('lorebook_use_manifests')) manifestReads.add(sql);
    if (sql.contains('messages_json') ||
        sql.contains('message_json') ||
        (sql.contains('select *') &&
            (sql.contains('chat_sessions') ||
                sql.contains('chat_message_rows')))) {
      reads++;
    }
    return executor.runSelect(statement, args);
  }
}

Future<void> _seedSession(AppDatabase db) => db.customStatement(
  'INSERT INTO chat_sessions '
  '(session_id, character_id, session_index, messages_json) VALUES (?, ?, ?, ?)',
  [
    'session',
    'character',
    0,
    jsonEncode([
      {'id': 'a1', 'role': 'assistant', 'content': 'opening'},
      {'id': 'u1', 'role': 'user', 'content': 'hello'},
      {'id': 'a2', 'role': 'assistant', 'content': 'reply'},
    ]),
  ],
);

LedgerReconciliationRun _run({
  int ordinal = 1,
  String predecessor = '',
  int createdAt = 10,
}) => LedgerReconciliationRun(
  id: 'run-${ordinal.toString().padLeft(2, '0')}',
  sessionId: 'session',
  ordinal: ordinal,
  anchors:
      const [
            ReconciliationAnchor(
              messageId: 'a1',
              swipeId: 0,
              agentSwipeId: 0,
              role: 'assistant',
              contentHash: '',
            ),
            ReconciliationAnchor(
              messageId: 'u1',
              swipeId: 0,
              agentSwipeId: 0,
              role: 'user',
              contentHash: '',
            ),
            ReconciliationAnchor(
              messageId: 'a2',
              swipeId: 0,
              agentSwipeId: 0,
              role: 'assistant',
              contentHash: '',
            ),
          ].indexed
          .map(
            (entry) => ReconciliationAnchor(
              messageId: entry.$2.messageId,
              swipeId: 0,
              agentSwipeId: 0,
              role: entry.$2.role,
              contentHash: computeHash(['opening', 'hello', 'reply'][entry.$1]),
            ),
          )
          .toList(),
  acceptedManifestRefs: const [],
  effectiveCanonStamp: 'stamp',
  effectiveCanonRevision: 1,
  effectiveCanonHash: 'canon',
  canonicalResult: {'export': <String, Object?>{}, 'ordinal': ordinal},
  predecessorChainHash: predecessor,
  contractVersion: 1,
  opsApplied: const ['set:scene.location'],
  createdAt: createdAt,
);
