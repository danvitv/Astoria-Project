import 'dart:async';
import 'dart:math' as math;

import 'package:drift/drift.dart' show TableUpdateQuery, Variable;
import 'package:flutter/material.dart' show StringCharacters, debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/app_db.dart' show AppDatabase, ChatMessageStorageStateRow;
import '../../core/db/repositories/chat_message_storage_repo.dart';
import '../../core/llm/studio/studio_writer_checkpoint.dart';
import '../../core/models/character.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/persona.dart';
import '../../core/models/session_branch_identity.dart';
import '../../core/state/active_selection_provider.dart';
import '../../core/state/lorebook_provider.dart';
import '../../core/state/lorebook_embedding_provider.dart';
import '../../core/state/shared_prefs_provider.dart';
import '../../core/utils/time_helpers.dart';
import '../../core/utils/think_tags.dart';
import '../../core/utils/sync_deletion_tracker.dart';
import '../../core/state/db_provider.dart';
import '../../core/state/chat_source_mutation_provider.dart';
import 'initial_message_builder.dart';

typedef ChatOpeningRequest = ({String charId, int? sessionIndex});
typedef ChatOpeningMessage = ({String id, String role, String? text});

/// Device rehearsal only. A normal launch still uses the canonical screen.
final chatPagedOpeningEnabledProvider = Provider<bool>(
  (_) => const bool.fromEnvironment('ASTORIA_CHAT_PAGED_OPENING'),
);

/// A display snapshot, not a ChatSession or source for any chat action.
final class ChatOpeningPage {
  const ChatOpeningPage._({
    required this.request,
    required this.sessionIndex,
    required this.startIndex,
    required this.messages,
    required this.plainMessages,
    required this.firstMessageId,
    required this._database,
    required this._storage,
    required this._firstPosition,
    required this._firstRowId,
    required this._sourceVersion,
  });

  final ChatOpeningRequest request;
  final int sessionIndex;
  final int startIndex;
  final List<({String role, String? text})> messages;

  /// Display rows in source order. [ChatOpeningMessage.text] is the full
  /// source text when the rich renderer would not transform the row, the safe
  /// plain snippet otherwise, and null for a row this list must not show.
  final List<ChatOpeningMessage> plainMessages;
  final String firstMessageId;
  final AppDatabase _database;
  final ChatMessageStorageStateRow _storage;
  final int _firstPosition;
  final int _firstRowId;
  final ({int incarnation, int revision}) _sourceVersion;

  String get sessionId => _storage.sessionId;
  int get totalCount => _storage.messageCount;
  bool get hasOlder => startIndex > 0;
}

final chatOpeningServiceProvider = Provider(ChatSessionService.new);

final chatOpeningPageProvider = FutureProvider.autoDispose
    .family<ChatOpeningPage?, ChatOpeningRequest>((ref, request) async {
      ref.watch(appDbProvider);
      final service = ref.watch(chatOpeningServiceProvider);
      try {
        return await service.readOpeningPage(request);
      } on Exception {
        // Paged opening is optional. Leave loading/recovery and any error
        // display to the canonical chat owner.
        return null;
      }
    });

class ChatSessionService {
  final Ref _ref;
  static const openingPageSize = 20;

  static final int _maxCacheSize = 20;
  static final Map<String, ChatSession> _cache = {};
  static final List<String> _cacheAccessOrder = [];

  /// An in-flight switch must not cache a transcript read before an explicit
  /// invalidation (session deletion, sync, etc.).
  static int _cacheEpoch = 0;

  static int get cacheSize => _cache.length;

  ChatSessionService(this._ref);

  /// Opens the exact recorded/requested session when it is row-backed and
  /// longer than the opening window. Legacy, rebind/fallback, and short chats
  /// use the normal full opening path. This never changes the current index.
  Future<ChatOpeningPage?> readOpeningPage(ChatOpeningRequest request) {
    final repo = _ref.read(chatRepoProvider);
    final chars = _ref.read(characterRepoProvider);
    final db = _ref.read(appDbProvider);
    if (!repo.usesDatabase(db)) return Future.value();
    final storage = ChatMessageStorageRepo(db);
    return repo.transaction(() async {
      final index =
          request.sessionIndex ??
          (await chars.getById(request.charId))?.currentSessionIndex ??
          0;
      final id = '${request.charId}_$index';
      if (await repo.getCharacterIdBySessionId(id) != request.charId ||
          await repo.getSessionIndex(id) != index) {
        return null;
      }
      final state = await storage.stateFor(id);
      if (state == null || state.messageCount <= openingPageSize) return null;
      final version = await storage.sourceVersionFor(id);
      if (version == null) return null;
      // Do not defer interrupted Writer recovery. Project only the one small
      // field; selecting the full session row could read the legacy JSON blob.
      if (await _needsOpeningRecovery(db, id)) return null;
      final rows = await storage.readPageBefore(state, limit: openingPageSize);
      if (rows == null || rows.length != openingPageSize) return null;
      return _openingPage(
        request,
        index,
        db,
        state,
        version,
        state.messageCount - rows.length,
        rows,
      );
    });
  }

  Future<bool> _needsOpeningRecovery(AppDatabase db, String id) async {
    final row = await db
        .customSelect(
          '''SELECT instr(coalesce(session_vars_json, ''), ?) AS pending
         FROM chat_sessions WHERE session_id = ?''',
          variables: [
            Variable.withString(StudioWriterCheckpoint.pendingSessionKey),
            Variable.withString(id),
          ],
          readsFrom: {db.chatSessions},
        )
        .getSingleOrNull();
    return row == null || row.read<int>('pending') != 0;
  }

  /// A null result means this snapshot is no longer safe to extend. Never
  /// splice pages read before and after a mutation, rebind, or delete/recreate.
  Future<ChatOpeningPage?> readOlderOpeningPage(ChatOpeningPage before) {
    if (!before.hasOlder) return Future.value();
    final repo = _ref.read(chatRepoProvider);
    final db = _ref.read(appDbProvider);
    if (!identical(before._database, db) || !repo.usesDatabase(db)) {
      return Future.value();
    }
    final storage = ChatMessageStorageRepo(db);
    final state = before._storage;
    return repo.transaction(() async {
      if (!await _openingPageMatches(before, storage)) return null;
      final limit = math.min(before.startIndex, openingPageSize);
      final rows = await storage.readPageBefore(
        state,
        position: before._firstPosition,
        limit: limit,
      );
      if (rows == null || rows.length != limit) return null;
      return _openingPage(
        before.request,
        before.sessionIndex,
        db,
        state,
        before._sourceVersion,
        before.startIndex - limit,
        rows,
      );
    });
  }

  Stream<void> openingPageChanges(ChatOpeningPage page) {
    final db = page._database;
    return db
        .tableUpdates(
          TableUpdateQuery.onAllTables([
            db.chatSessions,
            db.chatMessageStorageRows,
            db.chatMessageRows,
            db.historySourceGenerations,
            if (page.request.sessionIndex == null) db.characters,
          ]),
        )
        .map<void>((_) {});
  }

  Future<bool> isOpeningPageCurrent(ChatOpeningPage page) {
    final repo = _ref.read(chatRepoProvider);
    final db = _ref.read(appDbProvider);
    if (!identical(page._database, db) || !repo.usesDatabase(db)) {
      return Future.value(false);
    }
    return repo.transaction(
      () => _openingPageMatches(page, ChatMessageStorageRepo(db)),
    );
  }

  Future<bool> _openingPageMatches(
    ChatOpeningPage page,
    ChatMessageStorageRepo storage,
  ) async {
    final repo = _ref.read(chatRepoProvider);
    final chars = _ref.read(characterRepoProvider);
    final request = page.request;
    final state = page._storage;
    if ((request.sessionIndex == null &&
            ((await chars.getById(request.charId))?.currentSessionIndex ?? 0) !=
                page.sessionIndex) ||
        await repo.getCharacterIdBySessionId(state.sessionId) !=
            request.charId ||
        await repo.getSessionIndex(state.sessionId) != page.sessionIndex ||
        await storage.sourceVersionFor(state.sessionId) !=
            page._sourceVersion ||
        await _needsOpeningRecovery(page._database, state.sessionId)) {
      return false;
    }
    // The physical cursor row also fences delete/recreate with a reused revision.
    final boundary = await storage.readPageAfter(
      state,
      position: page._firstPosition - 1,
      limit: 1,
    );
    return boundary?.singleOrNull?.row.rowId == page._firstRowId;
  }

  static ChatOpeningPage _openingPage(
    ChatOpeningRequest request,
    int index,
    AppDatabase db,
    ChatMessageStorageStateRow state,
    ({int incarnation, int revision}) version,
    int start,
    List<StoredChatMessage> rows,
  ) => ChatOpeningPage._(
    request: request,
    sessionIndex: index,
    startIndex: start,
    database: db,
    storage: state,
    firstPosition: rows.first.row.positionKey,
    firstRowId: rows.first.row.rowId,
    sourceVersion: version,
    firstMessageId: rows.first.message.id,
    // A formatted row never hides the rest of the window: it carries its safe
    // snippet or no text. Full source text is shown only unchanged.
    plainMessages: List.unmodifiable(
      rows.map((row) {
        final message = row.message;
        return (
          id: message.id,
          role: message.role,
          text: _isPlainOpeningMessage(message)
              ? message.content
              : _openingText(message),
        );
      }),
    ),
    messages: List.unmodifiable(
      rows.map((row) {
        final message = row.message;
        return (role: message.role, text: _openingText(message));
      }),
    ),
  );

  static final _richOpeningSyntax = RegExp(
    r'[<>`{}*_\[\]#|~!\\&]|https?://|^\s*(?:[-+]\s|\d+[.)]\s| {4}|\t)',
    caseSensitive: false,
    multiLine: true,
  );

  static bool _isPlainOpeningMessage(ChatMessage message) =>
      message.content.trim().isNotEmpty &&
      _openingText(message) == message.content &&
      !_richOpeningSyntax.hasMatch(message.content) &&
      message.imagePath == null &&
      message.extraImagePaths.isEmpty &&
      !message.isAllReasoning &&
      (message.reasoning?.isEmpty ?? true) &&
      message.studioOutputs.isEmpty &&
      message.swipes.length <= 1 &&
      message.agentSwipes.isEmpty;

  static String? _openingText(ChatMessage message) {
    if (message.isHidden ||
        message.isTyping ||
        message.isError ||
        !const {'user', 'assistant', 'character'}.contains(message.role)) {
      return null;
    }
    // Reject raw media syntax before truncation can split an opening marker.
    if (RegExp(
      r'\[IMG\b|!\[',
      caseSensitive: false,
    ).hasMatch(message.content)) {
      return null;
    }
    const limit = 1500;
    final snippet = message.content.characters.take(limit).join();
    final text = stripThinkTags(snippet);
    // Preview is intentionally plain text, not the rich chat renderer. Do not
    // expose markup, code blocks, macro sources, or unrecognized think tags.
    if (text.contains(RegExp(r'<|`|\{\{'))) {
      return null;
    }
    return snippet.length < message.content.length ? '$text…' : text;
  }

  static void _touchCacheKey(String key) {
    _cacheAccessOrder.remove(key);
    _cacheAccessOrder.add(key);
    while (_cache.length > _maxCacheSize && _cacheAccessOrder.isNotEmpty) {
      final evict = _cacheAccessOrder.removeAt(0);
      _cache.remove(evict);
    }
  }

  static void updateCache(ChatSession session) {
    _cache[session.id] = session;
    _touchCacheKey(session.id);
  }

  static void clearCache({String? charId}) {
    _cacheEpoch++;
    if (charId == null) {
      _cache.clear();
      _cacheAccessOrder.clear();
    } else {
      final keysToRemove = _cache.keys
          .where((k) => k.startsWith('${charId}_'))
          .toList();
      for (final k in keysToRemove) {
        _cache.remove(k);
        _cacheAccessOrder.remove(k);
      }
    }
  }

  Future<ChatSession> createInitialSession(String charId) async {
    final charRepo = _ref.read(characterRepoProvider);
    final personaRepo = _ref.read(personaRepoProvider);
    final activePersonaId = _ref.read(activePersonaIdProvider);
    final connections = _ref.read(personaConnectionsProvider);
    final character = await charRepo.getById(charId);
    final personas = await personaRepo.getAll();
    final persona = getEffectivePersona(
      personas,
      charId,
      null,
      activePersonaId,
      connections,
    );

    final session = await _insertNewSession(
      charId: charId,
      character: character,
      persona: persona,
      stampUpdatedAt: false,
    );
    updateCache(session);
    return session;
  }

  Future<ChatSession?> findExistingSession(String charId) async {
    final charRepo = _ref.read(characterRepoProvider);
    final repo = _ref.read(chatRepoProvider);
    final character = await charRepo.getById(charId);
    final currentIdx = character?.currentSessionIndex ?? 0;
    final directId = '${charId}_$currentIdx';
    final result = await repo
        .readSessionSelection<({ChatSession? session, bool repairIndex})>((
          hydrate,
        ) async {
          // Rebinding can leave this id attached to a different card. Do not
          // deserialize that card's transcript just to check ownership.
          if (await repo.getCharacterIdBySessionId(directId) == charId) {
            return (session: await hydrate(directId), repairIndex: false);
          }

          // The recorded index points at a session that is gone. Pick the most
          // recent survivor from metadata, then hydrate only that transcript.
          final sessions = await repo.getMetadataByCharacterId(charId);
          if (sessions.isEmpty) return (session: null, repairIndex: false);
          final fallback = sessions.reduce(
            (a, b) => _lastActivityMs(b) > _lastActivityMs(a) ? b : a,
          );
          return (
            session: await hydrate(fallback.sessionId),
            repairIndex: true,
          );
        });
    final session = result.session;
    if (session != null && result.repairIndex) {
      await saveCurrentSessionIndex(charId, session.sessionIndex);
    }
    return session;
  }

  // Same ordering inputs as ChatSessionX.lastActivityMs.
  static int _lastActivityMs(SessionMetadata session) => math.max(
    math.max(session.updatedAt * 1000, session.lastMessageTimestamp),
    math.max(0, session.originTimestamp),
  );

  Future<ChatSession> switchToSession(String charId, int sessionIndex) async {
    final cacheKey = '${charId}_$sessionIndex';

    final cached = _cache[cacheKey];
    if (cached != null &&
        cached.characterId == charId &&
        cached.sessionIndex == sessionIndex) {
      _touchCacheKey(cacheKey);
      await saveCurrentSessionIndex(charId, sessionIndex);
      return cached;
    }

    final repo = _ref.read(chatRepoProvider);
    final epoch = _cacheEpoch;
    final session = await repo.readSessionSelection<ChatSession?>((
      hydrate,
    ) async {
      if (await repo.getCharacterIdBySessionId(cacheKey) == charId &&
          await repo.getSessionIndex(cacheKey) == sessionIndex) {
        return hydrate(cacheKey);
      }
      final sessions = await repo.getMetadataByCharacterId(charId);
      final target = sessions
          .where((s) => s.sessionIndex == sessionIndex)
          .firstOrNull;
      return target == null ? null : hydrate(target.sessionId);
    });
    if (session == null) {
      throw StateError('Session $charId#$sessionIndex not found');
    }

    // Only cache explicitly opened sessions. Warming adjacent entries used to
    // deserialize up to two complete, unopened transcripts on every switch.
    if (_ref.mounted && epoch == _cacheEpoch) updateCache(session);
    await saveCurrentSessionIndex(charId, sessionIndex);
    return session;
  }

  Future<ChatSession> createNewSession(String charId) async {
    final charRepo = _ref.read(characterRepoProvider);
    final personaRepo = _ref.read(personaRepoProvider);
    final activePersonaId = _ref.read(activePersonaIdProvider);
    final connections = _ref.read(personaConnectionsProvider);
    final character = await charRepo.getById(charId);
    final personas = await personaRepo.getAll();
    final persona = getEffectivePersona(
      personas,
      charId,
      null,
      activePersonaId,
      connections,
    );
    final session = await _insertNewSession(
      charId: charId,
      character: character,
      persona: persona,
      stampUpdatedAt: true,
    );
    updateCache(session);
    return session;
  }

  Future<ChatSession> _insertNewSession({
    required String charId,
    required Character? character,
    required Persona? persona,
    required bool stampUpdatedAt,
  }) {
    final repo = _ref.read(chatRepoProvider);
    final charRepo = _ref.read(characterRepoProvider);
    return repo.transaction(() async {
      var index = await _nextSessionIndex(charId);
      while (true) {
        final sessionId = '${charId}_$index';
        final session = ChatSession(
          id: sessionId,
          characterId: charId,
          sessionIndex: index,
          messages: InitialMessageBuilder.build(
            character: character,
            persona: persona,
            sessionId: sessionId,
          ),
          updatedAt: stampUpdatedAt ? currentTimestampSeconds() : 0,
        );
        if (await repo.insertIfAbsent(session)) {
          await charRepo.setCurrentSessionIndex(charId, index);
          return session;
        }
        index++;
      }
    });
  }

  /// Inserts a branch that keeps the source card: a plain extra session on
  /// that character, carrying the retained slice instead of a fresh greeting.
  ///
  /// Runs inside [branchSession]'s transaction, so it claims the index the
  /// same way [_insertNewSession] does — insert-if-absent, stepping forward
  /// while the id is taken — and moves the character's current session onto
  /// the branch the user is about to be sent to.
  Future<ChatSession> _insertBranchSession({
    required Character character,
    required ChatSession source,
    required List<ChatMessage> retainedMessages,
    required Map<String, String> sessionVars,
  }) async {
    final repo = _ref.read(chatRepoProvider);
    final charRepo = _ref.read(characterRepoProvider);
    var index = await _nextSessionIndex(character.id);
    while (true) {
      final session = ChatSession(
        id: '${character.id}_$index',
        characterId: character.id,
        sessionIndex: index,
        messages: retainedMessages,
        sessionVars: sessionVars,
        authorsNote: source.authorsNote,
        updatedAt: currentTimestampSeconds(),
      );
      if (await repo.insertIfAbsent(session)) {
        await charRepo.setCurrentSessionIndex(character.id, index);
        return session;
      }
      index++;
    }
  }

  Future<ChatSession> branchSession(
    String charId,
    ChatSession current,
    int messageIndex,
  ) async {
    final repo = _ref.read(chatRepoProvider);
    final selectedMessage = current.messages[messageIndex];
    final session = await repo.transaction(() async {
      final durableSource = await repo.getById(current.id);
      if (durableSource == null) {
        throw StateError('Session ${current.id} not found');
      }
      final durableIndex = durableSource.messages.indexWhere(
        (message) => message.id == selectedMessage.id,
      );
      if (durableIndex < 0 ||
          durableSource.messages[durableIndex].swipeId !=
              selectedMessage.swipeId ||
          durableSource.messages[durableIndex].agentSwipeId !=
              selectedMessage.agentSwipeId) {
        throw StateError('Branch message selection is stale');
      }
      final character = await _ref
          .read(characterRepoProvider)
          .getById(durableSource.characterId);
      if (character == null) {
        throw StateError('Character ${durableSource.characterId} not found');
      }
      final retainedMessages = durableSource.messages.sublist(
        0,
        durableIndex + 1,
      );
      final sessionVars = {
        ...durableSource.sessionVars,
        'branchedAt': DateTime.now().millisecondsSinceEpoch.toString(),
      };
      // A branch only needs a card of its own once the Card Rewriter can have
      // moved this session's card away from the character it points at. With
      // no rewrite behind it the branch is a plain extra session on the same
      // card, and the first rewrite in either session forks the card itself.
      final branchRepo = _ref.read(chatSessionBranchRepoProvider);
      final forksCard = await branchRepo.requiresCardForkInTransaction(
        sourceCharacter: character,
        sourceSessionId: durableSource.id,
      );
      final branchResult = forksCard
          ? await branchRepo.createInTransaction(
              sourceCharacter: character,
              sourceSession: durableSource,
              retainedMessages: retainedMessages,
              sessionVars: sessionVars,
            )
          : null;
      final branch =
          branchResult?.session ??
          await _insertBranchSession(
            character: character,
            source: durableSource,
            retainedMessages: retainedMessages,
            sessionVars: sessionVars,
          );
      final branchVars = SessionBranchIdentity.childSessionVars(
        parentSessionVars: durableSource.sessionVars,
        parentSessionId: durableSource.id,
        branchSessionId: branch.id,
        forkMessage: durableSource.messages[durableIndex],
      );
      await repo.updateSessionVarsJson(
        branch.id,
        (vars) => {...vars, ...branchVars},
      );
      final messageIds = branch.messages.map((message) => message.id).toSet();
      await _ref
          .read(characterSessionBaselineRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            characterId: branch.characterId,
            // Null keeps the source session's own baseline evidence, which is
            // exactly the card an unforked branch inherits.
            baselineCardJson: branchResult?.rootSnapshotJson,
            baselineHash: branchResult?.rootRevisionHash,
          );
      await _ref
          .read(memoryBookRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            messageIds: messageIds,
          );
      await _ref
          .read(studioConfigRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
          );
      await _ref
          .read(trackerSnapshotRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            messageIds: messageIds,
          );
      final latestSnapshot = await _ref
          .read(trackerSnapshotRepoProvider)
          .getLatest(branch.id);
      if (latestSnapshot != null) {
        await _ref
            .read(trackerRepoProvider)
            .replaceForSession(branch.id, latestSnapshot.trackers);
      }
      await _ref
          .read(characterKnowledgeFactRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            messageIds: messageIds,
          );
      // Only a forked branch has a canon timeline to inherit: an unforked one
      // branches a session that never applied a rewrite, so there is neither a
      // root checkpoint nor a transition to copy.
      if (branchResult != null) {
        final root = await _ref
            .read(sessionCanonCheckpointRepoProvider)
            .getLatest(branch.id);
        await branchRepo.copyCanonTransitionsInTransaction(
          sourceSessionId: current.id,
          branchSessionId: branch.id,
          branchCharacterId: branch.characterId,
          branchRevisionHash: root!.characterRevisionHash,
          sourceCheckpointSequence: branchResult.sourceCheckpointSequence,
        );
      }
      await _ref
          .read(ledgerReconciliationCheckpointRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            messageIds: messageIds,
          );
      final reconciliationTransfer = await _ref
          .read(ledgerReconciliationRunRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            messageIds: messageIds,
          );
      if (reconciliationTransfer != null) {
        // The branch inherits the collector journal and the delivered writer
        // boundary the transferred runs prove, so the automated writer cannot
        // re-fire a duplicate rewrite at boundary zero.
        await _ref
            .read(cardEvolutionCollectorRunRepoProvider)
            .copyForSessionBranch(
              fromSessionId: current.id,
              toSessionId: branch.id,
              toCharacterId: branch.characterId,
              transfer: reconciliationTransfer,
            );
        await _ref
            .read(cardEvolutionObservationRepoProvider)
            .copyForSessionBranch(
              fromSessionId: current.id,
              toSessionId: branch.id,
              toCharacterId: branch.characterId,
              messageIds: messageIds,
              transfer: reconciliationTransfer,
            );
      }
      await _ref
          .read(infoBlocksRepoProvider)
          .copyForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
            messageIds: messageIds,
          );
      await _ref
          .read(summaryRepoProvider)
          .copySettingsForSessionBranch(
            fromSessionId: current.id,
            toSessionId: branch.id,
          );
      return (await repo.getById(branch.id))!;
    });

    // These bindings live in SharedPreferences and cannot join the DB
    // transaction. Copy them only after the durable branch has committed.
    try {
      _copyChatConnections(fromSessionId: current.id, toSessionId: session.id);
    } catch (error) {
      debugPrint('[ChatSessionService] branch preference copy error: $error');
    }
    updateCache(session);
    unawaited(_ref.read(sessionLorebookEmbeddingWorkerProvider).drain());
    return session;
  }

  /// Copies the chat-scoped connection bindings from [fromSessionId] to
  /// [toSessionId]: the bound persona, preset and enabled lorebooks. Each is
  /// keyed by session id, so a fresh branch id starts unbound unless we
  /// duplicate the parent's entries here. No-op for any binding the parent
  /// session did not have.
  void _copyChatConnections({
    required String fromSessionId,
    required String toSessionId,
  }) {
    final personaId = _ref.read(personaConnectionsProvider).chat[fromSessionId];
    if (personaId != null) {
      setPersonaConnectionRef(_ref, 'chat', toSessionId, personaId);
    }

    final presetId = _ref.read(presetConnectionsProvider).chat[fromSessionId];
    if (presetId != null) {
      setPresetConnectionRef(_ref, 'chat', toSessionId, presetId);
    }

    final activations = _ref.read(lorebookActivationsProvider);
    final lorebookIds = activations.chat[fromSessionId];
    if (lorebookIds != null && lorebookIds.isNotEmpty) {
      final chatMap = Map<String, List<String>>.from(activations.chat);
      chatMap[toSessionId] = List<String>.from(lorebookIds);
      final updated = activations.copyWith(chat: chatMap);
      _ref.read(lorebookActivationsProvider.notifier).state = updated;
      saveLorebookActivations(
        updated,
        _ref.read(sharedPreferencesProvider).value,
      );
    }
  }

  Future<ChatSession> clearChat(String charId, ChatSession session) async {
    final settle = _ref
        .read(chatSourceMutationRegistryProvider)
        .beginMutation(sessionId: session.id);
    try {
      final charRepo = _ref.read(characterRepoProvider);
      final personaRepo = _ref.read(personaRepoProvider);
      final activePersonaId = _ref.read(activePersonaIdProvider);
      final connections = _ref.read(personaConnectionsProvider);
      final character = await charRepo.getById(charId);
      final personas = await personaRepo.getAll();
      final persona = getEffectivePersona(
        personas,
        charId,
        null,
        activePersonaId,
        connections,
      );
      final initialMessages = InitialMessageBuilder.build(
        character: character,
        persona: persona,
        sessionId: session.id,
      );
      final clearedSession = await _ref
          .read(sessionDeletionRepoProvider)
          .clearSession(
            sessionId: session.id,
            replacementMessages: initialMessages,
            resetBranchStamp: true,
            countDeletedMessages: true,
          );
      if (clearedSession == null) return session;
      updateCache(clearedSession);
      _ref.invalidate(memoryBookProvider(session.id));
      await SyncDeletionTracker.recordSessionRuntimeClear(session.id);
      return clearedSession;
    } finally {
      settle();
    }
  }

  Future<List<ChatSession>> getSessions(String charId) async {
    final repo = _ref.read(chatRepoProvider);
    return repo.getByCharacterId(charId);
  }

  Future<Persona?> resolvePersona(String charId) async {
    final personaRepo = _ref.read(personaRepoProvider);
    final activePersonaId = _ref.read(activePersonaIdProvider);
    final connections = _ref.read(personaConnectionsProvider);
    final personas = await personaRepo.getAll();
    return getEffectivePersona(
      personas,
      charId,
      null,
      activePersonaId,
      connections,
    );
  }

  Future<void> saveCurrentSessionIndex(String charId, int index) async {
    if (!_ref.mounted) return;
    final charRepo = _ref.read(characterRepoProvider);
    try {
      await charRepo.setCurrentSessionIndex(charId, index);
    } catch (e) {
      debugPrint('[ChatSessionService] saveCurrentSessionIndex error: $e');
    }
  }

  /// The index a new session gets. Session ids are `${charId}_$index`, so an
  /// index handed out twice means two different chats share an id — the second
  /// one inherits whatever the first left behind (cache entries, and the
  /// pending `SyncDeletionTracker` record that would delete it again on the
  /// next sync).
  ///
  /// Deleting the highest-numbered session frees its index, so the surviving
  /// rows alone are not a safe high-water mark. `currentSessionIndex` is the
  /// character's durable record of the last index that existed, which closes
  /// the common case: deleting the chat you are in and immediately starting a
  /// new one.
  Future<int> _nextSessionIndex(String charId) async {
    final repo = _ref.read(chatRepoProvider);
    final sessions = await repo.getByCharacterId(charId);
    // No sessions at all → start over at 0, the index `createInitialSession`
    // uses. `currentSessionIndex` defaults to 0 and so cannot tell "never had
    // a chat" from "was on chat #1"; it is only a usable high-water mark while
    // at least one session survives.
    if (sessions.isEmpty) return 0;
    final character = await _ref.read(characterRepoProvider).getById(charId);
    final lastKnownIndex = character?.currentSessionIndex ?? 0;
    final maxExisting = sessions
        .map((s) => s.sessionIndex)
        .reduce((a, b) => a > b ? a : b);
    return (maxExisting > lastKnownIndex ? maxExisting : lastKnownIndex) + 1;
  }
}
