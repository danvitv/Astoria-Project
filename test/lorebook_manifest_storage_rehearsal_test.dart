import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/lorebook_manifest_storage.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/ext_blocks_sync_stores.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/reconciliation_manifest_index.dart';

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

/// Opt-in real-file rehearsal of lorebook manifest storage. The file is a
/// disposable copy: opening it migrates the schema and the pass rewrites the
/// manifest rows. Prints sizes, counts and timings only, never entry text.
void main() {
  final path = Platform.environment['ASTORIA_MANIFEST_REHEARSAL_DB'];
  test(
    'compacts every stored manifest of a database copy',
    () async {
      final file = File(path!);
      final bytesAtStart = file.lengthSync();
      final db = AppDatabase.forTesting(NativeDatabase.createInBackground(file));
      addTearDown(db.close);
      await db.customSelect('SELECT 1').get();
      final storage = LorebookManifestStorage(db);

      Future<int> scalar(String sql) async =>
          (await db.customSelect(sql).getSingle()).read<int>('n');

      Future<int> payload(String table, String column) => scalar(
        'SELECT coalesce(sum(length(CAST($column AS BLOB))), 0) AS n '
        'FROM $table',
      );

      /// Digest of every stored payload by row identity, read in small pages.
      Future<Map<String, String>> digests(
        String table,
        String column, {
        bool entries = false,
      }) async {
        final result = <String, String>{};
        var cursor = 0;
        while (true) {
          final rows = await db
              .customSelect(
                'SELECT rowid AS source_rowid, session_id, message_id, '
                'swipe_id, agent_swipe_id, ${entries ? 'entry_order, ' : ''}'
                '$column AS payload '
                'FROM $table WHERE rowid > ? ORDER BY rowid LIMIT 40',
                variables: [Variable.withInt(cursor)],
              )
              .get();
          if (rows.isEmpty) break;
          for (final row in rows) {
            cursor = row.read<int>('source_rowid');
            result[
                '${row.read<String>('session_id')}\u001f'
                '${row.read<String>('message_id')}\u001f'
                '${row.read<int>('swipe_id')}\u001f'
                '${row.read<int>('agent_swipe_id')}'
                '${entries ? '\u001f${row.read<int>('entry_order')}' : ''}'] =
                _digest(row.read<String>('payload'));
          }
        }
        return result;
      }

      String manifestKey(String sessionId, String messageId, int swipeId,
              int agentSwipeId) =>
          '$sessionId\u001f$messageId\u001f$swipeId\u001f$agentSwipeId';

      Future<int> freePages() async => (await db
              .customSelect('PRAGMA freelist_count')
              .getSingle())
          .read<int>('freelist_count');

      Future<int> count(String sql) => scalar(sql);

      final version = (await db.customSelect('PRAGMA user_version').getSingle())
          .read<int>('user_version');
      final manifests = await count('SELECT count(*) AS n FROM lorebook_use_manifests');
      final evidences = await count(
          'SELECT count(*) AS n FROM lorebook_use_manifest_entries');
      final payloadBefore = await payload('lorebook_use_manifests', 'manifest_json') +
          await payload('lorebook_use_manifest_entries', 'evidence_json') +
          await payload('lorebook_entry_snapshots', 'heavy_json');
      final freeBefore = await freePages();

      var watch = Stopwatch()..start();
      final manifestBefore =
          await digests('lorebook_use_manifests', 'manifest_json');
      final evidenceBefore = await digests(
        'lorebook_use_manifest_entries',
        'evidence_json',
        entries: true,
      );
      final baselineMs = watch.elapsedMilliseconds;

      // What every session publishes, before the rewrite.
      final store = ReconciliationStateSyncStore(db);
      final index = ReconciliationManifestIndex(db);
      watch = Stopwatch()..start();
      final sessionIds = await store.getAllSessionIds();
      final fingerprints = <String, String?>{};
      for (final sessionId in sessionIds) {
        fingerprints[sessionId] =
            (await store.fingerprintBySessionId(sessionId))?.hash;
      }
      final indexStart = await index.refresh();
      final publishMs = watch.elapsedMilliseconds;

      watch = Stopwatch()..start();
      var longest = 0;
      var lastTick = watch.elapsedMilliseconds;
      final result = await storage.compactStored(
        shouldPause: () => false,
        onProgress: (_) {
          final now = watch.elapsedMilliseconds;
          if (now - lastTick > longest) longest = now - lastTick;
          lastTick = now;
        },
      );
      final passMs = watch.elapsedMilliseconds;

      final payloadAfter = await payload('lorebook_use_manifests', 'manifest_json') +
          await payload('lorebook_use_manifest_entries', 'evidence_json') +
          await payload('lorebook_entry_snapshots', 'heavy_json');
      final freeAfter = await freePages();
      final snapshots = await count(
          'SELECT count(*) AS n FROM lorebook_entry_snapshots');

      // Every stored row still reads as exactly what it read as before.
      watch = Stopwatch()..start();
      var verified = 0, mismatches = 0;
      final manifestRows = await db.select(db.lorebookUseManifests).get();
      final entryRows = await db.select(db.lorebookUseManifestEntries).get();
      final entriesOf = <String, List<LorebookUseManifestEntryRow>>{};
      for (final entry in entryRows) {
        entriesOf
            .putIfAbsent(
              manifestKey(entry.sessionId, entry.messageId, entry.swipeId,
                  entry.agentSwipeId),
              () => [],
            )
            .add(entry);
      }
      for (final row in manifestRows) {
        final key = manifestKey(
            row.sessionId, row.messageId, row.swipeId, row.agentSwipeId);
        final logical = await storage.logicalManifestJson(row);
        if (_digest(logical) != manifestBefore[key] ||
            _digest(logical) != row.manifestHash) {
          mismatches++;
        }
        final entries =
            (entriesOf.remove(key) ?? const <LorebookUseManifestEntryRow>[])
                .toList()
              ..sort((a, b) => a.entryOrder.compareTo(b.entryOrder));
        final logicalEntries = await storage.logicalEvidence(entries);
        if (logicalEntries.length != entries.length) {
          mismatches++;
          continue;
        }
        for (var i = 0; i < entries.length; i++) {
          if (_digest(logicalEntries[i]) !=
              evidenceBefore['$key\u001f${entries[i].entryOrder}']) {
            mismatches++;
          }
        }
        verified++;
      }
      // Evidence rows whose manifest is gone must not exist either way.
      mismatches += entriesOf.length;
      final verifyMs = watch.elapsedMilliseconds;

      // The rewrite marks sessions dirty; what they publish must not change.
      watch = Stopwatch()..start();
      var publishChanged = 0;
      for (final sessionId in sessionIds) {
        if ((await store.fingerprintBySessionId(sessionId))?.hash !=
            fingerprints[sessionId]) {
          publishChanged++;
        }
      }
      final indexEnd = await index.refresh();
      var indexChanged = 0;
      for (final sessionId in indexStart.hashes.keys) {
        if (indexEnd.hashes[sessionId] != indexStart.hashes[sessionId]) {
          indexChanged++;
        }
      }
      final indexAgain = await index.refresh();
      final publishAfterMs = watch.elapsedMilliseconds;

      final second = await storage.compactStored(shouldPause: () => false);
      final quick = (await db.customSelect('PRAGMA quick_check').getSingle())
          .read<String>('quick_check');
      final bytesAfterPass = file.lengthSync();

      // ignore: avoid_print
      print(
        'manifest storage rehearsal: user_version=$version '
        'manifests=$manifests evidences=$evidences '
        'payload_before=$payloadBefore payload_after=$payloadAfter '
        'snapshots=$snapshots '
        'compacted=${result.compacted} skipped=${result.skipped} '
        'failed=${result.failed} '
        'pass_ms=$passMs longest_gap_ms=$longest '
        'baseline_ms=$baselineMs verify_ms=$verifyMs '
        'verified=$verified mismatches=$mismatches '
        'sessions=${sessionIds.length} publish_changed=$publishChanged '
        'index_changed=$indexChanged '
        'index_recomputed_start=${indexStart.recomputed.length} '
        'index_recomputed_after=${indexEnd.recomputed.length} '
        'index_recomputed_again=${indexAgain.recomputed.length} '
        'publish_ms=$publishMs/$publishAfterMs '
        'second_pass=${second.compacted}/${second.skipped}/${second.failed} '
        'file_before=$bytesAtStart file_after=$bytesAfterPass '
        'free_pages=$freeBefore->$freeAfter quick_check=$quick',
      );

      expect(mismatches, 0);
      expect(result.failed, 0);
      expect(
        result.compacted + result.skipped,
        manifests,
        reason: 'every manifest is either compacted or left logical on purpose',
      );
      expect(publishChanged, 0);
      expect(indexChanged, 0);
      expect(indexAgain.recomputed, isEmpty);
      expect(second.compacted, 0);
      expect(quick, 'ok');
    },
    skip: path == null,
    timeout: const Timeout(Duration(minutes: 90)),
  );
}
