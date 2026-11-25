// Skipped unless ASTORIA_ALL_CHATS_REHEARSAL_DB names a disposable database
// copy. It runs the same pass the "move every chat" answer starts in the app.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/features/chat/services/all_chats_migration.dart';

import 'ledger_rehearsal.dart';

void main() {
  final path = Platform.environment['ASTORIA_ALL_CHATS_REHEARSAL_DB'];
  test(
    'move every chat in one pass in a disposable copy',
    () async {
      final file = File(path!);
      var db = AppDatabase.fixedNativeFile(file);
      final bytesBefore = file.lengthSync();
      final before = await evidenceDigest(db);
      final migration = AllChatsMigration(db);
      final pendingBefore = await migration.pending();

      final watch = Stopwatch()..start();
      final phaseMs = <String, int>{};
      var lastTick = 0;
      var lastPhase = '';
      void tick(String phase) {
        final now = watch.elapsedMilliseconds;
        phaseMs[lastPhase] = (phaseMs[lastPhase] ?? 0) + now - lastTick;
        lastTick = now;
        lastPhase = phase;
      }

      final report = await migration.run(
        shouldPause: () => false,
        migrateMessages: true,
        migrateLedger: true,
        onProgress: (progress) => tick(progress.phase.name),
      );
      tick('end');
      final runMs = watch.elapsedMilliseconds;
      final pendingAfter = await migration.pending();
      final after = await evidenceDigest(db);
      await db.close();

      // A fresh connection must read the same evidence through the new storage.
      db = AppDatabase.fixedNativeFile(file);
      final reopened = await evidenceDigest(db);
      final quick = (await db.customSelect('PRAGMA quick_check').getSingle())
          .read<String>('quick_check');
      final free = (await db.customSelect('PRAGMA freelist_count').getSingle())
          .read<int>('freelist_count');
      await db.close();

      // Counts, sizes and timings only; no identifiers or payloads.
      // ignore: avoid_print
      print(
        'ASTORIA_ALL_CHATS_REHEARSAL ${jsonEncode({
          'pending_before': {'chats': pendingBefore.chats, 'ledgers': pendingBefore.ledgers},
          'pending_after': {'chats': pendingAfter.chats, 'ledgers': pendingAfter.ledgers},
          'report': {'chats': report.chats, 'ledgers': report.ledgers, 'failures': report.failures, 'paused': report.paused},
          'file_before': bytesBefore,
          'file_after': file.lengthSync(),
          'freelist_pages_after': free,
          'run_ms': runMs,
          'phase_ms': phaseMs,
          'quick_check': quick,
          'evidence_equal': before == after,
          'evidence_equal_reopened': before == reopened,
        })}',
      );
      expect(report.failures, 0);
      expect(report.paused, isFalse);
      expect((pendingAfter.chats, pendingAfter.ledgers), (0, 0));
      expect(quick, 'ok');
      expect(after, before);
      expect(reopened, before);
    },
    skip: path == null,
    timeout: const Timeout(Duration(minutes: 90)),
  );
}
