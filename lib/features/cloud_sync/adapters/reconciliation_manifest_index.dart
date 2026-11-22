import 'package:drift/drift.dart' show Table, TableInfo;
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/ext_blocks_sync_stores.dart';

/// Derived state scoped to an open database connection. Nothing from this
/// index survives a close, an app restart, or a native backup/restore.
class ReconciliationManifestIndex {
  ReconciliationManifestIndex(this.db)
    : store = ReconciliationStateSyncStore(db);

  static final _indexes = Expando<ReconciliationManifestIndex>();

  static ReconciliationManifestIndex forDatabase(AppDatabase db) =>
      _indexes[db] ??= ReconciliationManifestIndex(db);

  final AppDatabase db;
  final ReconciliationStateSyncStore store;
  int? _schemaVersion;
  int? _dataVersion;
  Future<void> _tail = Future<void>.value();

  Future<int> _version(String name) async =>
      (await db.customSelect('PRAGMA main.$name').getSingle()).read<int>(name);

  /// Null asks the builder to use the original streaming implementation.
  Future<Map<String, String>?> readHashes() {
    final read = _tail.then((_) => _readHashes());
    _tail = read.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return read;
  }

  Future<Map<String, String>?> _readHashes() async {
    if (db.isClosing) return null;
    try {
      final schema = await _version('schema_version');
      final data = await _version('data_version');
      if (_schemaVersion == null) {
        await install();
        _schemaVersion = schema;
      }
      if (_schemaVersion != schema) return null;
      final reset = _dataVersion != null && _dataVersion != data;
      // Record the first observed version even if a later refresh is interrupted.
      _dataVersion ??= data;
      final result = await refresh(resetAll: reset);
      if (await _version('data_version') != data ||
          await _version('schema_version') != schema) {
        return null;
      }
      _dataVersion = data;
      return result.hashes;
    } on Exception {
      // A busy/unsupported index is not authoritative. The streaming path
      // will still surface any error in the underlying source data.
      return null;
    }
  }

  Future<void> install() async {
    const scope = 'TEMP ';
    await db.transaction(() async {
      await db.customStatement(
        'CREATE ${scope}TABLE shadow_reconciliation_dirty '
        '(session_id TEXT PRIMARY KEY NOT NULL)',
      );
      await db.customStatement(
        'CREATE ${scope}TABLE shadow_reconciliation_hashes '
        '(session_id TEXT PRIMARY KEY NOT NULL, hash TEXT NOT NULL)',
      );
      await db.customStatement(
        'CREATE ${scope}TABLE shadow_reconciliation_reset (pending INTEGER PRIMARY KEY)',
      );
      final sources = <TableInfo<Table, Object?>>[
        db.ledgerReconciliationSuccessfulRuns,
        db.ledgerReconciliationEffects,
        db.ledgerReconciliationRunInvalidations,
        db.lorebookUseManifests,
        db.lorebookUseManifestEntries,
        db.lorebookUseAcceptanceRecords,
        db.cardEvolutionCollectorRuns,
        db.cardEvolutionObservations,
        db.cardEvolutionClaims,
      ];
      for (final table in sources) {
        final name = table.actualTableName;
        await _installReplacementWatch(name, scope);
        for (final (event, rows) in const [
          ('INSERT', ['NEW']),
          ('UPDATE', ['OLD', 'NEW']),
          ('DELETE', ['OLD']),
        ]) {
          await db.customStatement('''
CREATE ${scope}TRIGGER shadow_${name}_$event AFTER $event ON main.$name BEGIN
  ${rows.map((row) => '''
  INSERT INTO shadow_reconciliation_dirty VALUES ($row.session_id)
    ON CONFLICT(session_id) DO NOTHING;''').join('\n')}
  ${name == db.ledgerReconciliationEffects.actualTableName ? rows.map((row) => '''
  INSERT INTO shadow_reconciliation_dirty
    SELECT session_id FROM reconciliation_successful_runs WHERE id = $row.run_id
    ON CONFLICT(session_id) DO NOTHING;''').join('\n') : ''}
END''');
        }
      }
      await db.customStatement('''
INSERT INTO shadow_reconciliation_dirty
SELECT DISTINCT session_id FROM reconciliation_successful_runs''');
    });
  }

  static String _quote(String identifier) =>
      '"${identifier.replaceAll('"', '""')}"';

  Future<void> _installReplacementWatch(String name, String scope) async {
    final indexes =
        (await db.customSelect('PRAGMA index_list(${_quote(name)})').get())
            .where((index) => index.read<int>('unique') == 1);
    // An explicit rowid can also replace a row independently of its key.
    final matches = ['victim.rowid = NEW.rowid'];
    final effects = name == db.ledgerReconciliationEffects.actualTableName;
    var reset = false;
    for (final index in indexes) {
      final keys =
          (await db
                  .customSelect(
                    'PRAGMA index_xinfo(${_quote(index.read<String>('name'))})',
                  )
                  .get())
              .where((key) => key.read<int>('key') == 1);
      if (!effects &&
          keys.any(
            (key) =>
                key.readNullable<String>('name') == 'session_id' &&
                key.readNullable<String>('coll')?.toUpperCase() == 'BINARY',
          )) {
        continue; // The normal NEW owner trigger covers any victim.
      }
      if (index.read<int>('partial') != 0 ||
          keys.isEmpty ||
          keys.any((key) => key.read<int>('cid') < 0)) {
        reset = true;
        break;
      }
      matches.add(
        '(${keys.map((key) {
          final col = _quote(key.read<String>('name'));
          final coll = _quote(key.read<String>('coll'));
          return 'victim.$col COLLATE $coll = NEW.$col';
        }).join(' AND ')})',
      );
    }
    final where = matches.join(' OR ');
    for (final event in ['INSERT', 'UPDATE']) {
      await db.customStatement('''
CREATE ${scope}TRIGGER shadow_${name}_before_$event BEFORE $event ON main.${_quote(name)} BEGIN
  ${reset ? '''INSERT INTO shadow_reconciliation_reset VALUES (1)
    ON CONFLICT(pending) DO NOTHING;''' : '''
  INSERT INTO shadow_reconciliation_dirty
    SELECT victim.session_id FROM ${_quote(name)} AS victim WHERE $where
    ON CONFLICT(session_id) DO NOTHING;
  ${effects ? '''INSERT INTO shadow_reconciliation_dirty
    SELECT run.session_id FROM ${_quote(name)} AS victim
    JOIN reconciliation_successful_runs AS run ON run.id = victim.run_id
    WHERE $where ON CONFLICT(session_id) DO NOTHING;''' : ''}'''}
END''');
    }
  }

  Future<({Map<String, String> hashes, List<String> recomputed})> refresh({
    bool resetAll = false,
  }) async {
    final recomputed = <String>[];
    final visited = <String>{};
    while (!db.isClosing) {
      final step = await db.transaction(() async {
        if (resetAll ||
            (await db
                    .customSelect(
                      'SELECT pending FROM shadow_reconciliation_reset',
                    )
                    .get())
                .isNotEmpty) {
          await db.customStatement('DELETE FROM shadow_reconciliation_hashes');
          await db.customStatement('''
INSERT INTO shadow_reconciliation_dirty
SELECT DISTINCT session_id FROM reconciliation_successful_runs WHERE true
ON CONFLICT(session_id) DO NOTHING''');
          await db.customStatement('DELETE FROM shadow_reconciliation_reset');
        }
        final row = await db
            .customSelect(
              'SELECT session_id FROM shadow_reconciliation_dirty ORDER BY session_id LIMIT 1',
            )
            .getSingleOrNull();
        if (row == null) {
          final entries = await db
              .customSelect(
                'SELECT session_id, hash FROM shadow_reconciliation_hashes',
              )
              .get();
          return (
            id: null,
            hashes: {
              for (final row in entries)
                row.read<String>('session_id'): row.read<String>('hash'),
            },
          );
        }
        final id = row.read<String>('session_id');
        if (visited.contains(id)) {
          throw const _IndexBusy();
        }
        await _refreshOwner(id);
        return (id: id, hashes: null);
      });
      resetAll = false;
      final hashes = step.hashes;
      if (hashes != null) return (hashes: hashes, recomputed: recomputed);
      visited.add(step.id!);
      recomputed.add(step.id!);
    }
    throw const _IndexBusy();
  }

  Future<void> _refreshOwner(String id) async {
    final fingerprint = await store.fingerprintBySessionId(id);
    if (fingerprint == null) {
      await db.customStatement(
        'DELETE FROM shadow_reconciliation_hashes WHERE session_id = ?',
        [id],
      );
    } else {
      await db.customStatement(
        '''
INSERT INTO shadow_reconciliation_hashes VALUES (?, ?)
ON CONFLICT(session_id) DO UPDATE SET hash = excluded.hash''',
        [id, fingerprint.hash],
      );
    }
    await db.customStatement(
      'DELETE FROM shadow_reconciliation_dirty WHERE session_id = ?',
      [id],
    );
  }
}

class _IndexBusy implements Exception {
  const _IndexBusy();
}
