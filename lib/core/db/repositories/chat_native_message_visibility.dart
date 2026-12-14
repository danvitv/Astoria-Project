part of 'chat_repo.dart';

/// A storage-fenced observation from one unique active row, never a body grant.
final class ChatNativeVisibilityObservation {
  ChatNativeVisibilityObservation._(
    this._repo,
    this._row,
    this._version,
    this._sessionUpdatedAt,
    this.characterId,
    this.hidden,
  );

  final ChatRepo _repo;
  final ChatMessageRow _row;
  final ({int incarnation, int revision}) _version;
  final int _sessionUpdatedAt;
  final String characterId;
  final bool hidden;
  bool _used = false;
  String get sessionId => _row.sessionId;
  String get messageId => _row.messageId;
}

final class ChatNativeVisibilityReceipt {
  const ChatNativeVisibilityReceipt._(this._before, this._after);
  final ChatNativeVisibilityObservation _before, _after;
  String get sessionId => _before.sessionId;
  String get messageId => _before.messageId;
  bool get beforeHidden => _before.hidden;

  bool matches(ChatNativeVisibilityObservation current) =>
      identical(_after._repo, current._repo) &&
      _after._version == current._version &&
      _after._row == current._row &&
      _after._sessionUpdatedAt == current._sessionUpdatedAt &&
      _after.characterId == current.characterId;
}

final class ChatNativeVisibilityStorageException implements Exception {
  const ChatNativeVisibilityStorageException();
}

final class _VisibilityRefused implements Exception {
  const _VisibilityRefused();
}

extension ChatNativeMessageVisibilityStore on ChatRepo {
  /// Deliberately conservative. If any of the native scoped visibility
  /// consequences could have input, keep the full operation in the chat UI.
  /// Checked both before confirmation and in the very transaction that writes.
  Future<bool> _hasVisibilityCollateral(String sessionId) async {
    final db = _db;
    return (await (db.select(db.ledgerReconciliationSuccessfulRuns)
                  ..where((t) => t.sessionId.equals(sessionId))
                  ..limit(1))
                .getSingleOrNull()) !=
            null ||
        (await (db.select(db.cardEvolutionProposalRuns)
                  ..where((t) => t.sessionId.equals(sessionId))
                  ..limit(1))
                .getSingleOrNull()) !=
            null ||
        (await (db.select(db.sessionCanonCheckpointRows)
                  ..where((t) => t.chatSessionId.equals(sessionId))
                  ..limit(1))
                .getSingleOrNull()) !=
            null;
  }

  Future<ChatNativeVisibilityObservation?> observeNativeVisibility(
    String sessionId,
    String messageId,
    bool Function() current,
  ) async {
    if (messageId.isEmpty || !current()) return null;
    try {
      return await _db.transaction(
        () => _readNativeVisibility(sessionId, messageId, current),
      );
    } catch (_) {
      return null;
    }
  }

  Future<ChatNativeVisibilityObservation?> _readNativeVisibility(
    String sessionId,
    String messageId,
    bool Function() current,
  ) async {
    final state = await _messageStorage.stateFor(sessionId);
    if (state == null || !current()) return null;
    final sessions = _db.chatSessions;
    final query = _db.selectOnly(sessions)
      ..addColumns([sessions.characterId, sessions.updatedAt])
      ..where(sessions.sessionId.equals(sessionId));
    final session = await query.getSingleOrNull();
    final version = await _messageStorage.sourceVersionFor(sessionId);
    if (session == null || version == null || !current()) return null;
    final updatedAt = session.read(sessions.updatedAt)!;
    if (updatedAt != normalizeTimestampSeconds(updatedAt)) return null;
    final found = await _messageStorage.readByIds(state, {messageId});
    if (found == null || found.length != 1 || !current()) return null;
    final entry = found.single;
    if ((entry.message.role != 'user' && entry.message.role != 'assistant') ||
        entry.message.isTyping ||
        entry.message.isError ||
        await _hasVisibilityCollateral(sessionId) ||
        !current()) {
      return null;
    }
    // The SQL mutation will preserve the raw payload rather than reserialize
    // the model. Require one explicit boolean member, so duplicate keys and
    // implicit/default encodings cannot make the patch address a different value.
    final flags = await _db
        .customSelect(
          r'''SELECT type FROM json_each(?) WHERE key = 'isHidden' LIMIT 2''',
          variables: [Variable.withString(entry.row.messageJson)],
        )
        .get();
    if (!current() ||
        flags.length != 1 ||
        flags.single.read<String>('type') !=
            (entry.message.isHidden ? 'true' : 'false')) {
      return null;
    }
    return ChatNativeVisibilityObservation._(
      this,
      entry.row,
      version,
      updatedAt,
      session.read(sessions.characterId)!,
      entry.message.isHidden,
    );
  }

  /// Owned by the loaded chat. The caller supplies the same native visibility
  /// consequence path used by ordinary scoped hide/show; it is not bypassed.
  Future<({ChatNativeVisibilityReceipt receipt, ChatSession session})?>
  commitNativeVisibility({
    required ChatNativeVisibilityObservation observed,
    required bool hidden,
    required bool Function() current,
    required Future<bool> Function(ChatSession before, ChatSession after)
    reconcile,
    ChatNativeVisibilityReceipt? undo,
  }) async {
    if (!identical(observed._repo, this) ||
        observed._used ||
        !current() ||
        observed.hidden == hidden ||
        (undo != null &&
            (!undo.matches(observed) || hidden != undo.beforeHidden))) {
      return null;
    }
    observed._used = true;
    void requireCurrent() {
      if (!current()) throw const _VisibilityRefused();
    }

    try {
      return await outsideDatabaseTransaction(
        _db,
        () => _db.nativeReviewTransaction(
          () async {
            final before = await _readNativeVisibility(
              observed.sessionId,
              observed.messageId,
              current,
            );
            if (before == null ||
                before._version != observed._version ||
                before._row != observed._row ||
                before._sessionUpdatedAt != observed._sessionUpdatedAt ||
                before.characterId != observed.characterId) {
              return null;
            }
            final session = await _getById(before.sessionId, false);
            requireCurrent();
            if (session == null) return null;
            final after = session.copyWith(
              messages: [
                for (final m in session.messages)
                  m.id == before.messageId ? m.copyWith(isHidden: hidden) : m,
              ],
            );
            if (!await reconcile(session, after)) {
              throw const _VisibilityRefused();
            }
            requireCurrent();
            final state = await _messageStorage.stateFor(before.sessionId);
            if (state == null ||
                state.activeGeneration != before._row.storageGeneration) {
              throw const _VisibilityRefused();
            }
            await _messageStorage.writeNativeVisibility(
              state: state,
              row: before._row,
              hidden: hidden,
              restoreJson: undo?._before._row.messageJson,
            );
            requireCurrent();
            // Undo restores the original message payload, but is a new edit
            // for sync conflict resolution.
            final now = currentTimestampSeconds();
            final updatedAt = now > before._sessionUpdatedAt
                ? now
                : before._sessionUpdatedAt + 1;
            final changed =
                await (_db.update(_db.chatSessions)..where(
                      (t) =>
                          t.sessionId.equals(before.sessionId) &
                          t.updatedAt.equals(before._sessionUpdatedAt),
                    ))
                    .write(ChatSessionsCompanion(updatedAt: Value(updatedAt)));
            if (changed != 1) throw const _VisibilityRefused();
            requireCurrent();
            final persisted = await _readNativeVisibility(
              before.sessionId,
              before.messageId,
              current,
            );
            if (persisted == null ||
                persisted.hidden != hidden ||
                persisted._sessionUpdatedAt != updatedAt ||
                persisted._version.incarnation != before._version.incarnation ||
                persisted._version.revision != before._version.revision + 1) {
              throw const _VisibilityRefused();
            }
            requireCurrent();
            return (
              receipt: ChatNativeVisibilityReceipt._(before, persisted),
              session: after.copyWith(updatedAt: updatedAt),
            );
          },
          isCurrent: current,
          onRefused: () => const _VisibilityRefused(),
        ),
        onRejected: () => const _VisibilityRefused(),
      );
    } on _VisibilityRefused {
      return null;
    } catch (_) {
      throw const ChatNativeVisibilityStorageException();
    }
  }
}
