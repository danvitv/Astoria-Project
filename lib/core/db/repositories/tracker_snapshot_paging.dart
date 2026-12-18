part of 'tracker_snapshot_repo.dart';

enum SnapshotAnchorStatus {
  exact,
  baseline,
  missing,
  ambiguousLegacy,
  ambiguous,
}

typedef TrackerSnapshotListItem = ({
  TrackerSnapshot snapshot,
  int? startMessageNumber,
  int? endMessageNumber,
  SnapshotAnchorStatus anchor,
});

typedef TrackerSnapshotPage = ({
  List<TrackerSnapshotListItem> items,
  int remaining,
  int skippedNewer,
  bool restarted,
});

typedef TrackerSnapshotAnchor = (String, int, int);

typedef _HistoryVersion = ({int incarnation, int revision, int? generation});
typedef _SnapshotKey = (int, int, int, int, String);

final class _SnapshotSourceChanged implements Exception {}

extension TrackerSnapshotPaging on TrackerSnapshotRepo {
  TrackerSnapshotPager openPager(String sessionId) =>
      TrackerSnapshotPager._(this, sessionId);
}

/// One paging chain, owned by one open tab. Holds only compact legacy anchor
/// metadata, never a transcript or another session's cursor.
final class TrackerSnapshotPager {
  TrackerSnapshotPager._(this._repo, this.sessionId);

  final TrackerSnapshotRepo _repo;
  final String sessionId;
  _HistoryVersion? _version;
  String? _legacyMap;
  _SnapshotKey? _last;
  bool _busy = false;

  /// Invalidation only: don't hydrate snapshot payloads or a chat transcript
  /// just to discover that the open page may be stale. Chat and storage-table
  /// writes also cover trigger-driven history revisions and backend switches.
  Stream<void> get changes => _repo.db
      .tableUpdates(
        TableUpdateQuery.onAllTables([
          _repo.db.trackerSnapshots,
          _repo.db.chatSessions,
          _repo.db.chatMessageRows,
          _repo.db.chatMessageStorageRows,
          _repo.db.historySourceGenerations,
        ]),
      )
      .map<void>((_) {});

  Future<_HistoryVersion?> _readVersion() async {
    final source = await _repo.db
        .customSelect(
          '''
      SELECT h.incarnation, h.revision, st.active_generation
      FROM history_source_generations h
      JOIN chat_sessions s USING (session_id)
      LEFT JOIN chat_message_storage_rows st USING (session_id)
      WHERE h.session_id = ? AND h.alive = 1
      ''',
          variables: [Variable.withString(sessionId)],
        )
        .getSingleOrNull();
    if (source == null) return null;
    return (
      incarnation: source.read<int>('incarnation'),
      revision: source.read<int>('revision'),
      generation: source.readNullable<int>('active_generation'),
    );
  }

  Future<TrackerSnapshotPage> next({
    bool refresh = false,
    int visibleCount = 0,
    TrackerSnapshotAnchor? startAt,
  }) async {
    if (_busy) throw StateError('Snapshot page already in flight');
    _busy = true;
    try {
      for (var attempt = 0; ; attempt++) {
        try {
          return await _readPage(
            refresh: refresh,
            visibleCount: visibleCount,
            startAt: startAt,
          );
        } on _SnapshotSourceChanged {
          if (attempt >= 1) rethrow;
        }
      }
    } finally {
      _busy = false;
    }
  }

  Future<TrackerSnapshotPage> _readPage({
    required bool refresh,
    required int visibleCount,
    required TrackerSnapshotAnchor? startAt,
  }) async {
    final db = _repo.db;
    final version = await _readVersion();
    var legacyMap = _version == version ? _legacyMap : null;
    if (version != null && version.generation == null && legacyMap == null) {
      // Fetch only the blob for this incarnation/revision. Decode outside the
      // DB transaction: a large transcript must not hold the executor open.
      final row = await db
          .customSelect(
            '''
        SELECT s.messages_json FROM chat_sessions s
        JOIN history_source_generations h USING (session_id)
        WHERE s.session_id = ? AND h.alive = 1 AND h.incarnation = ? AND h.revision = ?
        AND NOT EXISTS (SELECT 1 FROM chat_message_storage_rows st WHERE st.session_id = s.session_id)
        ''',
            variables: [
              Variable.withString(sessionId),
              Variable.withInt(version.incarnation),
              Variable.withInt(version.revision),
            ],
          )
          .getSingleOrNull();
      if (row == null) throw _SnapshotSourceChanged();
      final blob = row.read<String>('messages_json');
      legacyMap = await _prepareLegacySnapshotPositions(blob);
    }
    return db.transaction(() async {
      if (await _readVersion() != version) throw _SnapshotSourceChanged();
      if (version == null) {
        final restarted = _version != null && (!refresh || visibleCount > 0);
        _version = null;
        _last = null;
        _legacyMap = null;
        return (
          items: <TrackerSnapshotListItem>[],
          remaining: 0,
          skippedNewer: 0,
          restarted: restarted,
        );
      }
      final restarted =
          (!refresh || visibleCount > 0) &&
          _version != null &&
          _version != version;
      final cursor = refresh || startAt != null || _version != version
          ? null
          : _last;

      final positions = version.generation == null
          ? '''
          SELECT key AS message_id, value ->> 0 AS hits,
            value ->> 1 AS start_pos, value ->> 2 AS end_pos
          FROM json_each(?)
          '''
          : '''
          SELECT message_id, count(*) AS hits, min(start_pos) AS start_pos,
            min(end_pos) AS end_pos
          FROM (
            SELECT message_id, end_pos, CASE
              WHEN end_pos = 3 AND first_role = 'assistant' AND prev_role = 'user' THEN 1
              WHEN prev_role = 'user' THEN end_pos - 1
              ELSE end_pos END AS start_pos
            FROM (
              SELECT message_id, row_number() OVER ord AS end_pos,
                lag(role) OVER ord AS prev_role, first_value(role) OVER ord AS first_role
              FROM chat_message_rows
              WHERE session_id = ? AND storage_generation = ?
              WINDOW ord AS (ORDER BY position_key)
            )
          ) WHERE message_id <> '' GROUP BY message_id
          ''';
      // Keep the already requested window on a snapshot-only refresh. A
      // history change invalidates the anchor order and restarts at page one.
      final limit = cursor != null
          ? 20
          : refresh && _version == version && visibleCount > 10
          ? visibleCount
          : 10;
      final rows = await db
          .customSelect(
            '''
          WITH positions AS MATERIALIZED ($positions), ranked AS (
            SELECT s.rowid AS snapshot_rowid, s.message_id, s.swipe_id, s.agent_swipe_id,
              CASE WHEN s.message_id = '' THEN -1
                WHEN p.hits = 1 THEN p.end_pos ELSE 0 END AS end_pos,
              CASE WHEN p.hits = 1 THEN p.start_pos ELSE 0 END AS start_pos,
              coalesce(p.hits, 0) AS hits
            FROM tracker_snapshots s LEFT JOIN positions p USING (message_id)
            WHERE s.session_id = ?
           )${startAt == null ? '' : ''', focus AS (
             SELECT end_pos, start_pos, swipe_id, agent_swipe_id, message_id
             FROM ranked WHERE (message_id, swipe_id, agent_swipe_id) = (?, ?, ?)
               AND end_pos > 0
           )'''}, page AS MATERIALIZED (
             SELECT *, count(*) OVER () AS eligible FROM ranked
             ${cursor != null
                ? 'WHERE (end_pos, start_pos, swipe_id, agent_swipe_id, message_id) < (?, ?, ?, ?, ?)'
                : startAt != null
                ? '''WHERE NOT EXISTS (SELECT 1 FROM focus) OR
               (end_pos, start_pos, swipe_id, agent_swipe_id, message_id) <=
                 (SELECT end_pos, start_pos, swipe_id, agent_swipe_id, message_id FROM focus)'''
                : ''}
            ORDER BY end_pos DESC, start_pos DESC, swipe_id DESC, agent_swipe_id DESC, message_id DESC
            LIMIT ?
          )
           SELECT s.*, p.end_pos, p.start_pos, p.hits, p.eligible,
             ${startAt == null ? '0' : '(SELECT count(*) FROM ranked) - p.eligible'} AS skipped_newer
           FROM page p
          JOIN tracker_snapshots s ON s.rowid = p.snapshot_rowid
          ORDER BY p.end_pos DESC, p.start_pos DESC, p.swipe_id DESC, p.agent_swipe_id DESC, p.message_id DESC
          ''',
            variables: [
              if (legacyMap != null)
                Variable.withString(legacyMap)
              else ...[
                Variable.withString(sessionId),
                Variable.withInt(version.generation!),
              ],
              Variable.withString(sessionId),
              if (startAt != null) ...[
                Variable.withString(startAt.$1),
                Variable.withInt(startAt.$2),
                Variable.withInt(startAt.$3),
              ],
              if (cursor != null) ...[
                Variable.withInt(cursor.$1),
                Variable.withInt(cursor.$2),
                Variable.withInt(cursor.$3),
                Variable.withInt(cursor.$4),
                Variable.withString(cursor.$5),
              ],
              Variable.withInt(limit),
            ],
          )
          .get();
      _SnapshotKey key(QueryRow row) => (
        row.read<int>('end_pos'),
        row.read<int>('start_pos'),
        row.read<int>('swipe_id'),
        row.read<int>('agent_swipe_id'),
        row.read<String>('message_id'),
      );
      final items = [
        for (final row in rows) _item(row, key(row), legacyMap != null),
      ];
      _version = version;
      _legacyMap = legacyMap;
      _last = rows.isEmpty ? cursor : key(rows.last);
      return (
        items: items,
        remaining: rows.isEmpty
            ? 0
            : rows.first.read<int>('eligible') - rows.length,
        skippedNewer: rows.isEmpty ? 0 : rows.first.read<int>('skipped_newer'),
        restarted: restarted,
      );
    });
  }

  TrackerSnapshotListItem _item(QueryRow row, _SnapshotKey key, bool legacy) =>
      (
        snapshot: _repo._rowToModel(_repo.db.trackerSnapshots.map(row.data)),
        startMessageNumber: key.$1 > 0 ? key.$2 : null,
        endMessageNumber: key.$1 > 0 ? key.$1 : null,
        anchor: switch (key.$1) {
          > 0 => SnapshotAnchorStatus.exact,
          -1 => SnapshotAnchorStatus.baseline,
          _ when row.read<int>('hits') > 1 =>
            legacy
                ? SnapshotAnchorStatus.ambiguousLegacy
                : SnapshotAnchorStatus.ambiguous,
          _ => SnapshotAnchorStatus.missing,
        },
      );
}

Future<String> _prepareLegacySnapshotPositions(String blob) =>
    Isolate.run(() => _legacySnapshotPositions(blob));

String _legacySnapshotPositions(String blob) {
  final messages = jsonDecode(blob);
  if (messages is! List) throw const FormatException('Expected chat array');
  final positions = <String, List<int>>{};
  String? firstRole;
  String? previousRole;
  for (var i = 0; i < messages.length; i++) {
    final message = messages[i];
    if (message is! Map) throw const FormatException('Expected chat message');
    final id = message['id'];
    final role = message['role'] as String?;
    if (i == 0) firstRole = role;
    if (id is String && id.isNotEmpty) {
      final existing = positions[id];
      if (existing != null) {
        existing[0]++;
      } else {
        final end = i + 1;
        final start = previousRole != 'user'
            ? end
            : i == 2 && firstRole == 'assistant'
            ? 1
            : i;
        positions[id] = [1, start, end];
      }
    }
    previousRole = role;
  }
  return jsonEncode(positions);
}
