import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import '../../models/character_knowledge_fact.dart';
import '../../models/ledger_commitment_state.dart';

/// One bounded, read-only view over the durable Ledger facts of a session.
/// Opens no app database, runs no migrations, and never offers a write plan.
final class LedgerLifecycleReportRepo {
  const LedgerLifecycleReportRepo();

  static const maxRows = 10000;

  Map<String, Object?> read({
    required String databasePath,
    required String sessionId,
    int rowLimit = maxRows,
  }) {
    if (databasePath.trim().isEmpty || sessionId.trim().isEmpty) {
      throw ArgumentError(
        'An explicit database path and session ID are required.',
      );
    }
    if (rowLimit < 1 || rowLimit > maxRows) {
      throw RangeError.range(rowLimit, 1, maxRows, 'rowLimit');
    }
    final db = sqlite3.open(databasePath, mode: OpenMode.readOnly);
    try {
      final rows = db.select(
        '''
        SELECT id, lifecycle, supersedes_id, knower_key, knower_name,
          subject_key, subject_name, fact_class, scope_key, predicate, object,
          epistemic_state, confidence, importance, entities_json, topics_json,
          source_message_id, source_swipe_id, source_agent_swipe_id, source_kind,
          basis_revision, basis_revision_hash
        FROM character_knowledge_fact_rows
        WHERE chat_session_id = ? ORDER BY id LIMIT ?
        ''',
        [sessionId, rowLimit + 1],
      );
      // Partial histories can hide a second successor or duplicate. Never
      // analyze the prefix as though it were the whole session.
      if (rows.length > rowLimit) {
        return {
          'version': 1,
          'status': 'row_limit_exceeded',
          'rowLimit': rowLimit,
        };
      }
      return _report(rows, sessionId);
    } finally {
      db.close();
    }
  }

  Map<String, Object?> _report(List<Row> rows, String sessionId) {
    final byId = <String, Row>{};
    final successors = <String, int>{};
    final states = <String, int>{};
    final activeSlots = <String, int>{};
    final commitments = <Map<String, Object?>>[];
    var unresolvedCommitments = 0;
    for (final row in rows) {
      final id = row['id'] as String;
      byId[id] = row;
      if (_predecessor(row) case final predecessor?) {
        successors.update(predecessor, (count) => count + 1, ifAbsent: () => 1);
      }
      final lifecycle = row['lifecycle'] as String;
      final state =
          CharacterKnowledgeFactLifecycle.values.asNameMap().containsKey(
            lifecycle,
          )
          ? lifecycle
          : 'unknown';
      states.update(state, (count) => count + 1, ifAbsent: () => 1);
      if (state == 'active') {
        activeSlots.update(
          _slotKey(row),
          (count) => count + 1,
          ifAbsent: () => 1,
        );
      }
      if (!_isLedgerFact(row) || row['fact_class'] != 'commitment') continue;
      final commitment = _commitment(row);
      if (commitment == null || commitment.state == null) {
        unresolvedCommitments++;
      }
      if (commitment == null) continue;
      commitments.add({
        'factId': id,
        'commitmentId': _stableId('commitment', [sessionId, ..._slot(row)]),
        'rowState': state,
        'commitmentState': commitment.state?.name ?? 'unknown',
      });
    }

    final duplicates = <String, List<Row>>{};
    final replacements = <Map<String, Object?>>[];
    for (final row in rows) {
      if (!_isLedgerFact(row) || row['lifecycle'] != 'active') continue;
      final id = row['id'] as String;
      final predecessor = _predecessor(row);
      if (successors.containsKey(id)) continue;
      if (predecessor == null) {
        // Compare every stored assertion and provenance field verbatim, not
        // just the text or the normalized slot. Independent evidence is distinct.
        final key = jsonEncode([
          for (final column in row.keys)
            if (column != 'id') row[column],
        ]);
        duplicates.putIfAbsent(key, () => []).add(row);
      } else if (activeSlots[_slotKey(row)] == 1 &&
          _hasUnambiguousLineage(row, byId, successors)) {
        replacements.add({
          'slotId': _stableId('slot', [sessionId, ..._slot(row)]),
          'previousFactId': predecessor,
          'replacementFactId': id,
        });
      }
    }
    return {
      'version': 1,
      'status': 'complete',
      'scannedRows': rows.length,
      'rowStates': states,
      'unresolvedCommitments': unresolvedCommitments,
      'commitments': commitments,
      'exactDuplicates': [
        for (final group in duplicates.values)
          if (group.length > 1 &&
              group.length == activeSlots[_slotKey(group.first)])
            {
              'slotId': _stableId('slot', [sessionId, ..._slot(group.first)]),
              'factIds': [for (final row in group) row['id']],
            },
      ],
      'explicitReplacements': replacements,
    };
  }

  bool _hasUnambiguousLineage(
    Row leaf,
    Map<String, Row> byId,
    Map<String, int> successors,
  ) {
    final slot = _slotKey(leaf);
    final commitment = leaf['fact_class'] == 'commitment';
    if (commitment && _commitment(leaf)?.state == null) return false;
    final seen = {leaf['id'] as String};
    var current = leaf;
    while (true) {
      final id = _predecessor(current);
      if (id == null) return true;
      final previous = byId[id];
      if (!seen.add(id) ||
          successors[id] != 1 ||
          previous == null ||
          !_isLedgerFact(previous) ||
          previous['lifecycle'] != 'superseded' ||
          _slotKey(previous) != slot ||
          (!commitment && _predicate(previous) != _predicate(leaf)) ||
          (commitment && _commitment(previous)?.state == null)) {
        return false;
      }
      current = previous;
    }
  }

  static String? _predecessor(Row row) => row['supersedes_id'] as String?;

  static bool _isLedgerFact(Row row) =>
      row['source_kind'] == 'studio_ledger' &&
      const [
        'id',
        'knower_key',
        'subject_key',
        'predicate',
        'object',
        'source_message_id',
      ].every((column) => (row[column] as String).trim().isNotEmpty) &&
      CharacterKnowledgeFactClass.values.any(
        (value) => value.wireName == row['fact_class'],
      ) &&
      CharacterKnowledgeEpistemicState.values.any(
        (value) => value.wireName == row['epistemic_state'],
      );

  static ({String id, LedgerCommitmentState? state})? _commitment(Row row) =>
      LedgerCommitmentState.readExplicit(
        scopeKey: row['scope_key'] as String,
        predicate: row['predicate'] as String,
      );

  static List<Object?> _slot(Row row) => [
    row['knower_key'],
    row['subject_key'],
    row['fact_class'],
    row['scope_key'],
    if (row['fact_class'] != 'commitment' || _commitment(row) == null)
      row['fact_class'] == 'relationship'
          ? 'current_relationship_state'
          : _predicate(row),
  ];

  static String _predicate(Row row) => (row['predicate'] as String)
      .trim()
      .toLowerCase()
      .replaceAll(_spaces, ' ');

  static String _slotKey(Row row) => jsonEncode(_slot(row));

  static String _stableId(String kind, List<Object?> parts) =>
      '$kind:v1:${sha256.convert(utf8.encode(jsonEncode(parts)))}';

  static final _spaces = RegExp(r'\s+');
}
