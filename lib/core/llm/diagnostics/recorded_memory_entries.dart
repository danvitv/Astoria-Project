import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../models/memory_book.dart';
import '../../models/memory_entry_revisions.dart';
import '../memory_excerpt_selector.dart';
import '../memory_selector.dart';

/// Local join material only. Source navigation rekeys both sides per Send.
/// Bind even unversioned entries to their actual contents, never just an ID.
abstract final class RecordedMemoryEntries {
  static const limit = 12;
  static const field = 'entryDecisions';

  static String? fingerprint(String session, MemoryEntry entry) {
    if (session.isEmpty ||
        entry.id.isEmpty ||
        !MemoryEntryRevisions.isUsable(entry)) {
      return null;
    }
    final active = entry.toJson()..remove('revisions');
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'memory-entry-v1',
              session,
              active,
              entry.revisions.lastOrNull,
            ]),
          ),
        )
        .toString();
  }

  static List<String> denied(String session, Iterable<MemoryEntry> entries) => [
    for (final entry in entries.take(limit)) ?fingerprint(session, entry),
  ];

  static List<Map<String, Object?>>? capture(
    String? session,
    Object? denied,
    MemorySelection? selection,
    MemoryExcerptSelection? packed,
  ) {
    if (session == null || selection == null || packed == null) return null;
    final rows = <Map<String, Object?>>[];
    if (denied is List) {
      for (final digest in denied.take(limit)) {
        rows.add({'digest': digest, 'decision': 'knowledge_excluded'});
      }
    }
    final selected = {
      for (final item in packed.items) item.entry.id: item.entry,
    };
    for (final score in selection.allScores) {
      if (rows.length == limit) break;
      final entry = score.entry;
      final digest = fingerprint(session, entry);
      if (digest == null) continue;
      final included = selected[entry.id];
      if (included != null &&
          (included != entry || score.excludedBySourceWindow)) {
        return null;
      }
      rows.add({
        'digest': digest,
        'decision': included != null
            ? 'packed'
            : score.excludedBySourceWindow
            ? 'source_window_excluded'
            : packed.budgetRemoved.contains(entry.id)
            ? 'budget_removed'
            : 'not_packed_unknown',
        if (included != null) ...{
          'keywordMatch': score.matchedKeys.isNotEmpty,
          'positiveVectorScore': score.vectorScore > 0,
        },
      });
    }
    return rows.isEmpty ? null : rows;
  }

  static List<Map<String, Object?>>? validate(Map<String, Object?> memory) {
    final rows = memory[field];
    if (rows is! List || rows.isEmpty || rows.length > limit) return null;
    final seen = <String>{};
    final result = <Map<String, Object?>>[];
    var denied = 0, packed = 0, window = 0;
    for (final row in rows) {
      if (row is! Map<String, Object?>) return null;
      final digest = row['digest'];
      if (digest is! String ||
          digest.length != 64 ||
          !RegExp(r'^[0-9a-f]+$').hasMatch(digest) ||
          !seen.add(digest)) {
        return null;
      }
      final decision = row['decision'];
      if (row.length != (decision == 'packed' ? 4 : 2)) return null;
      switch (decision) {
        case 'packed':
          if (row['keywordMatch'] is! bool ||
              row['positiveVectorScore'] is! bool) {
            return null;
          }
          packed++;
        case 'knowledge_excluded':
          denied++;
        case 'source_window_excluded':
          window++;
        case 'budget_removed':
          if (memory['budgetTrimmed'] != true ||
              memory['budgetUnits'] is! int) {
            return null;
          }
        case 'not_packed_unknown':
          break;
        default:
          return null;
      }
      result.add(Map.unmodifiable(row));
    }
    if (denied > (memory['excludedEntries'] as int) ||
        window > (memory['sourceWindowExcluded'] as int) ||
        packed > (memory['packedEntries'] as int) ||
        rows.length - denied - window >
            (memory['scored'] as int) -
                (memory['sourceWindowExcluded'] as int)) {
      return null;
    }
    return List.unmodifiable(result);
  }
}
