import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/history_source_index_repo.dart';
import 'package:glaze_flutter/core/db/repositories/support_source_text_repo.dart';
import 'package:glaze_flutter/core/db/repositories/support_text_context_repo.dart';
import 'package:glaze_flutter/core/support/source_navigation.dart' as nav;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'helpers/support_source_text_native_fixture.dart';
import 'helpers/support_text_context_fixture.dart';

const _session = SupportTextContextFixture.roleplayId;
const _bound = nav.WorkBound();
const _ordinaryKey = nav.SourceKey(nav.SourceDomain.ordinaryPreset, 'same-id');
const _studioKey = nav.SourceKey(nav.SourceDomain.studioPreset, 'same-id');
const _ordinaryNeedle = 'ordinary needle';
const _studioNeedle = 'studio needle';

// These fixture-backed domains support lookup by native ID. Application data
// uses a dataset catalog, and Astoria conversations are issued by discovery.
const _nativeSources = [
  (nav.SourceKey(nav.SourceDomain.game, _session), 'Synthetic'),
  (_ordinaryKey, _ordinaryNeedle),
  (_studioKey, _studioNeedle),
  (nav.SourceKey(nav.SourceDomain.memory, _session), 'needle'),
  (nav.SourceKey(nav.SourceDomain.savedSummary, _session), 'needle'),
  (nav.SourceKey(nav.SourceDomain.ledgerState, _session), 'needle'),
  (nav.SourceKey(nav.SourceDomain.ledgerSnapshot, _session), 'needle'),
  (nav.SourceKey(nav.SourceDomain.reconciliation, _session), 'needle'),
  (nav.SourceKey(nav.SourceDomain.characterKnowledge, _session), 'needle'),
];

SupportSourceNavigationRepo _repo(
  SupportSourceTextNativeFixture f, {
  bool Function()? current,
}) => SupportSourceNavigationRepo(
  boundary: SupportSourceTextRepo(
    db: f.db,
    cipher: f.cipher,
    currentRedactor: () => f.redactor,
  ),
  isCurrent: current ?? () => true,
);

Object? _canonical(Object? value) {
  if (value is Map<String, Object?>) {
    final keys = value.keys.toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

String _json(Object? value) => jsonEncode(_canonical(value));

Future<void> _allDomains(SupportSourceTextNativeFixture f) async {
  await f.db.customStatement(
    'INSERT INTO presets(preset_id,name,data_json) VALUES(?,?,?)',
    [
      'same-id',
      'Saved ordinary',
      jsonEncode({
        'id': 'same-id',
        'name': 'Saved ordinary',
        'blocks': [
          {
            'id': 'authored',
            'name': 'Ordinary block',
            'role': 'system',
            'content': _ordinaryNeedle,
            'enabled': true,
          },
        ],
        'regexes': <Object?>[],
        'reasoningEnabled': false,
        'summaryPrompt': 'summary template needle',
      }),
    ],
  );
  await f.db.customStatement(
    'INSERT INTO studio_preset_rows(preset_id,name,blocks_json,runtime_settings_json,agents_json) VALUES(?,?,?,?,?)',
    [
      'same-id',
      'Saved Studio',
      jsonEncode([
        {
          'id': 'seed',
          'name': 'Raw seed name',
          'kind': 'custom_text',
          'content': _studioNeedle,
          'enabled': true,
        },
      ]),
      jsonEncode({
        'agentEnabledBeforeDependencyOff': {'native-agent': false},
      }),
      jsonEncode([
        {'id': 'native-agent', 'name': 'Agent', 'enabled': true},
      ]),
    ],
  );
  await f.db.customStatement(
    'INSERT INTO memory_book_rows(session_id,entries_json,pending_drafts_json,settings_json) VALUES(?,?,?,?)',
    [
      _session,
      jsonEncode([
        {
          'id': 'memory-entry',
          'title': 'Entry',
          'content': 'memory needle',
          'status': 'active',
          'activeRevisionId': 'entry-r1',
          'revisions': [
            {
              'id': 'entry-r1',
              'version': 1,
              'content': 'revision needle',
              'createdAt': 1,
            },
          ],
          'sourceManifest': {
            'version': 0,
            'originSessionId': '',
            'messages': <Object?>[],
            'invalidated': true,
          },
        },
      ]),
      jsonEncode([
        {
          'id': 'draft',
          'content': 'draft needle',
          'status': 'pending_approval',
        },
      ]),
      '{}',
    ],
  );
  await f.db.customStatement(
    'INSERT INTO memory_catalog_rows(id,chat_session_id,memory_entry_id,abstract_text) VALUES(?,?,?,?)',
    ['catalog', _session, 'memory-entry', 'derived catalog needle'],
  );
  await f.db.customStatement(
    'INSERT INTO chat_summaries(session_id,content,message_count,prompt) VALUES(?,?,?,?)',
    [_session, 'saved summary needle', 3, 'saved template needle'],
  );
  await f.db.customStatement(
    'INSERT INTO tracker_rows(session_id,name,value,scope,provenance) VALUES(?,?,?,?,?)',
    [_session, 'scene.location', 'live Ledger needle', 'ledger', 'saved'],
  );
  await f.db.customStatement(
    'INSERT INTO tracker_rows(session_id,name,value,scope) VALUES(?,?,?,?)',
    [_session, 'diagnostic', 'DO_NOT_DISCLOSE_DIAGNOSTIC', 'diagnostic'],
  );
  await f.db.customStatement(
    'INSERT INTO tracker_snapshots(session_id,message_id,swipe_id,agent_swipe_id,trackers_json,committed) VALUES(?,?,?,?,?,?)',
    [
      _session,
      'roleplay-b',
      1,
      0,
      jsonEncode([
        {
          'sessionId': _session,
          'name': 'scene.location',
          'value': 'snapshot needle',
          'scope': 'ledger',
          'provenance': 'saved',
        },
      ]),
      1,
    ],
  );
  await f.db.customStatement(
    'INSERT INTO ledger_reconciliation_checkpoints(session_id,start_message_id,end_message_id,end_swipe_id,end_agent_swipe_id,message_ids_json,range_hash) VALUES(?,?,?,?,?,?,?)',
    [
      _session,
      'roleplay-a',
      'roleplay-b',
      1,
      0,
      jsonEncode(['roleplay-a', 'roleplay-unselected', 'roleplay-b']),
      'private-range',
    ],
  );
  final run = LedgerReconciliationRun(
    id: 'saved-run',
    sessionId: _session,
    ordinal: 1,
    anchors: const [
      ReconciliationAnchor(
        messageId: 'roleplay-b',
        swipeId: 1,
        agentSwipeId: 0,
        role: 'assistant',
        contentHash:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      ),
    ],
    acceptedManifestRefs: const [],
    effectiveCanonStamp: 'private-canon',
    effectiveCanonRevision: 0,
    effectiveCanonHash:
        'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
    canonicalResult: {
      'cleanupOps': <Object?>[],
      'export': {
        'ops': [
          {
            'op': 'set',
            'key': 'scene.location',
            'value': 'saved reconciliation needle',
            'evidence': 'saved range',
            'eventState': '',
          },
        ],
        'sceneState': null,
        'entities': <Object?>[],
        'arcState': <Object?>[],
        'knowledgeFacts': <Object?>[],
      },
    },
    predecessorChainHash: '',
    contractVersion: 1,
    opsApplied: const ['tracker:set:scene.location'],
    createdAt: 1,
  );
  await f.db
      .into(f.db.ledgerReconciliationSuccessfulRuns)
      .insert(
        LedgerReconciliationSuccessfulRunsCompanion.insert(
          id: run.id,
          sessionId: run.sessionId,
          ordinal: run.ordinal,
          startMessageId: run.start.messageId,
          startSwipeId: run.start.swipeId,
          startAgentSwipeId: run.start.agentSwipeId,
          endMessageId: run.end.messageId,
          endSwipeId: run.end.swipeId,
          endAgentSwipeId: run.end.agentSwipeId,
          anchorsJson: run.anchorsJson,
          rangeHash: run.rangeHash,
          acceptedManifestRefsJson: run.manifestsJson,
          effectiveCanonStamp: run.effectiveCanonStamp,
          effectiveCanonRevision: run.effectiveCanonRevision,
          effectiveCanonHash: run.effectiveCanonHash,
          canonicalResultJson: run.resultJson,
          contentHash: run.contentHash,
          predecessorChainHash: run.predecessorChainHash,
          chainHash: run.chainHash,
          contractVersion: run.contractVersion,
          opsAppliedJson: run.opsJson,
          createdAt: run.createdAt,
        ),
      );
  final unchanged = {
    'sessionId': _session,
    'name': 'scene.unchanged',
    'value': 'unchanged effect needle',
    'scope': 'ledger',
    'provenance': 'saved',
    'basisRevision': 0,
    'basisRevisionHash': '',
    'updatedAt': 1,
  };
  final ledger = [
    {
      'sessionId': _session,
      'name': 'scene.location',
      'value': 'saved effect needle',
      'scope': 'ledger',
      'provenance': 'saved',
      'basisRevision': 0,
      'basisRevisionHash': '',
      'updatedAt': 1,
    },
    unchanged,
  ];
  final before = ReconciliationStateSnapshot(
    ledgerJson: _json([unchanged]),
    knowledgeJson: '[]',
  );
  final after = ReconciliationStateSnapshot(
    ledgerJson: _json(ledger),
    knowledgeJson: '[]',
  );
  // Only fixture setup uses a writer.
  await LedgerReconciliationRunRepo(f.db).recordEffect(
    runId: run.id,
    sessionId: _session,
    before: before,
    after: after,
    createdAt: 1,
  );
  await f.db.customStatement(
    '''INSERT INTO character_knowledge_fact_rows(
    id,chat_session_id,knower_key,subject_key,fact_class,predicate,object,epistemic_state,
    confidence,importance,source_message_id,source_swipe_id,source_agent_swipe_id,lifecycle)
    VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
    [
      'knowledge',
      _session,
      'knower',
      'subject',
      'knowledge',
      'knows',
      'knowledge needle',
      'confirmed',
      0.7,
      0.5,
      'roleplay-b',
      1,
      0,
      'active',
    ],
  );
}

Future<List<nav.DataRecord>> _searchAll(
  SupportSourceNavigationRepo repo,
  nav.SourceObservation source,
  String literal,
) async {
  final scope = repo.approvalScope(source)!;
  Object? cursor;
  final records = <nav.DataRecord>[];
  for (var step = 0; step < 32; step++) {
    final page = await repo.search(
      source,
      scope,
      literal,
      null,
      cursor,
      _bound,
    );
    expect(page.items.length, lessThanOrEqualTo(16));
    expect(page.candidatesExamined, lessThanOrEqualTo(4096));
    records.addAll(page.items);
    if (page.complete) return records;
    expect(page.next, isNotNull);
    cursor = page.next;
  }
  fail('Bounded synthetic scan failed to complete');
}

Future<void> _index(
  SupportSourceTextNativeFixture f, [
  String session = _session,
]) async {
  final result = await f.db.historySourceIndex.maintain(
    sessionId: session,
    isCurrent: () => true,
    maxSteps: 4096,
    deadline: const Duration(seconds: 180),
  );
  expect(result.state, HistoryIndexMaintenanceState.ready);
}

void main() {
  late SupportSourceTextNativeFixture f;
  setUp(() async {
    f = SupportSourceTextNativeFixture();
    await f.initialize();
    await f.seed();
  });
  tearDown(() => f.close());

  test(
    'session activity merge is indexed bounded read-only and pages mixed units without gaps',
    () async {
      // Insertion runs newest -> oldest: rowid order is deliberately wrong.
      final stamps = <String, int>{};
      for (var i = 0; i < 38; i++) {
        final id = 'recency-$i';
        final seconds = 1785750440 - i ~/ 2;
        final raw = i >= 36
            ? 0
            : i.isEven
            ? seconds
            : seconds * 1000;
        stamps[id] = raw;
        await f.roleplay(id, '[]', index: i + 2);
        await f.db.customStatement(
          'UPDATE chat_sessions SET updated_at=? WHERE session_id=?',
          [raw, id],
        );
        await f.db.customStatement(
          'INSERT INTO chat_summaries(session_id,content,message_count) VALUES(?,?,?)',
          [id, 'PRIVATE_BODY_NOT_METADATA', 0],
        );
      }
      // Old milliseconds must not outrank recent seconds.
      await f.db.customStatement(
        'UPDATE chat_sessions SET updated_at=? WHERE session_id=?',
        [1776257389182, 'recency-35'],
      );
      stamps['recency-35'] = 1776257389182;
      final rowids = {
        for (final row in f.handle.select(
          'SELECT session_id,rowid AS incarnation FROM chat_sessions',
        ))
          row['session_id'] as String: row['incarnation'] as int,
      };
      int activity(int raw) => raw <= 0
          ? 0
          : raw < 100000000000
          ? raw * 1000
          : raw;
      final expected = stamps.keys.toList()
        ..sort((a, b) {
          final normalized = activity(
            stamps[b]!,
          ).compareTo(activity(stamps[a]!));
          if (normalized != 0) return normalized;
          final raw = stamps[b]!.compareTo(stamps[a]!);
          return raw != 0 ? raw : rowids[b]!.compareTo(rowids[a]!);
        });
      final before = f.handle.select('SELECT total_changes() AS n').single['n'];
      final repo = _repo(f);
      final actual = <String>[];
      final hints = <String>[];
      await f.db.runWithInterceptor(() async {
        f.observe();
        Object? cursor;
        var complete = false;
        for (var step = 0; step < 8; step++) {
          final page = await repo.discover(
            nav.SourceDomain.savedSummary,
            null,
            cursor,
            _bound,
          );
          expect(page.items.length, lessThanOrEqualTo(16));
          expect(page.candidatesExamined, lessThanOrEqualTo(32));
          actual.addAll(page.items.map((o) => o.key.nativeId));
          hints.addAll(page.items.map(repo.nativeIdentityHint));
          if (page.complete) {
            complete = true;
            break;
          }
          expect(page.next, isNotNull);
          cursor = page.next;
        }
        expect(complete, isTrue);
        expect(f.spy.writes, 0);
        expect(
          f.spy.values.any(
            (row) =>
                row.containsKey('messages_json') || row.containsKey('content'),
          ),
          isFalse,
        );
        f.stopObserving();
      }, interceptor: f.spy);
      expect(actual, expected);
      expect(actual.toSet(), hasLength(actual.length));
      final local = DateTime.fromMillisecondsSinceEpoch(
        1785750440000,
      ).toLocal();
      String two(int n) => n.toString().padLeft(2, '0');
      expect(
        hints.first,
        contains(
          '${two(local.day)}.${two(local.month)}.${local.year} ${two(local.hour)}:${two(local.minute)} (местное время)',
        ),
      );
      expect(hints.last, contains('Дата активности неизвестна'));
      final streams = f.spy.statements
          .where((s) => s.contains('AS candidate_rowid'))
          .toList();
      expect(streams, isNotEmpty);
      for (final sql in streams) {
        expect(sql, contains('INDEXED BY idx_chat_sessions_updated_at'));
        expect(sql, contains('LIMIT ?'));
        final keyset = sql.contains('(updated_at,rowid)');
        final plan = f.handle
            .select('EXPLAIN QUERY PLAN $sql', [
              100000000000,
              if (keyset) ...[1785750440000, 100],
              16,
            ])
            .map((r) => r['detail'])
            .join(' ');
        expect(
          plan,
          contains(
            'SEARCH chat_sessions USING COVERING INDEX idx_chat_sessions_updated_at',
          ),
        );
        expect(plan, isNot(contains('TEMP B-TREE')));
      }
      expect(
        f.handle.select('SELECT total_changes() AS n').single['n'],
        before,
      );
      expect({
        for (final row in f.handle.select(
          "SELECT session_id,updated_at FROM chat_sessions WHERE session_id LIKE 'recency-%'",
        ))
          row['session_id']: row['updated_at'],
      }, stamps);
    },
  );

  test(
    'empty eligible session pages advance past hidden and absent saved domains',
    () async {
      await f.db.customStatement(
        "INSERT INTO characters(char_id,name,hidden) VALUES('hidden-recency','Hidden',1)",
      );
      for (var i = 0; i < 35; i++) {
        await f.roleplay('filtered-$i', '[]', index: i + 2);
        await f.db.customStatement(
          'UPDATE chat_sessions SET updated_at=?,character_id=? WHERE session_id=?',
          [
            1785750440 - i,
            i < 16 ? 'hidden-recency' : 'synthetic-character',
            'filtered-$i',
          ],
        );
        if (i < 16 || i == 34) {
          await f.db.customStatement(
            'INSERT INTO chat_summaries(session_id,content,message_count) VALUES(?,?,?)',
            ['filtered-$i', 'PRIVATE', 0],
          );
        }
      }
      final repo = _repo(f);
      Object? cursor;
      final found = <String>[];
      var completed = false;
      for (var step = 0; step < 6; step++) {
        final page = await repo.discover(
          nav.SourceDomain.savedSummary,
          null,
          cursor,
          _bound,
        );
        if (step < 2) {
          expect(page.items, isEmpty);
          expect(page.complete, isFalse);
          expect(page.next, isNotNull);
        }
        found.addAll(page.items.map((o) => o.key.nativeId));
        if (page.complete) {
          completed = true;
          break;
        }
        cursor = page.next;
      }
      expect(completed, isTrue);
      expect(found, ['filtered-34']);
    },
  );

  for (final mode in [
    'fresh',
    'mutation',
    'ABA',
    'forged',
    'stop',
    'reentry',
    'unknown',
  ]) {
    test('original ROOT batch is single-use and fail-closed: $mode', () async {
      await _allDomains(f);
      await _index(f);
      var current = true;
      final repo = _repo(f, current: () => current);
      final ordinary = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.ordinaryPreset, 'same-id'),
        _bound,
      ))!;
      final studio = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.studioPreset, 'same-id'),
        _bound,
      ))!;
      final history = SupportTextContextRepo(
        db: f.db,
        cipher: f.cipher,
        currentRedactor: () => f.redactor,
        admissionContract: mode == 'unknown'
            ? null
            : SupportTextAdmissionContract
                  .auditedRootSingleConnectionNoBusyHandler,
      );
      var dispatched = 0, checks = 0;
      nav.OriginalRootRevalidation? retained;
      Future<bool> admit({bool attack = false}) => repo.admitOriginalRoot(
        history: history,
        snapshots: const [],
        isCurrent: () => current,
        checkReadOnly: (checkpoint) async {
          checks++;
          final batch = repo.currentOriginalRootRevalidation!;
          expect(identical(batch, retained), isFalse);
          retained = batch;
          if (attack && mode == 'stop') current = false;
          if (attack && mode == 'reentry') {
            expect(
              await repo.admitOriginalRoot(
                history: history,
                snapshots: const [],
                isCurrent: () => current,
                checkReadOnly: (_) async => true,
                dispatch: () => dispatched++,
              ),
              isFalse,
            );
          }
          final originals = [ordinary, studio, ordinary];
          if (attack && mode == 'forged') {
            originals.add(
              nav.SourceObservation(
                key: ordinary.key,
                snapshot: ordinary.snapshot,
                state: ordinary.state,
                binding: ordinary.binding,
                lease: ordinary.lease,
              ),
            );
          }
          // ROOT already acquired audited writer exclusion. Observe only the
          // read-only batch, not its constant-false writer acquisition.
          f.observe();
          try {
            final ok = await batch.revalidate(originals, _bound);
            checkpoint();
            if (ok) {
              // Two independent observations share ONE operation and exactly
              // its BEFORE/AFTER native SQL fences, not per-source calls.
              expect(
                f.spy.statements.where((s) => s.contains('schema_revision')),
                hasLength(2),
              );
              final statements = f.spy.statements.length;
              expect(batch.isCurrent, isFalse);
              expect(await batch.revalidate(originals, _bound), isFalse);
              expect(f.spy.statements, hasLength(statements));
              checkpoint();
            }
            expect(f.spy.writes, 0);
            return ok;
          } finally {
            f.stopObserving();
          }
        },
        dispatch: () {
          expect(repo.currentOriginalRootRevalidation, isNull);
          expect(retained!.isCurrent, isFalse);
          dispatched++;
        },
      );
      if (mode == 'unknown') {
        expect(await admit(), isFalse);
        expect(checks, 0);
        expect(dispatched, 0);
        return;
      }
      await f.db.runWithInterceptor(() async {
        expect(await admit(), isTrue);
        expect(checks, 1);
        expect(dispatched, 1);
        // Retained reuse after ROOT closes must also do no SQL.
        f.observe();
        try {
          expect(await retained!.revalidate([ordinary], _bound), isFalse);
          expect(f.spy.statements, isEmpty);
          expect(f.spy.writes, 0);
        } finally {
          f.stopObserving();
        }
      }, interceptor: f.spy);
      if (mode == 'mutation' || mode == 'ABA') {
        await f.db.customStatement(
          "UPDATE presets SET name='changed' WHERE preset_id='same-id'",
        );
        if (mode == 'ABA') {
          await f.db.customStatement(
            "UPDATE presets SET name='Saved ordinary' WHERE preset_id='same-id'",
          );
        }
      }
      await f.db.runWithInterceptor(() async {
        expect(await admit(attack: true), mode == 'fresh');
      }, interceptor: f.spy);
      expect(dispatched, mode == 'fresh' ? 2 : 1);
      expect(repo.currentOriginalRootRevalidation, isNull);
      expect(retained!.isCurrent, isFalse);
    });
  }

  test(
    'missing stored domains are empty, not fabricated current sources',
    () async {
      final repo = _repo(f);
      for (final (key, _) in _nativeSources) {
        final domain = key.domain;
        if (domain == nav.SourceDomain.game) continue;
        final page = await repo.discover(domain, null, null, _bound);
        expect(page.items, isEmpty, reason: domain.name);
        expect(page.complete, isTrue, reason: domain.name);
        expect(await repo.observe(key, _bound), isNull, reason: domain.name);
      }
    },
  );

  test(
    'all nine real native saved domains read; ordinary/Studio IDs stay separate',
    () async {
      await _allDomains(f);
      await _index(f);
      final repo = _repo(f);
      expect(repo.usesDatabase(f.db), isTrue);
      await f.db.runWithInterceptor(() async {
        f.observe();
        for (final (key, literal) in _nativeSources) {
          final observed = await repo.observe(key, _bound);
          expect(observed, isNotNull, reason: key.domain.name);
          final source = observed!;
          expect(source.key, key);
          final approved = repo.approvalScope(source);
          expect(approved, isNotNull, reason: key.domain.name);
          final scope = approved!;
          final roots = await repo.contents(source, scope, null, null, _bound);
          expect(roots.items, isNotEmpty, reason: key.domain.name);
          final hits = await _searchAll(repo, source, literal);
          expect(hits, isNotEmpty, reason: key.domain.name);
          final otherPresetNeedle = switch (key.domain) {
            nav.SourceDomain.ordinaryPreset => _studioNeedle,
            nav.SourceDomain.studioPreset => _ordinaryNeedle,
            _ => null,
          };
          if (otherPresetNeedle != null) {
            expect(await _searchAll(repo, source, otherPresetNeedle), isEmpty);
          }
          final read = await repo.read(
            source,
            scope,
            nav.ReadQuery(hits.first.selection, 0, 0),
            _bound,
          );
          expect(read.items.single.payload, hits.first.payload);
        }
        expect(f.spy.writes, 0);
        final projected = jsonEncode(f.spy.values);
        expect(projected, isNot(contains('DO_NOT_DISCLOSE_DIAGNOSTIC')));
        // Raw finite sources are private and may contain authored IDs. Game
        // projection must never carry excluded message fields/variant bodies.
        final game = (await repo.observe(
          const nav.SourceKey(nav.SourceDomain.game, _session),
          _bound,
        ))!;
        final gameRecords = await _searchAll(repo, game, 'Synthetic');
        expect(
          jsonEncode(gameRecords.map((r) => r.payload).toList()),
          isNot(contains(SupportTextContextFixture.reasoning)),
        );
        expect(
          jsonEncode(gameRecords.map((r) => r.payload).toList()),
          isNot(contains(SupportTextContextFixture.attachment)),
        );
        f.stopObserving();
      }, interceptor: f.spy);
      final memory = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.memory, _session),
        _bound,
      ))!;
      expect(
        (await _searchAll(repo, memory, 'revision needle')).single.kind,
        nav.SectionKind.memoryRevision,
      );
      expect(
        (await _searchAll(repo, memory, 'draft needle')).single.state,
        nav.SourceState.pendingApproval,
      );
      expect(
        (await _searchAll(
          repo,
          memory,
          'memory needle',
        )).single.binding.evidence.state,
        nav.EvidenceState.invalid,
      );
      expect(
        (await _searchAll(repo, memory, 'derived catalog needle')).single.state,
        nav.SourceState.derived,
      );
      final recon = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.reconciliation, _session),
        _bound,
      ))!;
      expect(
        await _searchAll(repo, recon, 'saved reconciliation needle'),
        isNotEmpty,
      );
      expect(await _searchAll(repo, recon, 'saved effect needle'), isNotEmpty);
    },
  );

  test(
    'compact reconciliation restores unchanged snapshot fields and bounds inputs',
    () async {
      await _allDomains(f);
      final runs = LedgerReconciliationRunRepo(f.db);
      expect(await runs.stageNextReconciliationEffect(_session), isTrue);
      const key = nav.SourceKey(nav.SourceDomain.reconciliation, _session);
      final legacy = _repo(f);
      final legacySource = (await legacy.observe(key, _bound))!;
      expect(
        await _searchAll(legacy, legacySource, 'unchanged effect needle'),
        hasLength(2),
      );
      await f.db.customStatement(
        'UPDATE reconciliation_state_storage_rows SET is_published = 1',
      );
      await f.db.customStatement('''UPDATE ledger_reconciliation_effects SET
        before_ledger_json = '[]', after_ledger_json = '[]',
        before_knowledge_json = '[]', after_knowledge_json = '[]' ''');
      final repo = _repo(f);
      final source = (await repo.observe(key, _bound))!;
      final hits = await _searchAll(repo, source, 'unchanged effect needle');
      expect(hits, hasLength(2)); // Before and after; absent from the diff.
      expect(
        hits.every((hit) => hit.state == nav.SourceState.historicalCommitted),
        isTrue,
      );

      await f.db.customStatement(
        'UPDATE reconciliation_state_transition_rows SET bridge_delta_json = ?',
        ['x' * 65537],
      );
      expect(await repo.revalidate(source, _bound), isFalse);
      final fresh = _repo(f);
      final oversized = (await fresh.observe(key, _bound))!;
      await expectLater(
        _searchAll(fresh, oversized, 'unchanged effect needle'),
        throwsA(
          isA<SupportSourceReadException>().having(
            (e) => e.failure,
            'failure',
            SupportSourceReadFailure.tooLarge,
          ),
        ),
      );
    },
  );

  test(
    'oversized >2000-message history is selected in SQLite with ACTIVE neighbours',
    () async {
      final filler = 'x' * 400;
      final messages = List.generate(
        2305,
        (i) => {
          ...SupportTextContextFixture.message(
            'm-$i',
            body: i == 2250 ? 'far needle' : '$i $filler',
          ),
          if (i == 2249) 'isHidden': true,
        },
      );
      expect(jsonEncode(messages).length, greaterThan(2 * 1024 * 1024));
      await f.replaceRoleplay(messages);
      await _index(f);
      final repo = _repo(f);
      await f.db.runWithInterceptor(() async {
        f.observe();
        final source = (await repo.observe(
          const nav.SourceKey(nav.SourceDomain.game, _session),
          _bound,
        ))!;
        final scope = repo.approvalScope(source)!;
        final hits = await _searchAll(repo, source, 'far needle');
        expect(hits.single.payload, 'far needle');
        expect(hits.single.selection.range!.start.ordinal, 2249);
        final read = await repo.read(
          source,
          scope,
          nav.ReadQuery(hits.single.selection, 2, 2),
          _bound,
        );
        expect(read.items.map((r) => r.binding.anchor!.messageId), [
          'm-2247',
          'm-2248',
          'm-2250',
          'm-2251',
          'm-2252',
        ]);
        expect(
          f.spy.values.any((r) => r.containsKey('messages_json')),
          isFalse,
        );
        expect(
          f.spy.statements.any(
            (s) => s.contains('json_each') || s.contains('OVER ('),
          ),
          isFalse,
        );
        expect(f.spy.writes, 0);
        f.stopObserving();
      }, interceptor: f.spy);
    },
  );

  test(
    '4096-candidate scan exhaustion is explicit, not proof of no match',
    () async {
      await f.replaceRoleplay(
        List.generate(
          4200,
          (i) => SupportTextContextFixture.message('m-$i', body: 'text $i'),
        ),
      );
      await _index(f);
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, _session),
        _bound,
      ))!;
      final scope = repo.approvalScope(source)!;
      final first = await repo.search(
        source,
        scope,
        'not-present',
        null,
        null,
        _bound,
      );
      expect(first.items, isEmpty);
      expect(first.complete, isFalse);
      expect(first.exhaustedWork, isTrue);
      expect(first.candidatesExamined, lessThanOrEqualTo(4096));
      expect(first.candidatesExamined, greaterThan(0));
      Object? cursor = first.next;
      var completed = false;
      for (var step = 0; step < 32; step++) {
        final page = await repo.search(
          source,
          scope,
          'not-present',
          null,
          cursor,
          _bound,
        );
        expect(page.items, isEmpty);
        if (page.complete) {
          completed = true;
          break;
        }
        cursor = page.next;
      }
      expect(completed, isTrue);
    },
  );

  test(
    'complete long TEXT is not an arbitrary JSON page; engine scalar continuation',
    () async {
      final long = '😀${List.filled(5000, 'long text ').join()}';
      await f.db.customStatement(
        'INSERT INTO chat_summaries(session_id,content) VALUES(?,?)',
        [_session, long],
      );
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.savedSummary, _session),
        _bound,
      ))!;
      final hit = (await _searchAll(repo, source, 'long text')).single;
      expect(hit.payload, long);
      final read = await repo.read(
        source,
        repo.approvalScope(source)!,
        nav.ReadQuery(hit.selection, 0, 0),
        _bound,
      );
      expect(read.items.single.payload, long);
      expect(read.items.single.completeUnit, isTrue);
      final approval = _Approval(repo);
      final provenance = _Capture(repo);
      final run = nav.RunContext(
        Object(),
        'synthetic-run',
        const nav.Recipient('p', 'c', 'openai', 'm'),
      );
      final engine = nav.SourceNavigationEngine(
        run: run,
        repository: repo,
        owner: _Owner(),
        approval: approval,
        projection: _Projection(),
        provenance: provenance,
      );
      final listed = await engine.invoke('astoria_sources_list', {
        'domain': 'savedSummary',
      });
      final sourceHandle = (listed.wire['pieces'] as List).first['source'];
      final searched = await engine.invoke('astoria_source_search', {
        'source': sourceHandle,
        'literal': 'long text',
      });
      final selector = (searched.wire['pieces'] as List).first['selector'];
      final result = await engine.invoke('astoria_source_read', {
        'source': sourceHandle,
        'selector': selector,
      });
      expect(result.wire['status'], 'ok');
      expect(result.wire['partial'], isTrue);
      expect(result.wire['nextCursor'], isNotNull);
      expect(provenance.digests, everyElement(isNotNull));
      final tail = await engine.invoke('astoria_source_read', {
        'source': sourceHandle,
        'selector': result.wire['nextCursor'],
      });
      expect(tail.wire['status'], 'ok');
      expect(tail.wire['partial'], isTrue);
    },
  );

  test(
    'source outside selected extent and same-size ABA permanently invalidate',
    () async {
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, _session),
        _bound,
      ))!;
      await f.db.customStatement(
        'UPDATE chat_sessions SET draft = ? WHERE session_id = ?',
        ['A', _session],
      );
      await f.db.customStatement(
        'UPDATE chat_sessions SET draft = ? WHERE session_id = ?',
        [SupportTextContextFixture.secret, _session],
      );
      expect(await repo.revalidate(source, _bound), isFalse);
      expect(source.lease.isCurrent(), isFalse);
      expect(repo.lastFailure, SupportSourceReadFailure.changed);
      expect(source.lease.isCurrent(), isFalse);
      expect(await repo.revalidate(source, _bound), isFalse);
      expect(repo.lastFailure, SupportSourceReadFailure.changed);
    },
  );

  test(
    'clock is an exact complete saved tuple, not a synthesized partial clock',
    () async {
      for (final entry in {
        'world:time': '12:00',
        'world:date': '2026-10-26',
        'world:day': '4',
      }.entries) {
        await f.db.customStatement(
          'INSERT INTO tracker_rows(session_id,name,value,scope) VALUES(?,?,?,?)',
          [_session, entry.key, entry.value, 'ledger'],
        );
      }
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.ledgerState, _session),
        _bound,
      ))!;
      final scope = repo.approvalScope(source)!;
      final roots = await repo.contents(source, scope, null, null, _bound);
      final records = await repo.contents(
        source,
        scope,
        roots.items.single.selection,
        null,
        _bound,
      );
      final tuple = await repo.read(
        source,
        scope,
        nav.ReadQuery(records.items.first.selection, 0, 0),
        _bound,
      );
      expect(tuple.items.single.payload, {
        'time': '12:00',
        'date': '2026-10-26',
        'day': '4',
      });
      expect(tuple.items.single.binding.evidence.range, isNull);
    },
  );

  test(
    'search selectors and raw-capture digest cannot be forged or transferred',
    () async {
      await _index(f);
      await _index(f, 'synthetic-branch');
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, _session),
        _bound,
      ))!;
      final scope = repo.approvalScope(source)!;
      final selected = (await repo.search(
        source,
        scope,
        'Synthetic second',
        null,
        null,
        _bound,
      )).items.single;
      final run = nav.RunContext(
        Object(),
        'synthetic-private',
        const nav.Recipient('p', 'c', 'openai', 'm'),
      );
      final grant = nav.NativeGrant(
        run: run,
        source: source.key,
        snapshot: source.snapshot,
        scope: scope,
        disclosureBytes: 65536,
        lease: _Approval(repo),
      );
      nav.ProvenanceEntry entry({int end = 3}) => nav.ProvenanceEntry(
        run: run,
        source: source,
        grant: grant,
        operation: 'astoria_source_read',
        argumentsJson: '{}',
        exactWireJson: '{}',
        exactEnvelopeJson: '{}',
        projection: const nav.ProjectionStamp('synthetic-projection', 0),
        extents: [
          nav.DisclosedExtent(
            selected.selection,
            selected.binding,
            startScalar: 0,
            endScalar: end,
          ),
        ],
      );
      final original = entry();
      final digest = repo.privateDigestFor(original);
      expect(digest, isNotNull);
      expect(repo.nativeIdsFor(original), ['roleplay-b']);
      expect(repo.privateDigestFor(entry(end: 4)), isNot(digest));
      expect(_repo(f).privateDigestFor(original), isNull);
      final foreign = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, 'synthetic-branch'),
        _bound,
      ))!;
      await expectLater(
        repo.read(
          foreign,
          repo.approvalScope(foreign)!,
          nav.ReadQuery(selected.selection, 0, 0),
          _bound,
        ),
        throwsA(isA<SupportSourceReadException>()),
      );
    },
  );

  test(
    'Studio locked/unknown cleaner fields never become admitted saved text',
    () async {
      await f.db.customStatement(
        'INSERT INTO studio_preset_rows(preset_id,name,blocks_json) VALUES(?,?,?)',
        [
          'locked',
          'Local title',
          jsonEncode([
            {
              'id': 'locked',
              'kind': 'custom_text',
              'content': 'needle',
              'locked': true,
            },
          ]),
        ],
      );
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.studioPreset, 'locked'),
        _bound,
      ))!;
      await expectLater(
        _searchAll(repo, source, 'needle'),
        throwsA(isA<SupportSourceReadException>()),
      );
      expect(repo.lastFailure, SupportSourceReadFailure.locked);
      expect(source.lease.isCurrent(), isFalse);
      await f.db.customStatement(
        'INSERT INTO studio_preset_rows(preset_id,name,runtime_settings_json) VALUES(?,?,?)',
        [
          'unknown',
          'Local title',
          '{"cleaner":{"postCleanerExtraRequestParameters":[{"name":"needle"}]}}',
        ],
      );
      final next = _repo(f);
      final unknown = (await next.observe(
        const nav.SourceKey(nav.SourceDomain.studioPreset, 'unknown'),
        _bound,
      ))!;
      await expectLater(
        _searchAll(next, unknown, 'needle'),
        throwsA(isA<SupportSourceReadException>()),
      );
      expect(next.lastFailure, SupportSourceReadFailure.unsupportedFormat);
    },
  );

  test(
    'unpaired Unicode scalar inside original JSON TEXT is refused on approved read',
    () async {
      await f.replaceRoleplayJson(
        r'[{"id":"scalar","role":"user","content":"\ud800"}]',
      );
      final result = await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => true,
      );
      expect(result.state, HistoryIndexMaintenanceState.unsupported);
      final repo = _repo(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, _session),
        _bound,
      ))!;
      expect(repo.approvalScope(source), isNull);
    },
  );

  test('external connection mutation uses actual data_version', () async {
    final repo = _repo(f);
    final source = (await repo.observe(
      const nav.SourceKey(nav.SourceDomain.game, _session),
      _bound,
    ))!;
    final external = sqlite.sqlite3.open(f.sourcePath);
    try {
      external.execute(
        'UPDATE chat_sessions SET draft = ? WHERE session_id = ?',
        ['foreign', _session],
      );
    } finally {
      external.close();
    }
    expect(await repo.revalidate(source, _bound), isFalse);
    expect(source.lease.isCurrent(), isFalse);
  });

  test('unattested +1 or +2 is never own provenance advancement', () async {
    final encrypted = await f.encrypt(
      'synthetic provenance',
      'support_context_blocks',
      'own',
      SupportTextContextFixture.supportId,
      'summary_ciphertext',
    );
    final repo = _repo(f);
    final source = (await repo.observe(
      const nav.SourceKey(nav.SourceDomain.game, _session),
      _bound,
    ))!;
    await f.db
        .into(f.db.supportContextBlocks)
        .insert(
          SupportContextBlocksCompanion.insert(
            id: 'own',
            sessionId: SupportTextContextFixture.supportId,
            startMessageId: 'support-a',
            endMessageId: 'support-b',
            summaryCiphertext: encrypted,
          ),
        );
    // No attestation constructor exists. A generic single-row INSERT cannot be
    // passed to the advance seam; it is detected as an unrelated source fence.
    expect(await repo.revalidate(source, _bound), isFalse);
    expect(source.lease.isCurrent(), isFalse);
    final other = _repo(f);
    final observed = (await other.observe(
      const nav.SourceKey(nav.SourceDomain.game, _session),
      _bound,
    ))!;
    await f.db.customStatement(
      'UPDATE chat_sessions SET draft = ? WHERE session_id = ?',
      ['one', _session],
    );
    await f.db.customStatement(
      'UPDATE chat_sessions SET draft = ? WHERE session_id = ?',
      ['two', _session],
    );
    expect(await other.revalidate(observed, _bound), isFalse);
    expect(observed.lease.isCurrent(), isFalse);
  });

  test(
    'Stop is checked at SQL awaits and cannot revive the original owner',
    () async {
      var checks = 0, current = true;
      final repo = _repo(
        f,
        current: () {
          checks++;
          return current && checks < 9;
        },
      );
      await expectLater(
        repo.observe(
          const nav.SourceKey(nav.SourceDomain.game, _session),
          _bound,
        ),
        throwsA(isA<SupportSourceReadException>()),
      );
      current = true;
      await expectLater(
        repo.discover(nav.SourceDomain.game, null, null, _bound),
        throwsA(isA<SupportSourceReadException>()),
      );
    },
  );

  test(
    'strict duplicate-key/unknown shape and malformed variation fail closed',
    () async {
      await f.replaceRoleplayJson(
        '[{"id":"bad","role":"assistant","content":"one",'
        '"content":"two","swipeId":0,"agentSwipeId":0}]',
      );
      expect(
        (await f.db.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
        )).state,
        HistoryIndexMaintenanceState.unsupported,
      );
      await f.replaceRoleplay([
        {...SupportTextContextFixture.message('bad'), 'agentSwipeId': 99},
      ]);
      expect(
        (await f.db.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
        )).state,
        HistoryIndexMaintenanceState.unsupported,
      );
      await f.db.customStatement(
        'INSERT INTO memory_book_rows(session_id,entries_json) VALUES(?,?)',
        [_session, '[{"id":"entry","content":"needle","status":"invented"}]'],
      );
      final repo = _repo(f);
      final memory = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.memory, _session),
        _bound,
      ))!;
      await expectLater(
        _searchAll(repo, memory, 'needle'),
        throwsA(isA<SupportSourceReadException>()),
      );
    },
  );
}

final class _Owner implements nav.OwnerPort {
  @override
  bool isOriginalOwnerCurrent(nav.RunContext run) => true;
}

final class _Approval implements nav.ApprovalPort, nav.ApprovalLease {
  _Approval(this.repo);
  final SupportSourceNavigationRepo repo;
  @override
  bool isCurrent() => true;
  @override
  Future<nav.NativeGrant?> request(nav.ApprovalRequest request) async =>
      nav.NativeGrant(
        run: request.run,
        source: request.source.key,
        snapshot: request.source.snapshot,
        scope: repo.approvalScope(request.source)!,
        disclosureBytes: request.maximumDisclosureBytes,
        lease: this,
      );
}

final class _Projection implements nav.ProjectionPort {
  static const stamp = nav.ProjectionStamp('synthetic-projection', 0);
  @override
  Future<nav.ProjectedRecord> project(nav.DataRecord record) async =>
      nav.ProjectedRecord(record.payload, stamp);
  @override
  Future<nav.ProjectionStamp> currentStamp() async => stamp;
  @override
  Future<nav.ProjectedWire> wire(nav.WireCandidate candidate) async =>
      nav.ProjectedWire(candidate, candidate.wire, stamp);
}

/// Engine-shape test port ONLY; not a claim of durable native host provenance.
final class _Capture implements nav.ProvenancePort {
  _Capture(this.repo);
  final SupportSourceNavigationRepo repo;
  final digests = <String?>[];
  @override
  Future<nav.ProvenanceReceipt> append(nav.ProvenanceEntry entry) async {
    final digest = repo.privateDigestFor(entry);
    digests.add(digest);
    expect(repo.nativeIdsFor(entry)!.length, lessThanOrEqualTo(16));
    return nav.ProvenanceReceipt(entry, durableEncrypted: digest != null);
  }
}
