import 'dart:convert';

/// Lossless, identity-based delta for reconciliation's two canonical row lists.
///
/// This codec is deliberately storage-format-only: callers must still bind a
/// transition to before/after hashes and the reconciliation chain. A transition
/// can represent both an effect (before -> after) and a bridge for state changes
/// that happened between two reconciliation runs.
abstract final class ReconciliationStateDeltaCodec {
  static const version = 1;

  static String encode({
    required String beforeLedgerJson,
    required String afterLedgerJson,
    required String beforeKnowledgeJson,
    required String afterKnowledgeJson,
  }) => _canonicalJson({
    'version': version,
    'ledger': _encodeRows(beforeLedgerJson, afterLedgerJson, 'name'),
    'knowledge': _encodeRows(beforeKnowledgeJson, afterKnowledgeJson, 'id'),
  });

  static ({String ledgerJson, String knowledgeJson}) apply({
    required String ledgerJson,
    required String knowledgeJson,
    required String deltaJson,
  }) {
    final decoded = jsonDecode(deltaJson);
    if (decoded is! Map<String, dynamic> ||
        decoded['version'] != version ||
        decoded['ledger'] is! Map<String, dynamic> ||
        decoded['knowledge'] is! Map<String, dynamic>) {
      throw const FormatException('Unsupported reconciliation state delta');
    }
    return (
      ledgerJson: _applyRows(
        ledgerJson,
        Map<String, dynamic>.from(decoded['ledger'] as Map),
        'name',
      ),
      knowledgeJson: _applyRows(
        knowledgeJson,
        Map<String, dynamic>.from(decoded['knowledge'] as Map),
        'id',
      ),
    );
  }

  static Map<String, Object?> _encodeRows(
    String beforeJson,
    String afterJson,
    String identityKey,
  ) {
    final before = _index(beforeJson, identityKey);
    final after = _index(afterJson, identityKey);
    final ids = {...before.keys, ...after.keys}.toList()..sort();
    final added = <Object?>[];
    final removed = <Object?>[];
    final changed = <Object?>[];
    for (final id in ids) {
      final oldValue = before[id];
      final newValue = after[id];
      if (oldValue == null) {
        added.add(newValue);
      } else if (newValue == null) {
        removed.add(oldValue);
      } else if (_canonicalJson(oldValue) != _canonicalJson(newValue)) {
        changed.add({'before': oldValue, 'after': newValue});
      }
    }
    return {'added': added, 'removed': removed, 'changed': changed};
  }

  static String _applyRows(
    String baseJson,
    Map<String, dynamic> delta,
    String identityKey,
  ) {
    if (delta.keys.toSet().difference({
          'added',
          'removed',
          'changed',
        }).isNotEmpty ||
        delta.keys.toSet().length != 3 ||
        delta['added'] is! List ||
        delta['removed'] is! List ||
        delta['changed'] is! List) {
      throw const FormatException('Malformed reconciliation row delta');
    }
    final rows = _index(baseJson, identityKey);
    for (final raw in delta['removed'] as List) {
      final row = _row(raw, identityKey);
      final current = rows[row[identityKey]];
      if (current == null || _canonicalJson(current) != _canonicalJson(row)) {
        throw const FormatException('Reconciliation delta remove mismatch');
      }
      rows.remove(row[identityKey]);
    }
    for (final raw in delta['changed'] as List) {
      if (raw is! Map<String, dynamic> ||
          raw.keys.toSet().difference({'before', 'after'}).isNotEmpty ||
          raw.length != 2) {
        throw const FormatException('Malformed reconciliation row change');
      }
      final before = _row(raw['before'], identityKey);
      final after = _row(raw['after'], identityKey);
      final id = before[identityKey] as String;
      if (after[identityKey] != id ||
          rows[id] == null ||
          _canonicalJson(rows[id]) != _canonicalJson(before)) {
        throw const FormatException('Reconciliation delta change mismatch');
      }
      rows[id] = after;
    }
    for (final raw in delta['added'] as List) {
      final row = _row(raw, identityKey);
      final id = row[identityKey] as String;
      if (rows.containsKey(id)) {
        throw const FormatException('Reconciliation delta add collision');
      }
      rows[id] = row;
    }
    return _canonicalJson(
      rows.values.toList()..sort((a, b) {
        // captureState orders identities with SQLite BINARY (UTF-8), not
        // Dart's UTF-16 ordering. Code point order matches UTF-8 byte order.
        final left = (a[identityKey] as String).runes.iterator;
        final right = (b[identityKey] as String).runes.iterator;
        while (left.moveNext()) {
          if (!right.moveNext()) return 1;
          final order = left.current.compareTo(right.current);
          if (order != 0) return order;
        }
        return right.moveNext() ? -1 : 0;
      }),
    );
  }

  static Map<String, Map<String, dynamic>> _index(
    String json,
    String identityKey,
  ) {
    final value = jsonDecode(json);
    if (value is! List) {
      throw const FormatException('Expected reconciliation row list');
    }
    final result = <String, Map<String, dynamic>>{};
    for (final raw in value) {
      final row = _row(raw, identityKey);
      final id = row[identityKey] as String;
      if (result.containsKey(id)) {
        throw const FormatException('Duplicate reconciliation row identity');
      }
      result[id] = row;
    }
    return result;
  }

  static Map<String, dynamic> _row(Object? value, String identityKey) {
    if (value is! Map || value.keys.any((key) => key is! String)) {
      throw const FormatException('Malformed reconciliation state row');
    }
    final row = Map<String, dynamic>.from(value);
    if (row[identityKey] is! String || (row[identityKey] as String).isEmpty) {
      throw const FormatException('Missing reconciliation row identity');
    }
    return row;
  }

  static String _canonicalJson(Object? value) => jsonEncode(_canonical(value));

  static Object? _canonical(Object? value) {
    if (value is Map) {
      final keys = value.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: _canonical(value[key])};
    }
    if (value is List) return value.map(_canonical).toList();
    return value;
  }
}
