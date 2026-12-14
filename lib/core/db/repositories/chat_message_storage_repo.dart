import 'dart:convert';

import 'package:drift/drift.dart';

import '../app_db.dart';
import '../../models/chat_message.dart';

final class StoredChatMessage {
  const StoredChatMessage(this.row, this.message);

  final ChatMessageRow row;
  final ChatMessage message;
}

final class ChatMessageStorageSnapshot {
  const ChatMessageStorageSnapshot.legacy(this.messages)
    : state = null,
      stored = const [];

  const ChatMessageStorageSnapshot.rows({
    required this.state,
    required this.stored,
  }) : messages = const [];

  final ChatMessageStorageStateRow? state;
  final List<StoredChatMessage> stored;
  final List<ChatMessage> messages;

  bool get isRowBacked => state != null;

  List<ChatMessage> get materialized => isRowBacked
      ? List.unmodifiable(stored.map((entry) => entry.message))
      : List.unmodifiable(messages);
}

/// Owns the canonical per-message rows and their active storage state.
///
/// Mutating methods deliberately do not open their own transaction: ChatRepo
/// composes them with the owning chat_sessions write and any tracker/canon/
/// manifest side effects in one outer transaction.
final class ChatMessageStorageRepo {
  ChatMessageStorageRepo(this._db);

  static const int positionStep = 1024;

  final AppDatabase _db;

  /// A transcript reused as a durable append prefix must not retain either
  /// mutable input collections or mutable JSON nested inside a message.
  static ChatMessage immutableMessage(ChatMessage message) => message.copyWith(
    extraImagePaths: List<String>.unmodifiable(message.extraImagePaths),
    swipes: List<String>.unmodifiable(message.swipes),
    contextRefs: List<String>.unmodifiable(message.contextRefs),
    triggeredLorebooks: List<TriggeredEntry>.unmodifiable(
      message.triggeredLorebooks,
    ),
    triggeredMemories: List<TriggeredEntry>.unmodifiable(
      message.triggeredMemories,
    ),
    swipesMeta: _immutableObjects(message.swipesMeta),
    studioOutputs: _immutableObjects(message.studioOutputs),
    agentSwipes: List<AgentSwipe>.unmodifiable(
      message.agentSwipes.map(
        (swipe) => swipe.copyWith(
          studioOutputs: _immutableObjects(swipe.studioOutputs),
        ),
      ),
    ),
    memoryCoverage: _immutableObject(message.memoryCoverage),
  );

  static List<Map<String, dynamic>> _immutableObjects(
    List<Map<String, dynamic>> values,
  ) => List.unmodifiable(values.map(_immutableObject));

  static Map<String, dynamic> _immutableObject(Map<String, dynamic> object) =>
      Map.unmodifiable(
        object.map((key, value) => MapEntry(key, _immutableJson(value))),
      );

  static Object? _immutableJson(Object? value) => switch (value) {
    Map<Object?, Object?> object => _immutableObject(
      Map<String, dynamic>.from(object),
    ),
    List<Object?> items => List<dynamic>.unmodifiable(
      items.map(_immutableJson),
    ),
    _ => value,
  };

  Future<ChatMessageStorageStateRow?> stateFor(String sessionId) => (_db.select(
    _db.chatMessageStorageRows,
  )..where((table) => table.sessionId.equals(sessionId))).getSingleOrNull();

  /// The source clock includes the session incarnation (storage revision alone
  /// can repeat after delete/recreate) and watches changes to active rows.
  Future<({int incarnation, int revision})?> sourceVersionFor(
    String sessionId,
  ) async {
    final table = _db.historySourceGenerations;
    final query = _db.selectOnly(table)
      ..addColumns([table.incarnation, table.revision])
      ..where(table.sessionId.equals(sessionId) & table.alive.equals(true));
    final row = await query.getSingleOrNull();
    if (row == null) return null;
    return (
      incarnation: row.read(table.incarnation)!,
      revision: row.read(table.revision)!,
    );
  }

  /// Appends exactly one row to an already validated, current snapshot. The
  /// caller must own the transaction that verified [state] and the source
  /// version. No existing message payload is transferred from SQLite.
  /// Returns null before writing if the ordering key has no room.
  Future<ChatMessageStorageStateRow?> appendToCurrent({
    required ChatMessageStorageStateRow state,
    required ChatMessage message,
    required int updatedAt,
  }) async {
    final table = _db.chatMessageRows;
    final tail =
        await (_db.selectOnly(table)
              ..addColumns([table.positionKey])
              ..where(
                table.sessionId.equals(state.sessionId) &
                    table.storageGeneration.equals(state.activeGeneration),
              )
              ..orderBy([OrderingTerm.desc(table.positionKey)])
              ..limit(1))
            .getSingleOrNull();
    final position = tail?.read(table.positionKey);
    if ((position == null) != (state.messageCount == 0)) {
      throw StateError('Chat message count mismatch for ${state.sessionId}');
    }
    final left = position ?? 0;
    if (left > 0x7fffffffffffffff - positionStep) return null;

    final next = state.copyWith(
      messageCount: state.messageCount + 1,
      revision: state.revision + 1,
    );
    await _db
        .into(table)
        .insert(
          _messageInsert(
            sessionId: state.sessionId,
            generation: state.activeGeneration,
            positionKey: left + positionStep,
            message: message,
            updatedAt: updatedAt,
          ),
        );
    await _advanceRevision(state, messageCount: next.messageCount);
    return next;
  }

  /// Replaces the first occurrence in a proven current transcript. The caller
  /// owns the transaction and has verified [state] and the full source version
  /// (including after any side effects). [previous] comes from that transcript.
  Future<void> replaceFirstInCurrent({
    required ChatMessageStorageStateRow state,
    required ChatMessage previous,
    required ChatMessage replacement,
    required int updatedAt,
  }) async {
    // Match replaceMessages' no-op semantics. The current proof means only the
    // winning row's key, not its message payload, needs to come from SQLite.
    if (previous == replacement) return;

    final table = _db.chatMessageRows;
    final first = await _db
        .customSelect(
          '''SELECT row_id FROM chat_message_rows INDEXED BY idx_chat_message_rows_message_id
        WHERE session_id = ? AND storage_generation = ? AND message_id = ?
        ORDER BY position_key ASC LIMIT 1''',
          variables: [
            Variable.withString(state.sessionId),
            Variable.withInt(state.activeGeneration),
            Variable.withString(previous.id),
          ],
          readsFrom: {table},
        )
        .getSingleOrNull();
    if (first == null) throw StateError('Chat message row changed');
    final changed =
        await (_db.update(table)
              ..where((t) => t.rowId.equals(first.read<int>('row_id'))))
            .write(_messageUpdate(replacement, updatedAt));
    if (changed != 1) throw StateError('Chat message row changed');
    await _advanceRevision(state);
  }

  /// Mutates the last occurrence of [messageId] in the active generation.
  /// The caller owns the transaction that read [state] and updates the parent
  /// session. No-op replacements succeed without advancing the revision.
  Future<bool> mutateLastById({
    required ChatMessageStorageStateRow state,
    required String messageId,
    required int updatedAt,
    required ChatMessage? Function(ChatMessage message) mutate,
  }) async {
    // Force the ID lookup before ordering. Without it, SQLite can walk the
    // whole position index for a missing ID or a message far from the tail.
    // Select just the key there, then fetch the winning payload by row ID.
    final table = _db.chatMessageRows;
    final result = await _db
        .customSelect(
          '''SELECT * FROM chat_message_rows WHERE row_id = (
        SELECT row_id FROM chat_message_rows INDEXED BY idx_chat_message_rows_message_id
        WHERE session_id = ? AND storage_generation = ? AND message_id = ?
        ORDER BY position_key DESC LIMIT 1
      )''',
          variables: [
            Variable.withString(state.sessionId),
            Variable.withInt(state.activeGeneration),
            Variable.withString(messageId),
          ],
          readsFrom: {table},
        )
        .getSingleOrNull();
    if (result == null) return false;
    final stored = _decodeOrderedRows(state.sessionId, [
      table.map(result.data),
    ]).single;
    final updated = mutate(stored.message);
    if (updated == null) return false;
    // Nested swipe values do not implement value equality.
    if (updated == stored.message ||
        jsonEncode(updated.toJson()) == jsonEncode(stored.message.toJson())) {
      return true;
    }

    final changed =
        await (_db.update(table)
              ..where((t) => t.rowId.equals(stored.row.rowId)))
            .write(_messageUpdate(updated, updatedAt));
    if (changed != 1) throw StateError('Chat message row changed');
    await _advanceRevision(state);
    return true;
  }

  /// Storage primitive of the guarded native visibility transaction. `json_replace`
  /// preserves unknown fields (including nested fields); Undo restores exact bytes.
  Future<void> writeNativeVisibility({
    required ChatMessageStorageStateRow state,
    required ChatMessageRow row,
    required bool hidden,
    required String? restoreJson,
  }) async {
    final changed = await _db.customUpdate(
      r'''UPDATE chat_message_rows
          SET message_json = CASE WHEN ? IS NOT NULL THEN ?
            ELSE json_replace(message_json, '$.isHidden', json(?)) END
          WHERE row_id = ? AND message_json = ?''',
      variables: [
        Variable<String>(restoreJson),
        Variable<String>(restoreJson),
        Variable.withString(hidden ? 'true' : 'false'),
        Variable.withInt(row.rowId),
        Variable.withString(row.messageJson),
      ],
      updates: {_db.chatMessageRows},
    );
    if (changed != 1) throw StateError('Chat message row changed');
    await _advanceRevision(state);
  }

  Future<void> _advanceRevision(
    ChatMessageStorageStateRow state, {
    int? messageCount,
  }) async {
    final changed =
        await (_db.update(_db.chatMessageStorageRows)..where(
              (t) =>
                  t.sessionId.equals(state.sessionId) &
                  t.activeGeneration.equals(state.activeGeneration) &
                  t.revision.equals(state.revision) &
                  t.messageCount.equals(state.messageCount),
            ))
            .write(
              ChatMessageStorageRowsCompanion(
                revision: Value(state.revision + 1),
                messageCount: messageCount == null
                    ? const Value.absent()
                    : Value(messageCount),
              ),
            );
    if (changed != 1) throw StateError('Chat message revision changed');
  }

  static const maxReadPage = 128;

  /// Reads an active-generation page in chronological order. Passing a
  /// position excludes that row; null starts at the newest message. A null
  /// result means the captured storage state is no longer current.
  Future<List<StoredChatMessage>?> readPageBefore(
    ChatMessageStorageStateRow state, {
    int? position,
    required int limit,
  }) => _readWindow(state, position: position, limit: limit, backwards: true);

  /// Reads the next rows after a known position, for recall continuity.
  Future<List<StoredChatMessage>?> readPageAfter(
    ChatMessageStorageStateRow state, {
    required int position,
    required int limit,
  }) => _readWindow(state, position: position, limit: limit, backwards: false);

  Future<List<StoredChatMessage>?> _readWindow(
    ChatMessageStorageStateRow state, {
    required int? position,
    required int limit,
    required bool backwards,
  }) {
    RangeError.checkValueInInterval(limit, 1, maxReadPage, 'limit');
    return _readPartial(state, (query) async {
      if (position != null) {
        query.where(
          (t) => backwards
              ? t.positionKey.isSmallerThanValue(position)
              : t.positionKey.isBiggerThanValue(position),
        );
      }
      query
        ..orderBy([
          (t) => backwards
              ? OrderingTerm.desc(t.positionKey)
              : OrderingTerm.asc(t.positionKey),
        ])
        ..limit(limit);
      final rows = await query.get();
      return backwards ? rows.reversed : rows;
    });
  }

  /// Fetches only the requested source rows, with positions and in transcript
  /// order. Absent IDs are omitted; an obsolete state returns null instead.
  Future<List<StoredChatMessage>?> readByIds(
    ChatMessageStorageStateRow state,
    Set<String> ids,
  ) {
    RangeError.checkValueInInterval(ids.length, 0, maxReadPage, 'ids.length');
    final requested = List<String>.of(ids);
    return _readPartial(state, (query) async {
      if (requested.isEmpty) return const [];
      query
        ..where((t) => t.messageId.isIn(requested))
        ..orderBy([(t) => OrderingTerm.asc(t.positionKey)])
        ..limit(maxReadPage + 1);
      final rows = await query.get();
      if (rows.length > maxReadPage) {
        throw StateError('Too many rows for the requested chat message IDs');
      }
      return rows;
    });
  }

  Future<List<StoredChatMessage>?> _readPartial(
    ChatMessageStorageStateRow state,
    Future<Iterable<ChatMessageRow>> Function(
      SimpleSelectStatement<$ChatMessageRowsTable, ChatMessageRow>,
    )
    read,
  ) async {
    final rows = await _db.transaction(() async {
      if (await stateFor(state.sessionId) != state) return null;
      return read(
        _db.select(_db.chatMessageRows)..where(
          (t) =>
              t.sessionId.equals(state.sessionId) &
              t.storageGeneration.equals(state.activeGeneration),
        ),
      );
    });
    return rows == null ? null : _decodeOrderedRows(state.sessionId, rows);
  }

  Future<List<ChatMessage>?> loadMessagesBySessionId(String sessionId) async {
    final rawMessages = await loadRawMessagesBySessionId(sessionId);
    if (rawMessages == null) return null;
    return List.unmodifiable(
      rawMessages.map((entry) {
        if (entry is! Map) {
          throw const FormatException('Chat message is not an object');
        }
        return ChatMessage.fromJson(Map<String, dynamic>.from(entry));
      }),
    );
  }

  /// Loads the original message JSON values through one SQLite snapshot.
  ///
  /// Evidence readers use this narrower representation so unrelated fields
  /// from an older message dialect cannot invalidate content/variation anchors
  /// merely because the current full [ChatMessage] codec is stricter.
  Future<List<Object?>?> loadRawMessagesBySessionId(String sessionId) async {
    // One SQLite statement is the snapshot boundary. In particular, never read
    // state and active rows in separate autocommit snapshots: an equal-count
    // edit or generation switch could otherwise be observed half-old/half-new.
    final rows = await _db
        .customSelect(
          '''
          SELECT session.messages_json AS legacy_json,
            storage.active_generation, storage.revision,
            storage.message_count, message.row_id, message.position_key,
            message.message_id, message.role, message.message_timestamp,
            message.message_json
          FROM chat_sessions AS session
          LEFT JOIN chat_message_storage_rows AS storage
            ON storage.session_id = session.session_id
          LEFT JOIN chat_message_rows AS message
            ON message.session_id = session.session_id
            AND message.storage_generation = storage.active_generation
          WHERE session.session_id = ?
          ORDER BY message.position_key
          ''',
          variables: [Variable.withString(sessionId)],
          readsFrom: {
            _db.chatSessions,
            _db.chatMessageStorageRows,
            _db.chatMessageRows,
          },
        )
        .get();
    if (rows.isEmpty) return null;
    final first = rows.first;
    final generation = first.readNullable<int>('active_generation');
    if (generation == null) {
      final decoded = jsonDecode(first.read<String>('legacy_json'));
      if (decoded is! List) {
        throw const FormatException('Chat messages payload is not an array');
      }
      return List<Object?>.unmodifiable(decoded);
    }
    final revision = first.readNullable<int>('revision');
    final expectedCount = first.readNullable<int>('message_count');
    if (generation <= 0 ||
        revision == null ||
        revision <= 0 ||
        expectedCount == null ||
        expectedCount < 0) {
      throw StateError('Chat message storage state mismatch for $sessionId');
    }
    final messages = <Object?>[];
    var previousPosition = 0;
    for (final row in rows) {
      if (row.readNullable<int>('row_id') == null) continue;
      final position = row.readNullable<int>('position_key');
      final raw = row.readNullable<String>('message_json');
      if (position == null || position <= previousPosition || raw == null) {
        throw StateError('Chat message order is invalid for $sessionId');
      }
      previousPosition = position;
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Chat message row is not an object');
      }
      if (decoded['id'] != row.readNullable<String>('message_id') ||
          decoded['role'] != row.readNullable<String>('role') ||
          decoded['timestamp'] != row.readNullable<int>('message_timestamp')) {
        throw StateError('Chat message projection mismatch for $sessionId');
      }
      messages.add(decoded);
    }
    if (messages.length != expectedCount) {
      throw StateError('Chat message count mismatch for $sessionId');
    }
    return List.unmodifiable(messages);
  }

  Future<String?> materializeMessagesJson(String sessionId) async {
    final messages = await loadRawMessagesBySessionId(sessionId);
    if (messages == null) return null;
    return jsonEncode(messages);
  }

  Future<ChatMessageStorageSnapshot> load(ChatSessionRow session) async {
    final state = await stateFor(session.sessionId);
    if (state == null) {
      return ChatMessageStorageSnapshot.legacy(
        _decodeLegacyMessages(session.messagesJson),
      );
    }
    final stored = await _loadActiveRows(state);
    return ChatMessageStorageSnapshot.rows(state: state, stored: stored);
  }

  Future<Map<String, ChatMessageStorageSnapshot>> loadMany(
    List<ChatSessionRow> sessions,
  ) async {
    if (sessions.isEmpty) return const {};
    final byId = {for (final session in sessions) session.sessionId: session};
    final states = <String, ChatMessageStorageStateRow>{};
    for (final ids in _chunks(byId.keys.toList(growable: false), 400)) {
      final rows = await (_db.select(
        _db.chatMessageStorageRows,
      )..where((table) => table.sessionId.isIn(ids))).get();
      for (final row in rows) {
        states[row.sessionId] = row;
      }
    }

    final activeRows = <String, List<ChatMessageRow>>{};
    final rowBackedIds = states.keys.toList(growable: false);
    for (final ids in _chunks(rowBackedIds, 400)) {
      final rows =
          await (_db.select(_db.chatMessageRows)
                ..where((table) => table.sessionId.isIn(ids))
                ..orderBy([
                  (table) => OrderingTerm.asc(table.sessionId),
                  (table) => OrderingTerm.asc(table.positionKey),
                ]))
              .get();
      for (final row in rows) {
        final state = states[row.sessionId];
        if (state == null || row.storageGeneration != state.activeGeneration) {
          continue;
        }
        (activeRows[row.sessionId] ??= []).add(row);
      }
    }

    final result = <String, ChatMessageStorageSnapshot>{};
    for (final session in sessions) {
      final state = states[session.sessionId];
      if (state == null) {
        result[session.sessionId] = ChatMessageStorageSnapshot.legacy(
          _decodeLegacyMessages(session.messagesJson),
        );
        continue;
      }
      result[session.sessionId] = ChatMessageStorageSnapshot.rows(
        state: state,
        stored: _decodeAndValidateRows(
          state,
          activeRows[session.sessionId] ?? const [],
        ),
      );
    }
    return result;
  }

  Future<void> createForSession({
    required String sessionId,
    required List<ChatMessage> messages,
    required int updatedAt,
  }) async {
    const generation = 1;
    // Publish state last. Besides keeping a partial generation invisible inside
    // the owning transaction, this lets per-row history triggers ignore the
    // initial bulk insert; the state trigger invalidates the source once.
    await _insertGeneration(
      sessionId: sessionId,
      generation: generation,
      messages: messages,
      updatedAt: updatedAt,
    );
    await _db
        .into(_db.chatMessageStorageRows)
        .insert(
          ChatMessageStorageRowsCompanion.insert(
            sessionId: sessionId,
            activeGeneration: const Value(generation),
            revision: const Value(1),
            messageCount: Value(messages.length),
          ),
        );
  }

  /// Reconciles one active generation while retaining physical rows for equal
  /// prefix/suffix messages. Common append, edit and suffix-delete operations
  /// touch only their changed rows. A rare exhausted ordering gap falls back to
  /// an atomic generation replacement instead of unsafe in-place renumbering.
  /// Callers already have the resulting message list; do not rehydrate it
  /// from SQLite while the owning mutation transaction is open.
  Future<void> replaceMessages({
    required String sessionId,
    required ChatMessageStorageSnapshot before,
    required List<ChatMessage> messages,
    required int updatedAt,
  }) async {
    final state = before.state;
    if (state == null) {
      throw StateError('Row-backed message state required');
    }
    if (state.sessionId != sessionId ||
        state.messageCount != before.stored.length) {
      throw StateError('Chat message storage state mismatch');
    }
    final previous = before.stored.map((entry) => entry.message).toList();
    if (_sameMessages(previous, messages)) return;

    var prefix = 0;
    while (prefix < previous.length &&
        prefix < messages.length &&
        previous[prefix] == messages[prefix]) {
      prefix++;
    }
    var suffix = 0;
    while (suffix < previous.length - prefix &&
        suffix < messages.length - prefix &&
        previous[previous.length - 1 - suffix] ==
            messages[messages.length - 1 - suffix]) {
      suffix++;
    }

    final oldMiddle = before.stored.sublist(
      prefix,
      before.stored.length - suffix,
    );
    final newMiddle = messages.sublist(prefix, messages.length - suffix);
    final leftKey = prefix == 0 ? 0 : before.stored[prefix - 1].row.positionKey;
    final rightKey = suffix == 0
        ? null
        : before.stored[before.stored.length - suffix].row.positionKey;

    if (oldMiddle.length == newMiddle.length) {
      for (var index = 0; index < oldMiddle.length; index++) {
        if (oldMiddle[index].message == newMiddle[index]) continue;
        final changed =
            await (_db.update(_db.chatMessageRows)..where(
                  (table) => table.rowId.equals(oldMiddle[index].row.rowId),
                ))
                .write(_messageUpdate(newMiddle[index], updatedAt));
        if (changed != 1) throw StateError('Chat message row changed');
      }
    } else {
      final keys = _allocateKeys(
        left: leftKey,
        right: rightKey,
        count: newMiddle.length,
      );
      if (keys == null) {
        await _replaceGeneration(
          sessionId: sessionId,
          state: state,
          messages: messages,
          updatedAt: updatedAt,
        );
        return;
      }
      if (oldMiddle.isNotEmpty) {
        await (_db.delete(_db.chatMessageRows)..where(
              (table) =>
                  table.rowId.isIn(oldMiddle.map((entry) => entry.row.rowId)),
            ))
            .go();
      }
      for (var index = 0; index < newMiddle.length; index++) {
        await _db
            .into(_db.chatMessageRows)
            .insert(
              _messageInsert(
                sessionId: sessionId,
                generation: state.activeGeneration,
                positionKey: keys[index],
                message: newMiddle[index],
                updatedAt: updatedAt,
              ),
            );
      }
    }

    final changed =
        await (_db.update(_db.chatMessageStorageRows)..where(
              (table) =>
                  table.sessionId.equals(sessionId) &
                  table.revision.equals(state.revision),
            ))
            .write(
              ChatMessageStorageRowsCompanion(
                revision: Value(state.revision + 1),
                messageCount: Value(messages.length),
              ),
            );
    if (changed != 1) throw StateError('Chat message revision changed');
  }

  Future<void> _replaceGeneration({
    required String sessionId,
    required ChatMessageStorageStateRow state,
    required List<ChatMessage> messages,
    required int updatedAt,
  }) async {
    final generation = state.activeGeneration + 1;
    await _insertGeneration(
      sessionId: sessionId,
      generation: generation,
      messages: messages,
      updatedAt: updatedAt,
    );
    final changed =
        await (_db.update(_db.chatMessageStorageRows)..where(
              (table) =>
                  table.sessionId.equals(sessionId) &
                  table.revision.equals(state.revision),
            ))
            .write(
              ChatMessageStorageRowsCompanion(
                activeGeneration: Value(generation),
                revision: Value(state.revision + 1),
                messageCount: Value(messages.length),
              ),
            );
    if (changed != 1) throw StateError('Chat message revision changed');
    await (_db.delete(_db.chatMessageRows)..where(
          (table) =>
              table.sessionId.equals(sessionId) &
              table.storageGeneration.equals(state.activeGeneration),
        ))
        .go();
  }

  Future<void> _insertGeneration({
    required String sessionId,
    required int generation,
    required List<ChatMessage> messages,
    required int updatedAt,
  }) async {
    for (var index = 0; index < messages.length; index++) {
      await _db
          .into(_db.chatMessageRows)
          .insert(
            _messageInsert(
              sessionId: sessionId,
              generation: generation,
              positionKey: (index + 1) * positionStep,
              message: messages[index],
              updatedAt: updatedAt,
            ),
          );
    }
  }

  Future<List<StoredChatMessage>> _loadActiveRows(
    ChatMessageStorageStateRow state,
  ) async {
    final rows =
        await (_db.select(_db.chatMessageRows)
              ..where(
                (table) =>
                    table.sessionId.equals(state.sessionId) &
                    table.storageGeneration.equals(state.activeGeneration),
              )
              ..orderBy([(table) => OrderingTerm.asc(table.positionKey)]))
            .get();
    return _decodeAndValidateRows(state, rows);
  }

  List<StoredChatMessage> _decodeAndValidateRows(
    ChatMessageStorageStateRow state,
    List<ChatMessageRow> rows,
  ) {
    if (rows.length != state.messageCount) {
      throw StateError('Chat message count mismatch for ${state.sessionId}');
    }
    return _decodeOrderedRows(state.sessionId, rows);
  }

  List<StoredChatMessage> _decodeOrderedRows(
    String sessionId,
    Iterable<ChatMessageRow> rows,
  ) {
    var previousPosition = 0;
    final stored = <StoredChatMessage>[];
    for (final row in rows) {
      if (row.positionKey <= previousPosition) {
        throw StateError('Chat message order is invalid for $sessionId');
      }
      previousPosition = row.positionKey;
      final decoded = jsonDecode(row.messageJson);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Chat message row is not an object');
      }
      final message = immutableMessage(ChatMessage.fromJson(decoded));
      if (message.id != row.messageId ||
          message.role != row.role ||
          message.timestamp != row.messageTimestamp) {
        throw StateError('Chat message projection mismatch for $sessionId');
      }
      stored.add(StoredChatMessage(row, message));
    }
    return List.unmodifiable(stored);
  }

  ChatMessageRowsCompanion _messageInsert({
    required String sessionId,
    required int generation,
    required int positionKey,
    required ChatMessage message,
    required int updatedAt,
  }) => ChatMessageRowsCompanion.insert(
    sessionId: sessionId,
    storageGeneration: generation,
    positionKey: positionKey,
    messageId: message.id,
    role: message.role,
    messageTimestamp: Value(message.timestamp),
    messageJson: jsonEncode(message.toJson()),
    updatedAt: Value(updatedAt),
  );

  ChatMessageRowsCompanion _messageUpdate(ChatMessage message, int updatedAt) =>
      ChatMessageRowsCompanion(
        messageId: Value(message.id),
        role: Value(message.role),
        messageTimestamp: Value(message.timestamp),
        messageJson: Value(jsonEncode(message.toJson())),
        updatedAt: Value(updatedAt),
      );

  List<int>? _allocateKeys({
    required int left,
    required int? right,
    required int count,
  }) {
    if (count == 0) return const [];
    if (right == null) {
      if (left > 0x7fffffffffffffff - count * positionStep) return null;
      return [
        for (var index = 1; index <= count; index++)
          left + index * positionStep,
      ];
    }
    final gap = right - left - 1;
    if (gap < count) return null;
    final keys = <int>[];
    var previous = left;
    for (var index = 1; index <= count; index++) {
      final key = left + (gap * index ~/ (count + 1));
      if (key <= previous || key >= right) return null;
      keys.add(key);
      previous = key;
    }
    return keys;
  }

  static bool _sameMessages(List<ChatMessage> a, List<ChatMessage> b) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }

  static List<ChatMessage> _decodeLegacyMessages(String messagesJson) =>
      (jsonDecode(messagesJson) as List<dynamic>)
          .map(
            (entry) =>
                ChatMessage.fromJson(Map<String, dynamic>.from(entry as Map)),
          )
          .toList(growable: false);

  static Iterable<List<T>> _chunks<T>(List<T> values, int size) sync* {
    for (var offset = 0; offset < values.length; offset += size) {
      final end = offset + size < values.length ? offset + size : values.length;
      yield values.sublist(offset, end);
    }
  }
}
