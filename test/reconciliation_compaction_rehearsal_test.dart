import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';

void main() {
  final directory = Platform.environment['ASTORIA_RECONCILIATION_REHEARSAL'];
  test(
    'compact one large session in a disposable database copy',
    () async {
      final file = File('$directory/reconciliation-rehearsal-copy.db');
      expect(await file.exists(), isTrue);
      var db = AppDatabase.forTesting(NativeDatabase.createInBackground(file));
      addTearDown(() => db.close());
      final target = await db.customSelect('''
      SELECT session_id FROM ledger_reconciliation_effects
      GROUP BY session_id ORDER BY sum(length(CAST(before_knowledge_json AS BLOB)) +
        length(CAST(after_knowledge_json AS BLOB))) DESC LIMIT 1
    ''').getSingle();
      final session = target.read<String>('session_id');
      var repo = LedgerReconciliationRunRepo(db);
      final expected = <String, (String, String, String)>{};
      for (final run in await repo.readPhysicalSession(session)) {
        final effect = await repo.readEffect(run.id);
        if (effect != null) {
          expected[run.id] = (
            effect.beforeStateHash,
            effect.afterStateHash,
            effect.effectsHash,
          );
        }
      }
      expect(expected, isNotEmpty);
      final watch = Stopwatch()..start();
      var count = 0;
      while (await repo.stageNextReconciliationEffect(session)) {
        count++;
      }
      final stageMs = watch.elapsedMilliseconds;
      watch.reset();
      var verifyMs = 0;
      expect(
        await repo.publishStagedReconciliation(
          session,
          onVerified: () async {
            verifyMs = watch.elapsedMilliseconds;
            watch.reset();
          },
        ),
        isTrue,
      );
      final publishMs = watch.elapsedMilliseconds;
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase.createInBackground(file));
      repo = LedgerReconciliationRunRepo(db);
      for (final run in await repo.readPhysicalSession(session)) {
        final effect = await repo.readEffect(run.id);
        final hashes = expected.remove(run.id);
        if (hashes == null) {
          expect(effect, isNull);
        } else {
          expect((
            effect!.beforeStateHash,
            effect.afterStateHash,
            effect.effectsHash,
          ), hashes);
          expect(
            repo.validateEffectRow(run, effect),
            isA<ReconciliationEffectValid>(),
          );
        }
      }
      expect(expected, isEmpty);
      // No session identifiers or private payloads leave the rehearsal.
      // ignore: avoid_print
      print(
        'reconciliation rehearsal: runs=$count stage_ms=$stageMs verify_ms=$verifyMs publish_ms=$publishMs',
      );
    },
    skip: directory == null,
    timeout: const Timeout(Duration(minutes: 15)),
  );
}
