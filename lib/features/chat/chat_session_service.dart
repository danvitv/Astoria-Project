import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/repositories/memory_event_registry_repo.dart';
import '../../core/models/character.dart';
import '../../core/models/chat_message.dart';
import '../../core/models/persona.dart';
import '../../core/models/session_branch_identity.dart';
import '../../core/state/active_selection_provider.dart';
import '../../core/state/lorebook_provider.dart';
import '../../core/state/lorebook_embedding_provider.dart';
import '../../core/state/shared_prefs_provider.dart';
import '../../core/utils/time_helpers.dart';
import '../../core/utils/sync_deletion_tracker.dart';
import '../../core/state/db_provider.dart';
import '../../core/state/chat_source_mutation_provider.dart';
import 'initial_message_builder.dart';

class ChatSessionService {
  final Ref _ref;
  static final int _maxCacheSize = 20;
  static final Map<String, ChatSession> _cache = {};
  static final List<String> _cacheAccessOrder = [];

  /// An in-flight switch must not cache a transcript read before an explicit
  /// invalidation (session deletion, sync, etc.).
  static int _cacheEpoch = 0;

  static int get cacheSize => _cache.length;

  ChatSessionService(this._ref);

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
      final keysToRemove = _cache.values
          .where((session) => session.characterId == charId)
          .map((session) => session.id)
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
    await _rememberSession(session);
    updateCache(session);
    return session;
  }

  Future<ChatSession?> findExistingSession(String charId) async {
    final charRepo = _ref.read(characterRepoProvider);
    final repo = _ref.read(chatRepoProvider);
    final character = await charRepo.getById(charId);
    final currentIdx = character?.currentSessionIndex ?? 0;
    final selectedId = await _readRememberedSession(charId);
    final result = await repo
        .readSessionSelection<({ChatSession? session, bool repairIndex})>((
          hydrate,
        ) async {
          if (selectedId != null &&
              await repo.getCharacterIdBySessionId(selectedId) == charId &&
              await repo.getSessionIndex(selectedId) == currentIdx) {
            return (session: await hydrate(selectedId), repairIndex: false);
          }

          final atIndex = await repo.getSessionIdsAtIndex(charId, currentIdx);
          if (atIndex.length == 1) {
            return (session: await hydrate(atIndex.single), repairIndex: false);
          }

          // A stale or ambiguous numeric preference cannot identify a chat.
          // Pick the most recent survivor, then remember its exact identity.
          final sessions = await repo.getMetadataByCharacterId(charId);
          if (sessions.isEmpty) return (session: null, repairIndex: false);
          final candidates = atIndex.isEmpty
              ? sessions
              : sessions.where((session) => session.sessionIndex == currentIdx);
          final fallback = candidates.reduce(
            (a, b) =>
                _lastActivityMs(b) > _lastActivityMs(a) ||
                    (_lastActivityMs(b) == _lastActivityMs(a) &&
                        b.sessionId.compareTo(a.sessionId) < 0)
                ? b
                : a,
          );
          return (
            session: await hydrate(fallback.sessionId),
            repairIndex: true,
          );
        });
    final session = result.session;
    if (session != null) {
      if (result.repairIndex) {
        await saveCurrentSessionIndex(charId, session.sessionIndex);
      }
      if (session.id != selectedId) await _rememberSession(session);
    }
    return session;
  }

  // Same ordering inputs as ChatSessionX.lastActivityMs.
  static int _lastActivityMs(SessionMetadata session) => math.max(
    math.max(session.updatedAt * 1000, session.lastMessageTimestamp),
    math.max(0, session.originTimestamp),
  );

  Future<ChatSession> switchToSession(
    String charId,
    int? sessionIndex, {
    String? sessionId,
  }) async {
    final repo = _ref.read(chatRepoProvider);
    final epoch = _cacheEpoch;
    final session = await repo.readSessionSelection<ChatSession?>((
      hydrate,
    ) async {
      final String target;
      if (sessionId != null) {
        if (await repo.getCharacterIdBySessionId(sessionId) != charId) {
          return null;
        }
        target = sessionId;
      } else {
        if (sessionIndex == null) return null;
        final ids = await repo.getSessionIdsAtIndex(charId, sessionIndex);
        if (ids.length > 1) {
          throw StateError(
            'Multiple chats share this number. Select one in history.',
          );
        }
        if (ids.isEmpty) return null;
        target = ids.single;
      }
      final cached = _cache[target];
      if (cached != null && cached.characterId == charId) {
        _touchCacheKey(target);
        return cached;
      }
      return hydrate(target);
    });
    if (session == null) {
      throw StateError(
        'Session $charId#${sessionId ?? sessionIndex} not found',
      );
    }

    // Only cache explicitly opened sessions. Warming adjacent entries used to
    // deserialize up to two complete, unopened transcripts on every switch.
    if (_ref.mounted && epoch == _cacheEpoch) updateCache(session);
    await saveCurrentSessionIndex(charId, session.sessionIndex);
    await _rememberSession(session);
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
    await _rememberSession(session);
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
  /// The display index is local allocation metadata, not the fork's identity.
  Future<ChatSession> _insertBranchSession({
    required String branchSessionId,
    required Character character,
    required ChatSession source,
    required List<ChatMessage> retainedMessages,
    required Map<String, String> sessionVars,
  }) async {
    final repo = _ref.read(chatRepoProvider);
    final charRepo = _ref.read(characterRepoProvider);
    final index = await _nextSessionIndex(character.id);
    final session = ChatSession(
      id: branchSessionId,
      characterId: character.id,
      sessionIndex: index,
      messages: retainedMessages,
      sessionVars: sessionVars,
      authorsNote: source.authorsNote,
      updatedAt: currentTimestampSeconds(),
    );
    if (!await repo.insertIfAbsent(session)) {
      throw StateError('Branch chat identity already exists');
    }
    await charRepo.setCurrentSessionIndex(character.id, index);
    return session;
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
      final forkInstance = SessionBranchIdentity.newForkInstance();
      // Disjoint from legacy `${characterId}_${numericIndex}` IDs.
      final branchSessionId = 'fork-$forkInstance';
      final branchVars = {
        ...SessionBranchIdentity.childSessionVars(
          parentSessionVars: durableSource.sessionVars,
          parentSessionId: durableSource.id,
          branchSessionId: branchSessionId,
          forkMessage: durableSource.messages[durableIndex],
        ),
        'branchedAt': DateTime.now().millisecondsSinceEpoch.toString(),
      }..remove(SessionBranchIdentity.forkInstanceKey);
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
              branchSessionId: branchSessionId,
              sourceCharacter: character,
              sourceSession: durableSource,
              retainedMessages: retainedMessages,
              sessionVars: branchVars,
            )
          : null;
      final branch =
          branchResult?.session ??
          await _insertBranchSession(
            branchSessionId: branchSessionId,
            character: character,
            source: durableSource,
            retainedMessages: retainedMessages,
            sessionVars: branchVars,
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
          .read(memoryEventRegistryRepoProvider)
          .copyAcceptedForForkInTransaction(
            parent: durableSource,
            child: branch,
            forkInstance: forkInstance,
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
    await _rememberSession(session);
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

  static String _selectionKey(String charId) => 'local_chat_selection:$charId';

  Future<String?> _readRememberedSession(String charId) async {
    try {
      final prefs = await TrackedSharedPreferences.getInstance();
      return prefs.getString(_selectionKey(charId));
    } catch (e) {
      debugPrint('[ChatSessionService] read session selection error: $e');
      return null;
    }
  }

  Future<void> _rememberSession(ChatSession session) async {
    try {
      final prefs = await TrackedSharedPreferences.getInstance();
      final key = _selectionKey(session.characterId);
      if (prefs.getString(key) != session.id) {
        await prefs.setString(key, session.id);
      }
    } catch (e) {
      debugPrint('[ChatSessionService] save session selection error: $e');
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
    final maxExisting = await repo.getMaxSessionIndex(charId);
    // No sessions at all → start over at 0, the index `createInitialSession`
    // uses. `currentSessionIndex` defaults to 0 and so cannot tell "never had
    // a chat" from "was on chat #1"; it is only a usable high-water mark while
    // at least one session survives.
    if (maxExisting == null) return 0;
    final character = await _ref.read(characterRepoProvider).getById(charId);
    final lastKnownIndex = character?.currentSessionIndex ?? 0;
    return (maxExisting > lastKnownIndex ? maxExisting : lastKnownIndex) + 1;
  }
}
