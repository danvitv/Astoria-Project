import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/sync_index_schema.dart';
import 'package:glaze_flutter/features/cloud_sync/adapters/ext_blocks_sync_stores.dart';

/// Local, disposable derived state stored alongside its source data. Main
/// schema triggers make edits and invalidation atomic even between app runs.
class ReconciliationManifestIndex {
  ReconciliationManifestIndex(this.db)
    : store = ReconciliationStateSyncStore(db);

  static final _indexes = Expando<ReconciliationManifestIndex>();

  static ReconciliationManifestIndex forDatabase(AppDatabase db) =>
      _indexes[db] ??= ReconciliationManifestIndex(db);

  final AppDatabase db;
  final ReconciliationStateSyncStore store;
  // Bump when the fingerprint format or its tracked inputs change.
  static const _format = 1;
  static const _prefix = SyncIndexSchema.prefix;
  static const _dirty = '${_prefix}dirty';
  static const _hashes = '${_prefix}hashes';
  static const _reset = '${_prefix}reset';
  static const _meta = '${_prefix}meta';
  Future<void> _tail = Future<void>.value();

  Future<int> _schemaCookie() async =>
      (await db.customSelect('PRAGMA main.schema_version').getSingle())
          .read<int>('schema_version');

  /// Null asks the builder to use the original streaming implementation.
  Future<Map<String, String>?> readHashes() {
    final read = _tail.then((_) => _readHashes());
    _tail = read.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return read;
  }

  Future<Map<String, String>?> _readHashes() async {
    if (db.isClosing) return null;
    try {
      return (await refresh()).hashes;
    } on Exception {
      // A busy/unsupported index is not authoritative. The streaming path
      // will still surface any error in the underlying source data.
      return null;
    }
  }

  Future<int> _ensureInstalled() => db.transaction(() async {
    final schema = await _schemaCookie();
    final installed = await db
        .customSelect(
          "SELECT 1 FROM main.sqlite_schema WHERE type = 'table' AND name = '$_meta'",
        )
        .getSingleOrNull();
    if (installed != null && await _matches(schema)) return schema;

    final triggers = await db
        .customSelect(
          "SELECT name FROM main.sqlite_schema WHERE type = 'trigger' AND name GLOB '${_prefix}watch_*'",
        )
        .get();
    for (final trigger in triggers) {
      await db.customStatement(
        'DROP TRIGGER main.${_quote(trigger.read<String>('name'))}',
      );
    }
    for (final table in [_meta, _dirty, _hashes, _reset]) {
      await db.customStatement('DROP TABLE IF EXISTS main.$table');
    }
    await db.customStatement(
      'CREATE TABLE main.$_dirty '
      '(session_id TEXT PRIMARY KEY NOT NULL)',
    );
    await db.customStatement(
      'CREATE TABLE main.$_hashes '
      '(session_id TEXT PRIMARY KEY NOT NULL, hash TEXT NOT NULL)',
    );
    await db.customStatement(
      'CREATE TABLE main.$_reset (pending INTEGER PRIMARY KEY)',
    );
    await db.customStatement(
      'CREATE TABLE main.$_meta '
      '(format INTEGER PRIMARY KEY, schema_cookie INTEGER NOT NULL)',
    );
    for (final name in SyncIndexSchema.sources) {
      await _installReplacementWatch(name);
      for (final (event, rows) in const [
        ('INSERT', ['NEW']),
        ('UPDATE', ['OLD', 'NEW']),
        ('DELETE', ['OLD']),
      ]) {
        await db.customStatement('''
CREATE TRIGGER main.${SyncIndexSchema.watcher(name, event)} AFTER $event ON $name BEGIN
  ${rows.map((row) => '''
  INSERT INTO $_dirty VALUES ($row.session_id)
    ON CONFLICT(session_id) DO NOTHING;''').join('\n')}
  ${name == db.ledgerReconciliationEffects.actualTableName ? rows.map((row) => '''
  INSERT INTO $_dirty
    SELECT session_id FROM reconciliation_successful_runs WHERE id = $row.run_id
    ON CONFLICT(session_id) DO NOTHING;''').join('\n') : ''}
END''');
      }
    }
    await db.customStatement('''
INSERT INTO main.$_dirty
SELECT DISTINCT session_id FROM reconciliation_successful_runs''');
    final cookie = await _schemaCookie();
    await db.customStatement('INSERT INTO main.$_meta VALUES (?, ?)', [
      _format,
      cookie,
    ]);
    return cookie;
  });

  Future<bool> _matches(int cookie) async =>
      await db
          .customSelect(
            'SELECT 1 FROM main.$_meta WHERE format = $_format AND schema_cookie = $cookie',
          )
          .getSingleOrNull() !=
      null;

  static String _quote(String identifier) =>
      '"${identifier.replaceAll('"', '""')}"';

  Future<void> _installReplacementWatch(String name) async {
    final indexes =
        (await db.customSelect('PRAGMA main.index_list(${_quote(name)})').get())
            .where((index) => index.read<int>('unique') == 1);
    // An explicit rowid can also replace a row independently of its key.
    final matches = ['victim.rowid = NEW.rowid'];
    final effects = name == db.ledgerReconciliationEffects.actualTableName;
    var reset = false;
    for (final index in indexes) {
      final keys =
          (await db
                  .customSelect(
                    'PRAGMA main.index_xinfo(${_quote(index.read<String>('name'))})',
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
CREATE TRIGGER main.${SyncIndexSchema.watcher(name, 'before_$event')} BEFORE $event ON ${_quote(name)} BEGIN
  ${reset ? '''INSERT INTO $_reset VALUES (1)
    ON CONFLICT(pending) DO NOTHING;''' : ''}
  INSERT INTO $_dirty
    SELECT victim.session_id FROM ${_quote(name)} AS victim WHERE $where
    ON CONFLICT(session_id) DO NOTHING;
  ${effects ? '''INSERT INTO $_dirty
    SELECT run.session_id FROM ${_quote(name)} AS victim
    JOIN reconciliation_successful_runs AS run ON run.id = victim.run_id
    WHERE $where ON CONFLICT(session_id) DO NOTHING;''' : ''}
END''');
    }
  }

  Future<({Map<String, String> hashes, List<String> recomputed})>
  refresh() async {
    final schema = await _ensureInstalled();
    final recomputed = <String>[];
    final visited = <String>{};
    while (!db.isClosing) {
      final step = await db.transaction(() async {
        if (await _schemaCookie() != schema) throw const _IndexBusy();
        if ((await db.customSelect('SELECT pending FROM main.$_reset').get())
            .isNotEmpty) {
          await db.customStatement('DELETE FROM main.$_hashes');
          await db.customStatement('''
INSERT INTO main.$_dirty
SELECT DISTINCT session_id FROM reconciliation_successful_runs WHERE true
ON CONFLICT(session_id) DO NOTHING''');
          await db.customStatement('DELETE FROM main.$_reset');
        }
        final row = await db
            .customSelect(
              'SELECT session_id FROM main.$_dirty ORDER BY session_id LIMIT 1',
            )
            .getSingleOrNull();
        if (row == null) {
          final entries = await db
              .customSelect('SELECT session_id, hash FROM main.$_hashes')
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
        'DELETE FROM main.$_hashes WHERE session_id = ?',
        [id],
      );
    } else {
      await db.customStatement(
        '''
INSERT INTO main.$_hashes VALUES (?, ?)
ON CONFLICT(session_id) DO UPDATE SET hash = excluded.hash''',
        [id, fingerprint.hash],
      );
    }
    await db.customStatement('DELETE FROM main.$_dirty WHERE session_id = ?', [
      id,
    ]);
  }
}

class _IndexBusy implements Exception {
  const _IndexBusy();
}
