import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/history_source_index_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/support_source_text_repo.dart';
import 'package:glaze_flutter/core/db/native_history/history_index_schema.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/support/source_navigation.dart' as nav;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'helpers/support_source_text_native_fixture.dart';
import 'helpers/support_text_context_fixture.dart';

// MAIN owns sequential execution of these synthetic native checks. No runtime
// database, provider, environment, vault, socket or app-launch access is used.
const _session = SupportTextContextFixture.roleplayId;
const _bound = nav.WorkBound();
SupportSourceNavigationRepo _navigation(SupportSourceTextNativeFixture f) =>
    SupportSourceNavigationRepo(
      boundary: SupportSourceTextRepo(
        db: f.db,
        cipher: f.cipher,
        currentRedactor: () => f.redactor,
      ),
      isCurrent: () => true,
    );

void main() {
  late SupportSourceTextNativeFixture f;
  setUp(() async {
    f = SupportSourceTextNativeFixture();
    await f.initialize();
    await f.seed();
  });
  tearDown(() => f.close());

  test(
    'row-backed history builds and invalidates through native worker',
    () async {
      final chats = ChatRepo(f.db);
      const session = ChatSession(
        id: 'row-history',
        characterId: 'row-character',
        sessionIndex: 0,
        messages: [
          ChatMessage(id: 'row-user', role: 'user', content: 'first'),
          ChatMessage(
            id: 'row-assistant',
            role: 'assistant',
            content: 'second',
          ),
        ],
      );
      expect(await chats.insertIfAbsent(session), isTrue);

      final built = await f.db.historySourceIndex.maintain(
        sessionId: session.id,
        isCurrent: () => true,
      );
      expect(built.state, HistoryIndexMaintenanceState.ready);
      expect(built.candidates, 2);

      await chats.mutateMessage(
        sessionId: session.id,
        messageId: 'row-assistant',
        updatedAt: 2,
        mutate: (message) => message.copyWith(content: 'changed'),
      );
      expect(
        (await f.db.historySourceIndex.observe(session.id))['status'],
        'incomplete',
      );
      final rebuilt = await f.db.historySourceIndex.maintain(
        sessionId: session.id,
        isCurrent: () => true,
      );
      expect(rebuilt.state, HistoryIndexMaintenanceState.ready);
      final units = await f.db
          .customSelect(
            'SELECT raw_json FROM history_message_units '
            'WHERE session_id=? ORDER BY native_order',
            variables: [Variable.withString(session.id)],
          )
          .get();
      expect(units.length, 2);
      expect(units.last.read<String>('raw_json'), contains('changed'));
    },
  );

  test(
    'migration 137 -> 139 preserves exact canonical bytes; production worker seam',
    () async {
      const original =
          '[ \n {"id":"a","role":"user","content":"😀 \\u0061","unknown":[1,true]} ] \t';
      await f.replaceRoleplayJson(original);
      for (final name in historyIndexTriggers.keys) {
        await f.db.customStatement('DROP TRIGGER $name');
      }
      for (final name in sourceNavigationIndexes.keys) {
        await f.db.customStatement('DROP INDEX $name');
      }
      for (final table in [
        'history_message_units',
        'history_source_generations',
        'history_index_clock',
      ]) {
        await f.db.customStatement('DROP TABLE $table');
      }
      await f.db.customStatement('PRAGMA user_version=137');
      await f.db.close();
      final migrated = AppDatabase.fixedNativeFile(File(f.sourcePath));
      try {
        await migrated.customSelect('SELECT 1').get();
        expect(migrated.schemaVersion, 149);
        expect(migrated.allTables.length, 77);
        final before =
            (await migrated
                    .customSelect(
                      'SELECT messages_json FROM chat_sessions WHERE session_id=?',
                      variables: [Variable.withString(_session)],
                    )
                    .getSingle())
                .read<String>('messages_json');
        expect(utf8.encode(before), utf8.encode(original));
        expect(
          (await migrated.historySourceIndex.observe(_session))['status'],
          'incomplete',
        );
        final result = await migrated.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
        );
        expect(result.state, HistoryIndexMaintenanceState.ready);
        expect(
          (await migrated.historySourceIndex.observe(_session))['status'],
          'ready',
        );
        final after =
            (await migrated
                    .customSelect(
                      'SELECT messages_json FROM chat_sessions WHERE session_id=?',
                      variables: [Variable.withString(_session)],
                    )
                    .getSingle())
                .read<String>('messages_json');
        expect(utf8.encode(after), utf8.encode(original));
      } finally {
        await migrated.close();
      }
    },
  );

  for (final eightColumns in [true, false]) {
    test(
      'migration 138 ${eightColumns ? 'eight' : 'twelve'} columns -> 139 preserves canonical bytes and requires owned maintenance',
      () async {
        const original =
            '[ \n {"id":"anchor","role":"assistant","content":"😀 \\u0061","unknown":{"keep":true}} ] \t';
        await f.replaceRoleplayJson(original);
        final built = await f.db.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
        );
        expect(built.state, HistoryIndexMaintenanceState.ready);
        // Keep a real tombstone and its original incarnation through the upgrade.
        f.handle.execute('INSERT INTO characters(char_id,name) VALUES (?,?)', [
          'migration-tombstone-character',
          'Synthetic tombstone',
        ]);
        f.handle.execute(
          'INSERT INTO chat_sessions(session_id,character_id,session_index,messages_json) VALUES (?,?,?,?)',
          ['migration-tombstone', 'migration-tombstone-character', 0, '[]'],
        );
        f.handle.execute('DELETE FROM chat_sessions WHERE session_id=?', [
          'migration-tombstone',
        ]);
        if (eightColumns) {
          // Actual delivered eight-column cache, not missing generated Dart.
          // Strip authenticated metadata from the real local worker's units;
          // cached rows/ready/checkpoints must not become trusted by migration.
          f.handle.execute('''CREATE TEMP TABLE legacy_units AS SELECT
            session_id,incarnation,revision,native_order,active_ordinal,
            message_id,raw_json,integrity FROM history_message_units''');
          f.handle.execute('DROP TABLE history_message_units');
          f.handle.execute('''CREATE TABLE history_message_units (
            session_id TEXT NOT NULL, incarnation INTEGER NOT NULL,
            revision INTEGER NOT NULL, native_order INTEGER NOT NULL,
            active_ordinal INTEGER, message_id TEXT NOT NULL,
            raw_json TEXT NOT NULL CHECK(octet_length(raw_json)<=65536),
            integrity TEXT NOT NULL,
            PRIMARY KEY(session_id,incarnation,revision,native_order))''');
          f.handle.execute(
            'INSERT INTO history_message_units SELECT * FROM legacy_units',
          );
          f.handle.execute('DROP TABLE legacy_units');
          for (final suffix in ['active', 'identity']) {
            f.handle.execute(
              'CREATE UNIQUE INDEX idx_history_units_$suffix ON history_message_units '
              '(session_id,incarnation,revision,${suffix == 'active' ? 'active_ordinal' : 'message_id'})',
            );
          }
          for (final statement in historyIndexTriggers.values) {
            f.handle.execute(statement);
          }
        }
        final generations = f.handle
            .select(
              'SELECT * FROM history_source_generations ORDER BY session_id',
            )
            .map((row) => Map<String, Object?>.from(row))
            .toList();
        final clock = f.handle
            .select('SELECT incarnation FROM history_index_clock WHERE id=1')
            .single['incarnation'];
        final units = f.handle
            .select(
              'SELECT * FROM history_message_units ORDER BY session_id,native_order',
            )
            .map((row) => Map<String, Object?>.from(row))
            .toList();
        expect(units, isNotEmpty);
        f.handle.execute('PRAGMA user_version=138');
        await f.db.close();
        final migrated = AppDatabase.fixedNativeFile(File(f.sourcePath));
        Future<List<int>> canonical() async => utf8.encode(
          (await migrated
                  .customSelect(
                    'SELECT messages_json FROM chat_sessions WHERE session_id=?',
                    variables: [Variable.withString(_session)],
                  )
                  .getSingle())
              .read<String>('messages_json'),
        );
        try {
          await migrated.customSelect('SELECT 1').get();
          expect(migrated.schemaVersion, 149);
          expect(
            (await migrated.customSelect('PRAGMA user_version').getSingle())
                .read<int>('user_version'),
            migrated.schemaVersion,
          );
          expect(migrated.allTables.length, 77);
          expect(
            (await migrated
                    .customSelect(
                      "SELECT count(*) AS n FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%'",
                    )
                    .getSingle())
                .read<int>('n'),
            78, // 77 Drift tables plus the unmanaged publication ticket.
          );
          expect(await canonical(), utf8.encode(original));
          final columns = await migrated
              .customSelect(
                "SELECT name,type FROM pragma_table_info('history_message_units')",
              )
              .get();
          expect(columns, hasLength(12));
          final types = {
            for (final row in columns)
              row.read<String>('name'): row.read<String>('type'),
          };
          expect(types['swipe_id'], 'INTEGER');
          expect(types['agent_swipe_id'], 'INTEGER');
          expect(types['role'], 'TEXT');
          expect(types['anchor_integrity'], 'TEXT');
          expect(
            (await migrated
                    .customSelect(
                      'SELECT incarnation FROM history_index_clock WHERE id=1',
                    )
                    .getSingle())
                .read<int>('incarnation'),
            (clock as int) + 2,
          );
          final after = await migrated
              .customSelect(
                'SELECT * FROM history_source_generations ORDER BY session_id',
              )
              .get();
          expect(after, hasLength(generations.length));
          for (var i = 0; i < after.length; i++) {
            final expected = {
              ...generations[i],
              if (eightColumns) ...{
                'revision': (generations[i]['revision'] as int) + 1,
                'state': 'incomplete',
                'checkpoint': 0,
                'unit_count': 0,
                'active_count': 0,
                'integrity': null,
              },
            };
            expect(after[i].data, expected);
          }
          final cached = await migrated
              .customSelect(
                'SELECT * FROM history_message_units ORDER BY session_id,native_order',
              )
              .get();
          expect(
            cached.map((row) => row.data).toList(),
            eightColumns ? isEmpty : equals(units),
          );
          expect(
            (await migrated.historySourceIndex.observe(_session))['status'],
            'incomplete',
          );
          final result = await migrated.historySourceIndex.maintain(
            sessionId: _session,
            isCurrent: () => true,
          );
          expect(result.state, HistoryIndexMaintenanceState.ready);
          expect(
            (await migrated.historySourceIndex.observe(_session))['status'],
            'ready',
          );
          expect(await canonical(), utf8.encode(original));
        } finally {
          await migrated.close();
        }
      },
    );
  }

  test(
    'missing index refuses; bounded local checkpoint/Stop remains incomplete',
    () async {
      final repo = _navigation(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, _session),
        _bound,
      ))!;
      expect(repo.approvalScope(source), isNull);
      final original = f.handle.select(
        'SELECT messages_json FROM chat_sessions WHERE session_id=?',
        [_session],
      ).single['messages_json'];
      final partial = await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => true,
        maxSteps: 1,
      );
      expect(partial.state, HistoryIndexMaintenanceState.incomplete);
      expect(
        (await f.db.historySourceIndex.observe(_session))['status'],
        'incomplete',
      );
      final resumed = await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => true,
        maxSteps: 1,
      );
      expect(resumed.state, HistoryIndexMaintenanceState.ready);
      final stopped = await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => false,
      );
      expect(stopped.state, HistoryIndexMaintenanceState.incomplete);
      expect(
        f.handle.select(
          'SELECT messages_json FROM chat_sessions WHERE session_id=?',
          [_session],
        ).single['messages_json'],
        original,
      );
      expect(
        (await f.db.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
        )).state,
        HistoryIndexMaintenanceState.ready,
      );
    },
  );

  test(
    'same-size outside-selection DML, eligibility and delete/recreate retire generations',
    () async {
      await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => true,
      );
      final before = await f.db.historySourceIndex.observe(_session);
      final original =
          f.handle.select(
                'SELECT messages_json FROM chat_sessions WHERE session_id=?',
                [_session],
              ).single['messages_json']
              as String;
      final external = sqlite.sqlite3.open(f.sourcePath);
      try {
        external.execute(
          'UPDATE chat_sessions SET messages_json=? WHERE session_id=?',
          [
            original.replaceFirst('Synthetic second', 'Synthetic hidden'),
            _session,
          ],
        );
        final changed = await f.db.historySourceIndex.observe(_session);
        expect(changed['status'], 'incomplete');
        expect(changed['revision'], greaterThan(before['revision'] as int));
        external.execute(
          'UPDATE chat_sessions SET messages_json=? WHERE session_id=?',
          [original, _session],
        );
        final restored = await f.db.historySourceIndex.observe(_session);
        expect(restored['revision'], greaterThan(changed['revision'] as int));
        external.execute('UPDATE characters SET hidden=1 WHERE char_id=?', [
          'synthetic-character',
        ]);
        final ineligible = await f.db.historySourceIndex.observe(_session);
        expect(
          ineligible['revision'],
          greaterThan(restored['revision'] as int),
        );
        external.execute('DELETE FROM chat_sessions WHERE session_id=?', [
          _session,
        ]);
        external.execute(
          'INSERT INTO chat_sessions(session_id,character_id,session_index,messages_json) VALUES(?,?,?,?)',
          [_session, 'synthetic-character', 0, original],
        );
        final recreated = await f.db.historySourceIndex.observe(_session);
        expect(
          recreated['incarnation'],
          greaterThan(before['incarnation'] as int),
        );
        expect(recreated['status'], 'incomplete');
      } finally {
        external.close();
      }
    },
  );

  test(
    'corrupt/deleted derived units and trigger tampering never stay authoritative',
    () async {
      await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => true,
      );
      expect(
        (await f.db.historySourceIndex.observe(_session))['status'],
        'ready',
      );
      await f.db.customStatement(
        'DELETE FROM history_message_units WHERE session_id=? AND native_order=2',
        [_session],
      );
      expect(
        (await f.db.historySourceIndex.observe(_session))['status'],
        'incomplete',
      );
      await f.db.historySourceIndex.maintain(
        sessionId: _session,
        isCurrent: () => true,
      );
      await f.db.customStatement('DROP TRIGGER history_source_update');
      expect(
        (await f.db.historySourceIndex.observe(_session))['status'],
        'incomplete',
      );
      final original = f.handle.select(
        'SELECT messages_json FROM chat_sessions WHERE session_id=?',
        [_session],
      ).single['messages_json'];
      expect(original, isNotNull);
    },
  );

  test(
    'malformed, duplicate and oversized histories are preserved and honestly unsupported',
    () async {
      for (final original in [
        '[',
        r'[{"id":"a","id":"b","role":"user","content":"x"}]',
        '[{"id":"a","role":"user","content":"x"},{"id":"a","role":"user","content":"y"}]',
        jsonEncode([
          {'id': 'huge', 'role': 'user', 'content': 'x' * 65536},
        ]),
      ]) {
        await f.replaceRoleplayJson(original);
        final result = await f.db.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
        );
        expect(
          result.state,
          HistoryIndexMaintenanceState.unsupported,
          reason: original.length.toString(),
        );
        expect(
          (await f.db.historySourceIndex.observe(_session))['status'],
          'incomplete',
        );
        expect(
          f.handle.select(
            'SELECT messages_json FROM chat_sessions WHERE session_id=?',
            [_session],
          ).single['messages_json'],
          original,
        );
      }
    },
  );

  test(
    'ready distant units use exact address index and bounded row payload, not canonical cell offsets',
    () async {
      await f.replaceRoleplay(
        List.generate(
          1000,
          (i) => {'id': 'm-$i', 'role': 'user', 'content': 'record $i'},
        ),
      );
      expect(
        (await f.db.historySourceIndex.maintain(
          sessionId: _session,
          isCurrent: () => true,
          maxSteps: 512,
        )).state,
        HistoryIndexMaintenanceState.ready,
      );
      final plan = f.handle.select(
        'EXPLAIN QUERY PLAN SELECT raw_json FROM history_message_units '
        'INDEXED BY idx_history_units_active WHERE session_id=? AND incarnation=? AND revision=? AND active_ordinal=?',
        [_session, 1, 1, 999],
      );
      expect(
        jsonEncode(plan.map((r) => Map<String, Object?>.from(r)).toList()),
        contains('SEARCH'),
      );
      expect(
        jsonEncode(plan.map((r) => Map<String, Object?>.from(r)).toList()),
        contains('idx_history_units_active'),
      );
      final size =
          f.handle
                  .select(
                    'SELECT max(octet_length(raw_json)) AS n FROM history_message_units',
                  )
                  .single['n']
              as int;
      expect(size, lessThanOrEqualTo(65536));
      final repo = _navigation(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.game, _session),
        _bound,
      ))!;
      final scope = repo.approvalScope(source)!;
      final tail = nav.FrozenScope.messages(
        nav.ActiveRange(scope.messages!.end, scope.messages!.end),
      );
      final page = await repo.contents(source, tail, null, null, _bound);
      final read = await repo.read(
        source,
        tail,
        nav.ReadQuery(page.items.single.selection, 0, 0),
        _bound,
      );
      expect(read.items.single.payload, 'record 999');
      expect(read.candidatesExamined, 1);
    },
  );

  test(
    'non-game owner keysets exclude unrelated and filtered rows before bounded authored reads',
    () async {
      await f.db.transaction(() async {
        for (var i = 0; i < 1200; i++) {
          await f.db.customStatement(
            'INSERT INTO tracker_rows(session_id,name,value,scope) VALUES(?,?,?,?)',
            ['synthetic-branch', 'other-$i', 'UNRELATED_OWNER', 'ledger'],
          );
        }
        for (var i = 0; i < 100; i++) {
          await f.db.customStatement(
            'INSERT INTO tracker_rows(session_id,name,value,scope) VALUES(?,?,?,?)',
            [_session, 'canon_$i', 'EXCLUDED_CANON', 'ledger'],
          );
        }
        await f.db.customStatement(
          'INSERT INTO tracker_rows(session_id,name,value,scope) VALUES(?,?,?,?)',
          [_session, 'scene.location', 'native tracker needle', 'ledger'],
        );
      });
      final plan = jsonEncode(
        f.handle
            .select(
              'EXPLAIN QUERY PLAN SELECT rowid FROM tracker_rows '
              'INDEXED BY idx_navigation_tracker_rows_owner WHERE session_id=? AND rowid>? ORDER BY rowid LIMIT 1',
              [_session, 0],
            )
            .map((r) => Map<String, Object?>.from(r))
            .toList(),
      );
      expect(plan, contains('SEARCH'));
      expect(plan, isNot(contains('USE TEMP B-TREE')));
      final repo = _navigation(f);
      final source = (await repo.observe(
        const nav.SourceKey(nav.SourceDomain.ledgerState, _session),
        _bound,
      ))!;
      final result = await repo.search(
        source,
        repo.approvalScope(source)!,
        'native tracker needle',
        null,
        null,
        _bound,
      );
      expect(result.items.single.payload, 'native tracker needle');
      expect(result.candidatesExamined, greaterThanOrEqualTo(100));
      expect(result.candidatesExamined, lessThanOrEqualTo(4096));
      expect(
        jsonEncode(result.items.map((r) => r.payload).toList()),
        isNot(contains('EXCLUDED_CANON')),
      );
      expect(
        jsonEncode(result.items.map((r) => r.payload).toList()),
        isNot(contains('UNRELATED_OWNER')),
      );
    },
  );
}
