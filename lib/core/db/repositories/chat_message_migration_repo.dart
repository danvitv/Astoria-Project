import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';

import 'package:drift/drift.dart';
import 'package:ffi/ffi.dart';

import '../../models/chat_message.dart';
import '../app_db.dart';
import 'chat_message_storage_repo.dart';
import 'chat_message_storage_sql.dart';

enum ChatMessageMigrationStatus { missing, legacy, paused, rows }

final class _PausePublication implements Exception {
  const _PausePublication();
}

/// Until state is published, generation 1 is
/// invisible to transcript readers. Its committed prefix is the resume record.
final class ChatMessageMigrationRepo {
  ChatMessageMigrationRepo(this.db);

  final AppDatabase db;
  static final _running = Expando<Set<String>>();
  static final _automaticRun = Expando<Completer<void>>();
  static const _automaticMaxBytes = 96 * 1024 * 1024;
  static const _generation = 1;
  static const _batchCount = 32;
  static const _batchBytes = 2 * 1024 * 1024;
  static const _reserve = 64 * 1024 * 1024;

  /// Best effort for the currently opened session; no scan of other chats.
  /// A newly opened chat may wait for the previous attempt to reach a safe
  /// boundary, without keeping its screen waiting.
  Future<ChatMessageMigrationStatus> migrateOnOpen(
    String sessionId, {
    required bool Function() shouldPause,
    required Future<int> Function() freeBytes,
    void Function(int copied, int total)? onProgress,
  }) async {
    final beforeWaiting = await status(sessionId);
    if (beforeWaiting == ChatMessageMigrationStatus.rows ||
        beforeWaiting == ChatMessageMigrationStatus.missing) {
      return beforeWaiting;
    }
    while (!shouldPause() && _automaticRun[db] != null) {
      await _automaticRun[db]!.future;
    }
    final current = await status(sessionId);
    if (current == ChatMessageMigrationStatus.rows ||
        current == ChatMessageMigrationStatus.missing) {
      return current;
    }
    if (shouldPause() || (_running[db]?.isNotEmpty ?? false)) {
      return status(sessionId);
    }
    final done = Completer<void>();
    _automaticRun[db] = done;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        try {
          await _migrate(
            sessionId,
            freeBytes: freeBytes,
            shouldPause: shouldPause,
            onProgress: onProgress ?? (_, _) {},
            automatic: true,
          );
          return status(sessionId);
        } on StateError catch (error) {
          final retryable =
              error.message == 'Chat history changed; retry migration';
          if (!retryable || attempt != 0 || shouldPause()) rethrow;
        }
      }
      return status(sessionId);
    } finally {
      _automaticRun[db] = null;
      done.complete();
    }
  }

  /// Drops only an unpublished copy. The legacy source remains canonical.
  Future<void> discard(String sessionId) async {
    final running = _running[db] ??= <String>{};
    if (running.isNotEmpty) throw StateError('Chat history migration is busy');
    running.add(sessionId);
    try {
      await db.transaction(() async {
        if (!await _isLegacy(sessionId)) return;
        await (db.delete(
          db.chatMessageRows,
        )..where((row) => _stage(row, sessionId))).go();
      });
    } finally {
      running.remove(sessionId);
    }
  }

  Future<ChatMessageMigrationStatus> status(String sessionId) async {
    final row = await db
        .customSelect(
          '''
      SELECT EXISTS(SELECT 1 FROM chat_message_storage_rows st
          WHERE st.session_id=s.session_id) AS active,
        EXISTS(SELECT 1 FROM chat_message_rows m
          WHERE m.session_id=s.session_id AND m.storage_generation=1) AS staged
      FROM chat_sessions s WHERE s.session_id=?
      ''',
          variables: [Variable.withString(sessionId)],
        )
        .getSingleOrNull();
    if (row == null) return ChatMessageMigrationStatus.missing;
    if (row.read<int>('active') != 0) return ChatMessageMigrationStatus.rows;
    return row.read<int>('staged') != 0
        ? ChatMessageMigrationStatus.paused
        : ChatMessageMigrationStatus.legacy;
  }

  Future<void> migrate(
    String sessionId, {
    required Future<int> Function() freeBytes,
    required bool Function() shouldPause,
    required void Function(int copied, int total) onProgress,
  }) => _migrate(
    sessionId,
    freeBytes: freeBytes,
    shouldPause: shouldPause,
    onProgress: onProgress,
  );

  Future<void> _migrate(
    String sessionId, {
    required Future<int> Function() freeBytes,
    required bool Function() shouldPause,
    required void Function(int copied, int total) onProgress,
    bool automatic = false,
  }) async {
    final running = _running[db] ??= <String>{};
    if (running.isNotEmpty) throw StateError('Chat history migration is busy');
    running.add(sessionId);
    try {
      if (!await _isLegacy(sessionId) || shouldPause()) return;
      final owner = await db
          .customSelect(
            '''
        SELECT s.rowid AS source_id, h.incarnation, h.revision,
          octet_length(s.messages_json) AS bytes
        FROM chat_sessions s JOIN history_source_generations h USING(session_id)
        WHERE s.session_id=? AND h.alive=1 AND NOT EXISTS (
          SELECT 1 FROM chat_message_storage_rows st WHERE st.session_id=s.session_id)
        ''',
            variables: [Variable.withString(sessionId)],
          )
          .getSingleOrNull();
      if (owner == null) return;
      final sourceId = owner.read<int>('source_id');
      final incarnation = owner.read<int>('incarnation');
      final revision = owner.read<int>('revision');
      final sourceBytes = owner.read<int>('bytes');
      Future<void> requireSource() async {
        final current = await db
            .customSelect(
              '''
          SELECT 1 FROM chat_sessions s JOIN history_source_generations h USING(session_id)
          WHERE s.session_id=? AND s.rowid=? AND h.alive=1
            AND h.incarnation=? AND h.revision=? AND NOT EXISTS (
              SELECT 1 FROM chat_message_storage_rows st WHERE st.session_id=s.session_id)
          ''',
              variables: [
                Variable.withString(sessionId),
                Variable.withInt(sourceId),
                Variable.withInt(incarnation),
                Variable.withInt(revision),
              ],
            )
            .getSingleOrNull();
        if (current == null) {
          throw StateError('Chat history changed; retry migration');
        }
      }

      if (automatic) {
        if (sourceBytes > _automaticMaxBytes) return;
        final staged =
            await status(sessionId) == ChatMessageMigrationStatus.paused;
        if (shouldPause() ||
            await freeBytes() <
                _reserve + (staged ? sourceBytes : 3 * sourceBytes)) {
          return;
        }
      }
      if (shouldPause()) return;
      final source = await db
          .customSelect(
            '''
        SELECT s.messages_json FROM chat_sessions s
        JOIN history_source_generations h USING(session_id)
        WHERE s.session_id=? AND s.rowid=? AND h.alive=1
          AND h.incarnation=? AND h.revision=?
        ''',
            variables: [
              Variable.withString(sessionId),
              Variable.withInt(sourceId),
              Variable.withInt(incarnation),
              Variable.withInt(revision),
            ],
          )
          .getSingleOrNull();
      if (source == null) {
        await requireSource();
        return;
      }
      if (shouldPause()) return;
      final blob = source.read<String>('messages_json');
      final rows = await Isolate.run(_prepareSource(blob));
      if (shouldPause()) return;
      if (automatic && rows.any((row) => row.bytes > _batchBytes)) return;
      // Credit only the exact prefix verified against this source. A count or
      // SUM over arbitrary staging could credit a stale or corrupted copy.
      final credited = await _verifiedPrefixBytes(sessionId, rows, shouldPause);
      if (shouldPause()) return;
      final remaining = (sourceBytes - credited).clamp(0, sourceBytes);
      final available = await freeBytes();
      // Keep one full source-sized allowance for clearing the blob in WAL;
      // remaining rows need both database and WAL space. Existing staging is
      // already reflected in the volume's free-space result.
      if (available < _reserve + sourceBytes + remaining * 2) {
        throw StateError('Not enough free space for chat history migration');
      }
      await requireSource();
      if (shouldPause()) return;
      var copied = 0;
      onProgress(0, rows.length);
      // Verify the exact staged prefix against today's source, not its count.
      // On any mismatch replace only the stale suffix; the active blob is not
      // touched. An interrupted repair resumes using the same check.
      final verifiedRowIds = <int>[];
      while (copied < rows.length) {
        if (shouldPause()) return;
        var end = copied;
        var bytes = 0;
        while (end < rows.length && end - copied < _batchCount) {
          final next = rows[end].bytes;
          if (end > copied && bytes + next > _batchBytes) break;
          bytes += next;
          end++;
        }
        final start = copied;
        final result = await db.transaction<List<int>?>(() async {
          if (shouldPause()) return null;
          await requireSource();
          if (shouldPause()) return null;
          final query = db.select(db.chatMessageRows)
            ..where(
              (r) =>
                  _stage(r, sessionId) &
                  r.positionKey.isBiggerThanValue(_position(start)),
            )
            ..orderBy([(r) => OrderingTerm.asc(r.positionKey)])
            ..limit(end - start);
          final staged = await query.get();
          if (shouldPause()) return null;
          var matching = 0;
          while (matching < staged.length &&
              _matches(
                staged[matching],
                rows[start + matching],
                start + matching,
              )) {
            matching++;
          }
          if (matching == end - start) {
            return staged.map((row) => row.rowId).toList();
          }
          final next = start + matching;
          await (db.delete(db.chatMessageRows)..where(
                (r) =>
                    _stage(r, sessionId) &
                    r.positionKey.isBiggerThanValue(_position(next)),
              ))
              .go();
          await db.batch(
            (batch) => batch.insertAll(db.chatMessageRows, [
              for (var i = next; i < end; i++)
                ChatMessageRowsCompanion.insert(
                  sessionId: sessionId,
                  storageGeneration: _generation,
                  positionKey: _position(i + 1),
                  messageId: rows[i].id,
                  role: rows[i].role,
                  messageTimestamp: Value(rows[i].timestamp),
                  messageJson: rows[i].json,
                ),
            ]),
          );
          return _stageIds(sessionId, after: start, through: end);
        });
        if (result == null) return;
        verifiedRowIds.addAll(result);
        copied = end;
        onProgress(copied, rows.length);
      }
      if (shouldPause()) return;
      await db.transaction(() async {
        if (shouldPause()) return;
        await requireSource();
        await (db.delete(db.chatMessageRows)..where(
              (r) =>
                  _stage(r, sessionId) &
                  r.positionKey.isBiggerThanValue(_position(rows.length)),
            ))
            .go();
        final staged = await _stageIds(sessionId);
        if (staged.length != rows.length ||
            verifiedRowIds.length != rows.length ||
            staged.indexed.any(
              (entry) => entry.$2 != verifiedRowIds[entry.$1],
            )) {
          throw StateError('Staged chat history changed; retry migration');
        }
        if (shouldPause()) return;
        // Exact byte CAS in the same transaction as publication. Retaining a
        // frozen blob would resurrect deletions on older clients and keep
        // dragging the large payload through parent reads. Backup first if
        // downgrading below v145; v145-aware clients understand these rows.
        await db
            .into(db.chatMessageStorageRows)
            .insert(
              ChatMessageStorageRowsCompanion.insert(
                sessionId: sessionId,
                messageCount: Value(rows.length),
              ),
            );
        // Use the very same SQL contract as repair/support readers, before
        // clearing the source. Any disagreement rolls back publication.
        final integrity = await db
            .customSelect(
              '''
          WITH ${ChatMessageStorageSql.metadataCte}
          SELECT integrity_ok FROM chat_message_payloads WHERE session_id=?
        ''',
              variables: [Variable.withString(sessionId)],
            )
            .getSingle();
        if (integrity.read<int>('integrity_ok') != 1) {
          throw const FormatException(
            'Chat history is not readable by SQL consumers',
          );
        }
        if (shouldPause()) throw const _PausePublication();
        final changed = await db.customUpdate(
          '''
          UPDATE chat_sessions SET messages_json='[]' WHERE session_id=? AND rowid=?
            AND CAST(messages_json AS BLOB)=CAST(? AS BLOB)
          ''',
          variables: [
            Variable.withString(sessionId),
            Variable.withInt(sourceId),
            Variable.withString(blob),
          ],
          updates: {db.chatSessions},
          updateKind: UpdateKind.update,
        );
        if (changed != 1) {
          throw StateError('Chat history changed; retry migration');
        }
        if (shouldPause()) throw const _PausePublication();
      });
    } on _PausePublication {
      // Throw inside the transaction, so readers cannot see half a switch.
    } finally {
      running.remove(sessionId);
    }
  }

  Future<int> _verifiedPrefixBytes(
    String sessionId,
    List<_Prepared> rows,
    bool Function() shouldPause,
  ) async {
    var count = 0;
    var bytes = 0;
    while (count < rows.length && !shouldPause()) {
      final staged =
          await (db.select(db.chatMessageRows)
                ..where(
                  (r) =>
                      _stage(r, sessionId) &
                      r.positionKey.isBiggerThanValue(_position(count)),
                )
                ..orderBy([(r) => OrderingTerm.asc(r.positionKey)])
                ..limit(_batchCount))
              .get();
      if (staged.isEmpty) break;
      for (final row in staged) {
        if (count >= rows.length || !_matches(row, rows[count], count)) {
          return bytes;
        }
        bytes += rows[count].bytes + 1;
        count++;
      }
    }
    return bytes;
  }

  Future<bool> _isLegacy(String sessionId, {int? sourceId}) async {
    final row = await db
        .customSelect(
          '''
      SELECT 1 FROM chat_sessions s WHERE s.session_id=?
        ${sourceId == null ? '' : 'AND s.rowid=?'}
        AND NOT EXISTS(SELECT 1 FROM chat_message_storage_rows st WHERE st.session_id=s.session_id)
      ''',
          variables: [
            Variable.withString(sessionId),
            if (sourceId != null) Variable.withInt(sourceId),
          ],
        )
        .getSingleOrNull();
    return row != null;
  }

  static int _position(int count) =>
      count * ChatMessageStorageRepo.positionStep;

  Future<List<int>> _stageIds(
    String sessionId, {
    int after = 0,
    int? through,
  }) async {
    final table = db.chatMessageRows;
    final query = db.selectOnly(table)
      ..addColumns([table.rowId])
      ..where(
        _stage(table, sessionId) &
            table.positionKey.isBiggerThanValue(_position(after)) &
            (through == null
                ? const Constant(true)
                : table.positionKey.isSmallerOrEqualValue(_position(through))),
      )
      ..orderBy([OrderingTerm.asc(table.positionKey)]);
    return (await query.get()).map((row) => row.read(table.rowId)!).toList();
  }

  static Expression<bool> _stage($ChatMessageRowsTable r, String id) =>
      r.sessionId.equals(id) & r.storageGeneration.equals(_generation);

  static bool _matches(ChatMessageRow row, _Prepared message, int index) =>
      row.positionKey == _position(index + 1) &&
      row.messageId == message.id &&
      row.role == message.role &&
      row.messageTimestamp == message.timestamp &&
      row.messageJson == message.json;
}

typedef _Prepared = ({
  String id,
  String role,
  int? timestamp,
  String json,
  int bytes,
});

// Return a closure whose isolate captures only the source, not the database.
List<_Prepared> Function() _prepareSource(String blob) => () {
  final raw = jsonDecode(blob);
  if (raw is! List) {
    throw const FormatException('Expected a chat history array');
  }
  return [for (final item in raw) _prepareMessage(item)];
};

_Prepared _prepareMessage(Object? raw) {
  if (raw is! Map<String, dynamic>) {
    throw const FormatException('Expected a chat message object');
  }
  final ChatMessage message;
  try {
    message = ChatMessage.fromJson(raw);
  } on TypeError {
    throw const FormatException('Invalid chat message shape');
  }
  final timestamp = raw['timestamp'];
  if (message.role.isEmpty ||
      (timestamp != null && timestamp is! int) ||
      timestamp != message.timestamp) {
    throw const FormatException('Invalid chat message projection');
  }
  // Retain original JSON values, including extensions unknown to the codec.
  final String json;
  try {
    json = jsonEncode(raw);
  } on JsonUnsupportedObjectError {
    throw const FormatException('Invalid chat message JSON value');
  }
  return (
    id: message.id,
    role: message.role,
    timestamp: message.timestamp,
    json: json,
    bytes: utf8.encode(json).length,
  );
}

/// Space available to the current user on the stock database volume. Unknown
/// platforms/results fail closed; never treat an unavailable probe as space.
Future<int> chatMessageMigrationFreeBytes(AppDatabase db) async {
  final databases = await db.customSelect('PRAGMA database_list').get();
  final main = databases
      .where((row) => row.read<String>('name') == 'main')
      .single;
  final file = main.read<String>('file');
  if (file.isEmpty) return 0;
  final path = File(file).parent.path;
  if (Platform.isWindows) {
    final getFreeSpace = ffi.DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          ffi.Int32 Function(
            ffi.Pointer<Utf16>,
            ffi.Pointer<ffi.Uint64>,
            ffi.Pointer<ffi.Uint64>,
            ffi.Pointer<ffi.Uint64>,
          ),
          int Function(
            ffi.Pointer<Utf16>,
            ffi.Pointer<ffi.Uint64>,
            ffi.Pointer<ffi.Uint64>,
            ffi.Pointer<ffi.Uint64>,
          )
        >('GetDiskFreeSpaceExW');
    final directory = path.toNativeUtf16();
    final available = calloc<ffi.Uint64>();
    try {
      return getFreeSpace(directory, available, ffi.nullptr, ffi.nullptr) != 0
          ? available.value
          : 0;
    } finally {
      malloc.free(directory);
      calloc.free(available);
    }
  }
  if (!Platform.isAndroid && !Platform.isLinux && !Platform.isMacOS) return 0;
  final command = Platform.isAndroid ? '/system/bin/df' : '/bin/df';
  final result =
      await Process.run(command, [
        if (Platform.isAndroid) '-k' else '-kP',
        path,
      ]).timeout(
        const Duration(seconds: 3),
        onTimeout: () => ProcessResult(0, 1, '', ''),
      );
  if (result.exitCode != 0) return 0;
  final lines = (result.stdout as String).trim().split('\n');
  if (lines.length < 2) return 0;
  final columns = lines.last.trim().split(RegExp(r'\s+'));
  return columns.length >= 6 ? (int.tryParse(columns[3]) ?? 0) * 1024 : 0;
}
