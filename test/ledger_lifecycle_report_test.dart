import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_lifecycle_report_repo.dart';
import 'package:glaze_flutter/core/models/ledger_commitment_state.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  late Directory scratch;
  late File file;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    scratch = await Directory.systemTemp.createTemp('ledger-lifecycle-');
    file = File('${scratch.path}${Platform.pathSeparator}fixture.db');
  });
  tearDown(() => scratch.delete(recursive: true));

  Future<void> seed(List<CharacterKnowledgeFactRowsCompanion> facts) async {
    final db = AppDatabase.forTesting(NativeDatabase(file));
    try {
      await db.batch(
        (batch) => batch.insertAll(db.characterKnowledgeFactRows, facts),
      );
    } finally {
      await db.close();
    }
  }

  Map<String, Object?> read({String session = 'chat', int limit = 100}) =>
      const LedgerLifecycleReportRepo().read(
        databasePath: file.path,
        sessionId: session,
        rowLimit: limit,
      );

  test(
    'reports exact provenance duplicates and linked commitment states without writing',
    () async {
      await seed([
        _fact('duplicate-a'),
        _fact('duplicate-b'),
        _fact(
          'old',
          kind: 'commitment',
          scope: 'commitment:return-key',
          predicate: 'open',
          state: 'superseded',
        ),
        _fact(
          'new',
          kind: 'commitment',
          scope: 'commitment:return-key',
          predicate: 'fulfilled',
          previous: 'old',
          message: 'later',
        ),
        _fact(
          'legacy',
          kind: 'commitment',
          predicate: 'promised',
          object: 'private fixture prose; later cancelled',
          state: 'retracted',
        ),
        _fact(
          'malformed-state',
          kind: 'commitment',
          scope: 'commitment:separate',
          predicate: 'Fulfilled',
        ),
        _fact('other-session', session: 'other'),
      ]);
      final before = file.readAsBytesSync();
      final report = read();
      expect(report['status'], 'complete');
      expect(report['scannedRows'], 6);
      expect(report['rowStates'], {
        'active': 4,
        'superseded': 1,
        'retracted': 1,
      });
      expect(report['unresolvedCommitments'], 2);
      expect(report['exactDuplicates'], [
        containsPair('factIds', ['duplicate-a', 'duplicate-b']),
      ]);
      expect(report['explicitReplacements'], [
        allOf(
          containsPair('previousFactId', 'old'),
          containsPair('replacementFactId', 'new'),
        ),
      ]);
      final commitmentRows = (report['commitments'] as List)
          .cast<Map<String, Object?>>();
      final states = {for (final row in commitmentRows) row['factId']: row};
      expect(states['old'], containsPair('commitmentState', 'open'));
      expect(states['new'], containsPair('commitmentState', 'fulfilled'));
      expect(
        states['malformed-state'],
        containsPair('commitmentState', 'unknown'),
      );
      expect(states['old']!['commitmentId'], states['new']!['commitmentId']);
      expect(jsonEncode(report), isNot(contains('private fixture prose')));
      expect(read(), report);
      expect(read(session: 'other')['exactDuplicates'], isEmpty);
      expect(file.readAsBytesSync(), before);
      final check = sqlite3.open(file.path, mode: OpenMode.readOnly);
      try {
        expect(check.select('PRAGMA quick_check').single.values.single, 'ok');
      } finally {
        check.close();
      }
    },
  );

  test(
    'declines ambiguous lineage, similar text and incomplete histories',
    () async {
      await seed([
        _fact('first'),
        _fact('second', message: 'separate-evidence'),
        _fact('capitalized', object: 'Private fixture prose'),
        _fact('root', state: 'superseded', scope: 'ambiguous'),
        _fact('fork-a', scope: 'ambiguous', previous: 'root'),
        _fact(
          'fork-b',
          scope: 'ambiguous',
          previous: 'root',
          state: 'retracted',
        ),
        _fact(
          'foreign-root',
          session: 'other',
          state: 'superseded',
          scope: 'foreign',
        ),
        _fact('foreign-child', scope: 'foreign', previous: 'foreign-root'),
        _fact(
          'cycle-a',
          scope: 'cycle',
          previous: 'cycle-b',
          state: 'superseded',
        ),
        _fact(
          'cycle-b',
          scope: 'cycle',
          previous: 'cycle-a',
          state: 'superseded',
        ),
        _fact('cycle-leaf', scope: 'cycle', previous: 'cycle-b'),
        _fact('different-slot', scope: 'unrelated', previous: 'root'),
        _fact('invalid-state', state: 'legacy'),
        _fact('duplicate-a', scope: 'mixed'),
        _fact('duplicate-b', scope: 'mixed'),
        _fact('competing', scope: 'mixed', message: 'separate-evidence'),
      ]);
      final report = read();
      expect(report['exactDuplicates'], isEmpty);
      expect(report['explicitReplacements'], isEmpty);
      expect(report['rowStates'], containsPair('unknown', 1));
      expect(read(limit: 1), {
        'version': 1,
        'status': 'row_limit_exceeded',
        'rowLimit': 1,
      });
    },
  );

  test('missing file cannot be created by a report', () {
    expect(read, throwsA(isA<SqliteException>()));
    expect(file.existsSync(), isFalse);
  });

  test('commitment vocabulary requires the explicit key and exact state', () {
    for (final state in LedgerCommitmentState.values) {
      expect(
        LedgerCommitmentState.readExplicit(
          scopeKey: 'commitment:return-key',
          predicate: state.name,
        ),
        (id: 'return-key', state: state),
      );
    }
    expect(
      LedgerCommitmentState.readExplicit(scopeKey: '', predicate: 'cancelled'),
      isNull,
    );
    expect(
      LedgerCommitmentState.readExplicit(
        scopeKey: 'commitment:return-key\n',
        predicate: 'open',
      ),
      isNull,
    );
  });
}

CharacterKnowledgeFactRowsCompanion _fact(
  String id, {
  String session = 'chat',
  String state = 'active',
  String? previous,
  String kind = 'knowledge',
  String scope = '',
  String predicate = 'knows',
  String object = 'private fixture prose',
  String message = 'source',
}) => CharacterKnowledgeFactRowsCompanion.insert(
  id: id,
  chatSessionId: session,
  knowerKey: 'keeper',
  subjectKey: 'guest',
  factClass: kind,
  scopeKey: Value(scope),
  predicate: predicate,
  object: object,
  epistemicState: 'confirmed',
  sourceMessageId: Value(message),
  lifecycle: Value(state),
  supersedesId: Value(previous),
);
