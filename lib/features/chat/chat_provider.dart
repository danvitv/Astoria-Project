import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';

import '../../core/llm/generation_phase.dart';
import '../../core/llm/tokenizer.dart';
import '../../core/llm/context_budget_guard.dart';
import '../../core/llm/prompt_isolate.dart';
import '../../core/state/studio_turn_config_resolver.dart';
import '../../core/state/session_mutation_gate.dart';
import 'state/context_budget_notice.dart';
import 'providers/prompt_build_providers.dart';
import '../../core/models/chat_message.dart';
import '../../core/db/repositories/lorebook_use_manifest_repo.dart';
import '../../core/db/repositories/chat_repo.dart';
import '../../core/utils/id_generator.dart';
import '../../core/utils/time_helpers.dart';
import '../../core/state/db_provider.dart';
import '../../core/state/persona_resolution.dart';
import '../chat_history/chat_history_provider.dart';
import 'abort_handler.dart';
import 'chat_session_service.dart';
import 'chat_state.dart';
import 'chat_message_service.dart';
import 'editing_message_provider.dart';
import 'generating_sessions_provider.dart';
import 'image_recovery_service.dart';
import 'controllers/chat_message_ops_controller.dart';
import 'controllers/chat_swipe_controller.dart';
import 'controllers/chat_session_controller.dart';
import 'controllers/chat_draft_controller.dart';
import 'services/generation_pipeline.dart';
import 'services/studio_writer_pending.dart';
import '../../core/llm/studio/studio_writer_checkpoint.dart';
import 'services/impersonation_service.dart';
import 'services/variation_error_state.dart';
import 'state/chat_session_write_queue.dart';
import 'state/chat_native_owner_registry.dart';
import 'state/chat_native_session_title_port.dart';
import 'state/chat_native_message_visibility_port.dart';
import 'state/cached_token_breakdown.dart';
import 'state/generation_phase_provider.dart';
import '../extensions/services/extension_post_gen_service.dart';

final chatProvider =
    AsyncNotifierProvider.family<ChatNotifier, ChatState, String>(
      ChatNotifier.new,
    );

final streamingStateProvider = StateProvider.family<StreamingState, String>(
  (ref, _) => const StreamingState(),
);

/// Transient state for an in-flight (or just-finished) impersonation. The
/// compose bar watches this: while [active] it mirrors [text] into the input
/// and locks editing; when it flips to inactive the streamed text is left in
/// the box for the user to edit and send. Mirrors Glaze's `isImpersonating` +
/// `inputValue` streaming.
class ImpersonationState {
  final bool active;
  final String text;
  const ImpersonationState({this.active = false, this.text = ''});
}

final impersonationStateProvider =
    StateProvider.family<ImpersonationState, String>(
      (ref, _) => const ImpersonationState(),
    );

/// One-shot signal that impersonation could not start because the effective
/// preset has no `impersonationPrompt`. The chat screen listens and surfaces a
/// prompt to configure it, then clears the flag.
final impersonationNeedsConfigProvider = StateProvider.family<bool, String>(
  (ref, _) => false,
);

class ChatNotifier extends AsyncNotifier<ChatState> {
  ChatNotifier(this.arg);

  final String arg;
  bool _buildComplete = false;
  bool _sendInFlight = false;

  /// Bumped by every send that paints optimistically, so the sweep in that
  /// send's `finally` can tell its own [ChatState.isSendPending] from one a
  /// later send has since set.
  int _sendPendingSeq = 0;
  int _sessionChangesInFlight = 0;

  /// The instruction a guided impersonation ran with, waiting for the message
  /// it produced to be sent. Glaze stamped the *user* message with it so the
  /// bubble names what steered the text it carries; the send consumes it, and
  /// an impersonation started without an instruction clears it.
  String? _pendingImpersonationGuidance;

  /// Reflects the active session's generation state into
  /// [generatingSessionsProvider]. Called on every state transition; membership
  /// updates are idempotent so streaming chunks don't churn the registry.
  void _syncGeneratingRegistry(AsyncValue<ChatState> next) {
    final s = next.value;
    final sessionId = s?.session?.id;
    final generating = s != null && (s.isGenerating || s.isPostGenRunning);
    final registry = ref.read(generatingSessionsProvider.notifier);

    // A session switch mid-generation must not leave the previous session
    // stuck showing the indicator.
    final prevId = _registeredGeneratingSessionId;
    if (prevId != null && prevId != sessionId) {
      registry.unmark(prevId);
      _registeredGeneratingSessionId = null;
    }

    if (sessionId == null) return;
    if (generating) {
      registry.mark(sessionId);
      _registeredGeneratingSessionId = sessionId;
    } else {
      registry.unmark(sessionId);
      if (_registeredGeneratingSessionId == sessionId) {
        _registeredGeneratingSessionId = null;
      }
    }
  }

  /// The sessionId currently marked in [generatingSessionsProvider] by this
  /// notifier, so a session switch can clear the stale entry.
  String? _registeredGeneratingSessionId;

  @override
  Future<ChatState> build() async {
    final buildRef = ref;
    buildRef.keepAlive();
    final retired = Completer<void>();
    _sessionBuildRetired = retired;
    buildRef.onDispose(() {
      if (!retired.isCompleted) retired.complete();
    });
    bool current() =>
        buildRef.mounted &&
        identical(_sessionBuildRetired, retired) &&
        !retired.isCompleted;
    final abortHandler = _createAbortHandler(buildRef, current);
    _abortHandler = abortHandler;
    buildRef.onDispose(abortHandler.dispose);
    _createMessageControllers(buildRef);
    _buildComplete = false;
    final gate = buildRef.read(sessionMutationGateProvider);
    final selection = gate.trySelection(arg) ?? await gate.waitSelection(arg);
    if (selection == null) return const ChatState();
    if (!current()) {
      selection.release();
      return const ChatState();
    }
    buildRef.onDispose(selection.release);
    try {
      bool idleNativeOwner() =>
          current() &&
          _buildComplete &&
          !_sendInFlight &&
          _sessionChangesInFlight == 0 &&
          state.value != null &&
          !state.value!.isGenerating &&
          !state.value!.isGeneratingImage &&
          !state.value!.isPostGenRunning &&
          !state.value!.isSendPending;
      final originalCurrent = current;
      final nativeOwner = ChatNativeOwner(
        characterId: arg,
        sessionId: () =>
            current() && _buildComplete ? state.value?.session?.id : null,
        isIdle: idleNativeOwner,
        queue: _sessionWrites,
        refresh: (id, publication, sourceCurrent) =>
            _refreshNativeLatest(id, publication, current, sourceCurrent),
        titles: ChatNativeSessionTitlePort(
          buildRef.read(chatRepoProvider),
          idleNativeOwner,
        ),
        visibility: ChatNativeMessageVisibilityPort(
          observe: (sessionId, messageId, admitted) => buildRef
              .read(chatRepoProvider)
              .observeNativeVisibility(
                sessionId,
                messageId,
                () =>
                    idleNativeOwner() &&
                    state.value?.session?.id == sessionId &&
                    admitted(),
              ),
          commit:
              ({
                required observed,
                required hidden,
                required current,
                required publication,
                undo,
              }) async {
                bool owns() =>
                    idleNativeOwner() &&
                    state.value?.session?.id == observed.sessionId &&
                    current();
                if (!owns()) return null;
                final lease = buildRef
                    .read(sessionMutationGateProvider)
                    .tryForeground(observed.sessionId);
                if (lease == null) return null;
                try {
                  final committed = await ChatMessageService(buildRef)
                      .commitNativeVisibility(
                        observed: observed,
                        hidden: hidden,
                        current: owns,
                        undo: undo,
                      );
                  if (committed == null) return null;
                  var published = false;
                  try {
                    published = _publishNativeVisibility(
                      committed.session,
                      publication,
                      originalCurrent,
                    );
                  } catch (_) {
                    // A publication failure cannot erase the durable result.
                  }
                  return (receipt: committed.receipt, published: published);
                } finally {
                  lease.release();
                }
              },
        ),
      );
      buildRef.onDispose(
        buildRef.read(chatNativeOwnerRegistryProvider).register(nativeOwner),
      );
      final maintenance = buildRef
          .read(chatNativeOwnerRegistryProvider)
          .awaitRegistration(nativeOwner);
      if (maintenance != null) await maintenance;
      if (!current()) return const ChatState();
      _sessionCtrl = _createSessionController(buildRef);
      // Mirror this character's generation state into the global registry so the
      // chat list can show a live "typing" indicator for the session without
      // building its full state. Generation outlives the chat screen
      // (`keepAlive`), so the entry persists until the reply actually finishes.
      // Loading notifications can create this inventory too. Install only after
      // admitted maintenance settles, preserving its exact captured job inventory.
      listenSelf(
        (_, AsyncValue<ChatState> next) => _syncGeneratingRegistry(next),
      );
      final existing = await _sessionSvc.findExistingSession(arg);
      if (!current()) return const ChatState();
      if (_buildComplete) {
        return state.value ?? ChatState(session: existing);
      }
      if (existing != null) {
        var recovered = existing;
        if (existing.sessionVars.containsKey(
          StudioWriterCheckpoint.pendingSessionKey,
        )) {
          recovered =
              await buildRef
                  .read(chatRepoProvider)
                  .mutateSession(
                    sessionId: existing.id,
                    mutate: (latest) => current()
                        ? StudioWriterPending.recover(
                            latest,
                            interruptedText: 'error_request_cancelled'.tr(),
                          )
                        : null,
                  ) ??
              existing;
          if (!current()) return const ChatState();
          ChatSessionService.updateCache(recovered);
        }
        final fixed = _fixupSwipesWithImageResults(recovered);
        if (!identical(fixed, recovered)) {
          await buildRef.read(chatRepoProvider).put(fixed);
          if (!current()) return const ChatState();
          ChatSessionService.updateCache(fixed);
        }
        final start = fixed.messages.length > ChatState.initialPageSize
            ? fixed.messages.length - ChatState.initialPageSize
            : 0;
        final result = ChatState(session: fixed, visibleStartIndex: start);
        _buildComplete = true;
        return result;
      }
      final session = await _sessionSvc.createInitialSession(arg);
      if (!current()) return const ChatState();
      _buildComplete = true;
      return ChatState(session: session);
    } finally {
      selection.release();
    }
  }

  void loadOlderMessages() {
    final current = state.value;
    if (current == null || !current.hasMoreOlder || current.isLoadingOlder) {
      return;
    }

    final newStart = current.visibleStartIndex > ChatState.olderPageSize
        ? current.visibleStartIndex - ChatState.olderPageSize
        : 0;
    state = AsyncData(
      current.copyWith(visibleStartIndex: newStart, isLoadingOlder: false),
    );
  }

  late AbortHandler _abortHandler;

  AbortHandler _createAbortHandler(Ref buildRef, bool Function() current) =>
      AbortHandler(
        ref: buildRef,
        charId: arg,
        setState: (s) {
          if (current()) state = s;
        },
        getState: () => state,
        mutateSession: (sessionId, mutate) => buildRef
            .read(chatRepoProvider)
            .mutateSession(
              sessionId: sessionId,
              mutate: mutate,
              updatedAt: currentTimestampSeconds(),
            ),
        mutateContinuation: (sessionId, mutate, canCommit) => buildRef
            .read(chatRepoProvider)
            .mutateSession(
              sessionId: sessionId,
              mutate: mutate,
              updatedAt: currentTimestampSeconds(),
              canCommit: () => current() && canCommit(),
            ),
        loadSession: buildRef.read(chatRepoProvider).getById,
      );

  /// Claim before preparation awaits, so Apply and a new foreground turn cannot
  /// both pass an idle UI check. Keep the claim through durable settlement.
  Future<void> _withForegroundMutation(
    Future<void> Function() action, {
    void Function()? onBusy,
  }) async {
    if (!ref.mounted) {
      onBusy?.call();
      return;
    }
    final sessionId = state.value?.session?.id;
    if (sessionId == null) {
      onBusy?.call();
      return;
    }
    final lease = ref
        .read(sessionMutationGateProvider)
        .tryForeground(sessionId);
    if (lease == null) {
      onBusy?.call();
      return;
    }
    try {
      await action();
    } finally {
      lease.release();
    }
  }

  void setCancelToken(CancelToken token, {required int genId}) =>
      _abortHandler.setCancelToken(token, genId: genId);

  String? studioWriterPendingOwnerFor(int genId) =>
      _abortHandler.studioWriterPendingOwnerFor(genId);

  bool get isGeneratingImage => _abortHandler.isGeneratingImage;

  ChatSession _fixupSwipesWithImageResults(ChatSession session) =>
      ImageRecoveryService.fixupSwipesWithImageResults(session);

  void abortImageGeneration() => _abortHandler.abortImageGeneration();
  Future<void> abortGeneration() => _abortHandler.abortGeneration();
  void cancelImageGeneration() => _abortHandler.cancelImageGeneration();
  Future<void> retryImageGeneration() =>
      _withForegroundMutation(() => _imageRecoverySvc.retryImageGeneration());
  Future<void> findImageOnDisk(
    String messageId,
    String instruction, {
    int? blockIndex,
  }) async => _imageRecoverySvc.findImageOnDisk(
    messageId,
    instruction,
    blockIndex: blockIndex,
  );
  Future<void> selectImageVariant(
    String messageId,
    int blockIndex,
    int variantIndex,
  ) async =>
      _imageRecoverySvc.selectImageVariant(messageId, blockIndex, variantIndex);
  final Set<String> _queuedImageRetries = <String>{};
  Future<void> retryImageGenerationForMessage(
    String messageId, {
    bool failedOnly = false,
    int? blockIndex,
  }) async {
    // Per-image retries of the same message are distinct jobs, so the guard
    // keys on the block too — only a repeated tap on one block is dropped.
    final queueKey = '$messageId#${blockIndex ?? 'all'}';
    if (!_queuedImageRetries.add(queueKey)) return;
    try {
      await _withForegroundMutation(
        () => _imageRecoverySvc.retryImageGenerationForMessage(
          messageId,
          failedOnly: failedOnly,
          blockIndex: blockIndex,
        ),
      );
    } finally {
      _queuedImageRetries.remove(queueKey);
    }
  }

  ChatSessionService get _sessionSvc => ChatSessionService(ref);
  ImageRecoveryService get _imageRecoverySvc {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    return ImageRecoveryService(
      ref: ref,
      charId: arg,
      setImgGenCancelToken: (t) {
        abortHandler.imgGenCancelToken = t;
      },
      getImgGenCancelToken: () => abortHandler.imgGenCancelToken,
      startImageOperation: abortHandler.nextGenId,
      isCurrentGeneration: abortHandler.isCurrentGen,
      setState: (s) {
        if (ref.mounted && identical(_abortHandler, abortHandler)) state = s;
      },
      getState: () => state,
    );
  }

  // Controllers
  //
  // Message deletion, variation switches and edits all write the same session
  // row, and every one of them re-reads the durable row inside its own
  // transaction. One queue shared by all of them keeps those writes in UI
  // order — otherwise a swipe committed while a delete is still in flight
  // reads the pre-delete message list and writes it straight back, which is
  // how deleted messages reappeared on the next variation switch.
  final ChatSessionWriteQueue _sessionWrites = ChatSessionWriteQueue();

  /// Native repair refreshes only this SAME idle owner and latest durable row.
  /// It never writes a caller snapshot or creates/rebuilds a replacement chat.
  Future<bool> _refreshNativeLatest(
    String sessionId,
    int publication,
    bool Function() originalCurrent,
    bool Function() sourceCurrent,
  ) async {
    bool current() =>
        originalCurrent() &&
        sourceCurrent() &&
        ref.mounted &&
        _buildComplete &&
        !_sendInFlight &&
        _sessionChangesInFlight == 0 &&
        state.value?.session?.id == sessionId &&
        !state.value!.isGenerating &&
        !state.value!.isPostGenRunning &&
        !state.value!.isGeneratingImage &&
        !state.value!.isSendPending &&
        _sessionWrites.isCurrentPublication(publication);
    if (!current()) return false;
    final repo = ref.read(chatRepoProvider);
    ChatSessionService.clearCache(charId: arg);
    final latest = await repo.getById(sessionId);
    if (!current() || latest == null) return false;
    final previous = state.value!;
    ChatSessionService.updateCache(latest);
    state = AsyncData(
      ChatState(
        session: latest,
        visibleStartIndex: previous.visibleStartIndex.clamp(
          0,
          latest.messages.length,
        ),
        // Prompt identities must be rebuilt from the durable repaired state.
      ),
    );
    _invalidateHistory();
    return true;
  }

  bool _publishNativeVisibility(
    ChatSession durable,
    int publication,
    bool Function() originalCurrent,
  ) {
    // The effect has already committed. A newly requested send waits for the
    // queue; it must see the commit even if it retired the source observation.
    bool owns() =>
        originalCurrent() &&
        _buildComplete &&
        state.value?.session?.id == durable.id &&
        _sessionWrites.isCurrentPublication(publication);
    if (!owns()) return false;
    ChatSessionService.updateCache(durable);
    state = AsyncData(state.value!.copyWith(session: durable));
    if (!owns()) return false;
    ref.read(cachedTokenBreakdownProvider(arg).notifier).state = null;
    if (!owns()) return false;
    _invalidateHistory();
    return true;
  }

  late ChatMessageOpsController _messageOpsCtrl;
  late ChatSwipeController _swipeCtrl;
  late ChatDraftController _draftCtrl;

  void _createMessageControllers(Ref buildRef) {
    // Keep in-flight work bound to its original Ref. Only new operations use
    // the replacement controllers; the session write queue stays shared.
    _messageOpsCtrl = ChatMessageOpsController(
      ref: buildRef,
      charId: arg,
      setState: (s) => state = s,
      getState: () => state,
      invalidateHistory: _invalidateHistory,
      writes: _sessionWrites,
    );
    _swipeCtrl = ChatSwipeController(
      ref: buildRef,
      charId: arg,
      setState: (s) => state = s,
      getState: () => state,
      invalidateHistory: _invalidateHistory,
      writes: _sessionWrites,
    );
    _draftCtrl = ChatDraftController(
      ref: buildRef,
      setState: (s) => state = s,
      getState: () => state,
      writes: _sessionWrites,
    );
  }

  late ChatSessionController _sessionCtrl;
  Completer<void>? _sessionBuildRetired;

  /// Wait for THIS live initializer, not an old controller or a rebuilt owner.
  /// Riverpod's original future preserves initialization errors. Retirement
  /// releases callers even if the native registration barrier is still pending.
  Future<ChatSessionController?> _awaitSessionController() async {
    final buildRef = ref, retired = _sessionBuildRetired;
    bool current() =>
        buildRef.mounted &&
        retired != null &&
        !retired.isCompleted &&
        identical(_sessionBuildRetired, retired);
    if (!current()) return null;
    final initialization = future;
    await Future.any<void>([
      initialization.then<void>((_) {}),
      retired!.future,
    ]);
    if (!current() || !_buildComplete) return null;
    return _sessionCtrl;
  }

  ChatSessionController _createSessionController(Ref buildRef) =>
      ChatSessionController(
        ref: buildRef,
        charId: arg,
        setState: (s) {
          state = s;
        },
        getState: () => state,
        invalidateHistory: _invalidateHistory,
        fixupSwipesWithImageResults: _fixupSwipesWithImageResults,
      );

  void _invalidateHistory() => ref.invalidate(chatHistoryProvider);

  // Delegate methods to controllers
  Future<bool> editMessage(
    String messageId,
    String newContent, {
    String? tagStart,
    String? tagEnd,
  }) async {
    var saved = false;
    await _withForegroundMutation(() async {
      final index = state.value?.messages.indexWhere((m) => m.id == messageId);
      if (index == null || index < 0) return;
      saved = await _messageOpsCtrl.editMessage(
        index,
        newContent,
        tagStart: tagStart,
        tagEnd: tagEnd,
      );
    });
    return saved;
  }

  Future<void> moveMessage(int fromIndex, int toIndex) =>
      _withForegroundMutation(
        () => _messageOpsCtrl.moveMessage(fromIndex, toIndex),
      );

  Future<void> deleteMessage(int index) =>
      _withForegroundMutation(() => _messageOpsCtrl.deleteMessage(index));

  Future<void> deleteMessages(Set<int> indices) =>
      _withForegroundMutation(() => _messageOpsCtrl.deleteMessages(indices));

  Future<void> toggleMessageHidden(int index) =>
      _withForegroundMutation(() => _messageOpsCtrl.toggleMessageHidden(index));

  Future<void> setMessagesHidden(
    String sessionId,
    Set<String> messageIds, {
    required bool hidden,
  }) => _withForegroundMutation(
    () => _messageOpsCtrl.setMessagesHidden(
      sessionId,
      messageIds,
      hidden: hidden,
    ),
  );

  Future<void> toggleImageHidden(int index) =>
      _withForegroundMutation(() => _messageOpsCtrl.toggleImageHidden(index));

  Future<void> unhideAllMessages() =>
      _withForegroundMutation(_messageOpsCtrl.unhideAllMessages);

  Future<void> hideTopMessages(int count) =>
      _withForegroundMutation(() => _messageOpsCtrl.hideTopMessages(count));

  Future<void> clearChat() =>
      _withForegroundMutation(_messageOpsCtrl.clearChat);

  Future<void> setSwipe(int messageIndex, int swipeId) =>
      _withForegroundMutation(() => _swipeCtrl.setSwipe(messageIndex, swipeId));

  Future<void> changeSwipe(
    int messageIndex,
    int dir, {
    bool fromSwipe = false,
  }) => _withForegroundMutation(
    () => _swipeCtrl.changeSwipe(messageIndex, dir, fromSwipe: fromSwipe),
  );

  Future<void> changeAgentSwipe(
    int messageIndex,
    int dir, {
    bool fromSwipe = false,
  }) => _withForegroundMutation(
    () => _swipeCtrl.changeAgentSwipe(messageIndex, dir, fromSwipe: fromSwipe),
  );

  Future<void> deleteActiveSwipe(int messageIndex) =>
      _withForegroundMutation(() => _swipeCtrl.deleteActiveSwipe(messageIndex));

  Future<void> deleteActiveAgentSwipe(int messageIndex) =>
      _withForegroundMutation(
        () => _swipeCtrl.deleteActiveAgentSwipe(messageIndex),
      );

  Future<void> setGreeting(int messageIndex, int direction) =>
      _withForegroundMutation(
        () => _swipeCtrl.setGreeting(messageIndex, direction),
      );

  Future<void> switchSession(int? sessionIndex, {String? sessionId}) {
    // The message an impersonation wrote stays in the composer of the chat it
    // was written for; another session's first message must not inherit its
    // instruction.
    _pendingImpersonationGuidance = null;
    return _runSessionChange(
      (controller) =>
          controller.switchSession(sessionIndex, sessionId: sessionId),
    );
  }

  Future<void> createNewSession() {
    _pendingImpersonationGuidance = null;
    return _runSessionChange((controller) => controller.createNewSession());
  }

  Future<List<ChatSession>> getSessions() async {
    final buildRef = ref, retired = _sessionBuildRetired;
    final controller = await _awaitSessionController();
    if (controller == null ||
        !buildRef.mounted ||
        retired?.isCompleted == true ||
        !identical(_sessionBuildRetired, retired)) {
      throw StateError('Chat session initializer retired.');
    }
    return controller.getSessions();
  }

  Future<ChatSession?> branchSession(int index) async {
    final buildRef = ref, retired = _sessionBuildRetired;
    if (!buildRef.mounted) return null;
    final selection = buildRef
        .read(sessionMutationGateProvider)
        .trySelection(arg);
    if (selection == null) return null;
    _sessionChangesInFlight++;
    try {
      final maintenance = buildRef
          .read(chatNativeOwnerRegistryProvider)
          .beforeSessionSelection();
      if (maintenance != null) {
        await Future.any<void>([
          maintenance,
          if (retired != null) retired.future,
        ]);
      }
      if (!buildRef.mounted ||
          retired?.isCompleted == true ||
          !identical(_sessionBuildRetired, retired)) {
        return null;
      }
      final controller = await _awaitSessionController();
      if (controller == null ||
          !buildRef.mounted ||
          retired?.isCompleted == true ||
          !identical(_sessionBuildRetired, retired)) {
        return null;
      }
      return await controller.branchSession(index);
    } finally {
      _sessionChangesInFlight--;
      selection.release();
    }
  }

  Future<void> newSession() =>
      _runSessionChange((controller) => controller.createNewSession());

  Future<void> _runSessionChange(
    Future<void> Function(ChatSessionController controller) operation,
  ) async {
    final buildRef = ref, retired = _sessionBuildRetired;
    if (!buildRef.mounted) return;
    final selection = buildRef
        .read(sessionMutationGateProvider)
        .trySelection(arg);
    if (selection == null) return;
    _sessionChangesInFlight++;
    try {
      final maintenance = buildRef
          .read(chatNativeOwnerRegistryProvider)
          .beforeSessionSelection();
      if (maintenance != null) {
        await Future.any<void>([
          maintenance,
          if (retired != null) retired.future,
        ]);
      }
      if (!buildRef.mounted ||
          retired?.isCompleted == true ||
          !identical(_sessionBuildRetired, retired)) {
        return;
      }
      final controller = await _awaitSessionController();
      if (controller == null ||
          !buildRef.mounted ||
          retired?.isCompleted == true ||
          !identical(_sessionBuildRetired, retired)) {
        return;
      }
      await operation(controller);
      await _recoverPendingForSelectedSession();
    } finally {
      _sessionChangesInFlight--;
      selection.release();
    }
  }

  Future<void> _recoverPendingForSelectedSession() async {
    if (!ref.mounted) return;
    final current = state.value;
    final session = current?.session;
    if (current == null || session == null) return;
    final sessionId = session.id;
    // The selected session may be a cache snapshot from before the controller
    // phase was persisted. Let the repository inspect the durable row instead
    // of treating an absent cached key as proof that no recovery is needed.
    final recovered = await ref
        .read(chatRepoProvider)
        .mutateSession(
          sessionId: sessionId,
          mutate: (latest) {
            if (!ref.mounted || state.value?.session?.id != sessionId) {
              return null;
            }
            return StudioWriterPending.recover(
              latest,
              interruptedText: 'error_request_cancelled'.tr(),
            );
          },
        );
    if (!ref.mounted ||
        recovered == null ||
        state.value?.session?.id != sessionId) {
      return;
    }
    ChatSessionService.updateCache(recovered);
    state = AsyncData(state.requireValue.copyWith(session: recovered));
  }

  Future<void> saveDraft(String draftText) => _draftCtrl.saveDraft(draftText);

  /// Starts a send only when this notifier can take ownership immediately and
  /// resolves true after the user message is durably appended. UI callers keep
  /// the composer intact on a busy guard or persistence failure.
  Future<bool> trySendMessage(
    String text, {
    String? guidanceText,
    List<String> imageDataUrls = const [],
  }) {
    if (!ref.mounted ||
        _sendInFlight ||
        _sessionChangesInFlight > 0 ||
        ref.read(editingMessageIdProvider(arg)) != null) {
      return Future.value(false);
    }
    final current = state.value;
    if (current == null ||
        current.isGenerating ||
        current.isGeneratingImage ||
        current.isPostGenRunning) {
      return Future.value(false);
    }

    final durableAcceptance = Completer<bool>();
    unawaited(
      _sendMessage(
        text,
        guidanceText: guidanceText,
        imageDataUrls: imageDataUrls,
        durableAcceptance: durableAcceptance,
      ).catchError((Object error, StackTrace stackTrace) {
        debugPrint('[ChatNotifier] accepted send failed: $error\n$stackTrace');
        if (!durableAcceptance.isCompleted) {
          durableAcceptance.complete(false);
        }
      }),
    );
    return durableAcceptance.future;
  }

  Future<void> sendMessage(
    String text, {
    String? guidanceText,
    List<String> imageDataUrls = const [],
  }) => _sendMessage(
    text,
    guidanceText: guidanceText,
    imageDataUrls: imageDataUrls,
  );

  Future<void> _sendMessage(
    String text, {
    String? guidanceText,
    List<String> imageDataUrls = const [],
    Completer<bool>? durableAcceptance,
  }) => _withForegroundMutation(
    () => _sendMessageOwned(
      text,
      expectedSessionId: state.value?.session?.id,
      guidanceText: guidanceText,
      imageDataUrls: imageDataUrls,
      durableAcceptance: durableAcceptance,
    ),
    onBusy: () {
      if (durableAcceptance?.isCompleted == false) {
        durableAcceptance!.complete(false);
      }
    },
  );

  Future<void> _sendMessageOwned(
    String text, {
    required String? expectedSessionId,
    String? guidanceText,
    List<String> imageDataUrls = const [],
    Completer<bool>? durableAcceptance,
  }) async {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    if (!ref.mounted) {
      durableAcceptance?.complete(false);
      return;
    }
    final maintenance = ref
        .read(chatNativeOwnerRegistryProvider)
        .beforeSessionSelection();
    if (maintenance != null) await maintenance;
    if (!ref.mounted) {
      durableAcceptance?.complete(false);
      return;
    }
    await _sessionWrites.settle();
    if (!ref.mounted) {
      durableAcceptance?.complete(false);
      return;
    }
    if (ref.read(editingMessageIdProvider(arg)) != null) {
      durableAcceptance?.complete(false);
      return;
    }
    if (_sendInFlight) {
      durableAcceptance?.complete(false);
      return;
    }
    if (ref.read(editingMessageIdProvider(arg)) != null) {
      durableAcceptance?.complete(false);
      return;
    }
    final current = state.value;
    if (current == null ||
        current.session?.id != expectedSessionId ||
        current.isGenerating ||
        current.isGeneratingImage ||
        current.isPostGenRunning) {
      durableAcceptance?.complete(false);
      return;
    }
    _sendInFlight = true;
    // Claimed before the try so the `finally` sweep can see it. Bumped here
    // rather than at the optimistic paint: the claim order is the tap order.
    final sendPendingToken = ++_sendPendingSeq;
    // Stop must own preparation too. Allocating a fresh id in _runGeneration
    // after these awaits would resurrect a send that has already been aborted.
    final genId = abortHandler.nextGenId();
    bool ownsSend() =>
        ref.mounted &&
        abortHandler.isCurrentGen(genId) &&
        state.value?.session?.id == current.session!.id;

    try {
      // Stamp the message with the persona that sent it. The id is what the
      // chat resolves against later (a renamed persona keeps naming its old
      // messages correctly, a deleted one falls back to the letter avatar);
      // the name is the snapshot that survives the persona being deleted.
      final sendingPersona = ref.read(
        effectivePersonaForChatProvider((
          charId: arg,
          sessionId: current.session!.id,
        )),
      );
      // Attachments are stored split across `imagePath` (the first) and
      // `extraImagePaths` (the rest) — see [splitAttachments].
      final attachments = splitAttachments(
        imageDataUrls.take(maxMessageAttachments).toList(),
      );
      // Guided generation puts its instruction on the user message, so the
      // bubble shows what the reply was steered by. A guided impersonation
      // leaves its instruction pending instead — it belongs to the message
      // that impersonation wrote, which is this one.
      final pendingImpersonation = _pendingImpersonationGuidance;
      final effectiveGuidance =
          (guidanceText != null && guidanceText.isNotEmpty)
          ? guidanceText
          : pendingImpersonation;
      final effectiveGuidanceType =
          (guidanceText == null || guidanceText.isEmpty) &&
              pendingImpersonation != null
          ? 'IMPERSONATION'
          : 'GENERATION';

      final userMsg = ChatMessage(
        id: generateId(),
        role: 'user',
        content: text,
        timestamp: DateTime.now().millisecondsSinceEpoch,
        tokens: estimateTokens(text),
        imagePath: attachments.imagePath,
        extraImagePaths: attachments.extraImagePaths,
        personaId: sendingPersona?.id,
        personaName: sendingPersona?.name,
        guidanceText: effectiveGuidance,
        guidanceType: effectiveGuidanceType,
      );

      // Stop is available during read-only preflight, before persistence too.
      abortHandler.clearStreaming();
      state = AsyncData(current.copyWith(isSendPending: true));
      if (!await _checkContextBudget(
            current.session!.copyWith(messages: [...current.messages, userMsg]),
            genId: genId,
            requiredMessageId: userMsg.id,
          ) ||
          !ownsSend()) {
        return;
      }
      _pendingImpersonationGuidance = null;

      // Only the assistant *immediately* before the new message is accepted —
      // `ChatRepo.appendUserMessageAndAcceptCurrentVariation` enforces exactly
      // that and refuses the whole write otherwise. Scanning back past a
      // trailing user message (a send aborted before anything streamed leaves
      // one) named an older variation, so the append was silently dropped and
      // the message the user just sent disappeared.
      final trailing = current.messages.isEmpty ? null : current.messages.last;
      final acceptedAssistant = trailing?.role == 'assistant' ? trailing : null;
      final expectedAcceptedVariation = acceptedAssistant == null
          ? null
          : LorebookUseGenerationIdentity(
              sessionId: current.session!.id,
              messageId: acceptedAssistant.id,
              swipeId: acceptedAssistant.swipeId,
              agentSwipeId: acceptedAssistant.agentSwipeId,
            );

      // Show the user bubble immediately, but do not publish the generation
      // state (and therefore the assistant placeholder) until the user message
      // has been durably appended. This preserves the visual and durable causal
      // order even when a long chat takes time to encode and persist.
      //
      // `isSendPending` covers exactly that gap: the bubble is on screen, the
      // reply is on its way, and the WebView must not stamp a Regenerate
      // button under a message it is about to answer. Cleared atomically with
      // the `isGenerating` publish below, and swept in this method's `finally`
      // for the paths that return before ever reaching it.
      final optimisticSession = current.session!.copyWith(
        messages: [...current.messages, userMsg],
        draft: '',
        updatedAt: currentTimestampSeconds(),
      );
      // The typing bubble goes up with this paint, so name the phase now —
      // otherwise it shows the default "Generating…" for the whole durable
      // write, which is the claim this label exists to stop making.
      setGenerationPhase(ref, arg, GenerationPhase.preparing);
      // The bubble is painted from the streaming state, so it must be empty
      // before the bubble exists. `GenerationPipeline.run` clears it too, but
      // that is a whole durable append later — anything the previous run left
      // behind would be the reply the user just read, shown again under the
      // message they just sent until the first token replaces it.
      abortHandler.clearStreaming();
      state = AsyncData(
        current.copyWith(session: optimisticSession, isSendPending: true),
      );
      await _yieldToFrame();
      if (!ref.mounted) return;

      final updatedSession = expectedAcceptedVariation == null
          ? await ref
                .read(chatRepoProvider)
                .appendUserMessageAndClearDraft(
                  sessionId: current.session!.id,
                  message: userMsg,
                  updatedAt: currentTimestampSeconds(),
                  baseSession: current.session,
                )
          : await ref
                .read(chatRepoProvider)
                .appendUserMessageAndAcceptCurrentVariation(
                  sessionId: current.session!.id,
                  message: userMsg,
                  expectedPrecedingAssistant: expectedAcceptedVariation,
                  updatedAt: currentTimestampSeconds(),
                  baseSession: current.session,
                );
      if (!ref.mounted) return;
      if (updatedSession == null) {
        // The session row is gone — roll the optimistic append back.
        if (ownsSend()) state = AsyncData(current);
        return;
      }
      // The append is now durable, so later setup work must not keep the
      // composer blocked if a tracker or post-generation stage stalls.
      if (sendPendingToken == _sendPendingSeq) _sendInFlight = false;
      if (durableAcceptance != null && !durableAcceptance.isCompleted) {
        durableAcceptance.complete(true);
      }
      ChatSessionService.updateCache(updatedSession);
      _invalidateHistory();
      final afterWrite = state.value;
      if (!abortHandler.isCurrentGen(genId)) {
        // Stop cancels the reply, not the user's append. Finish publishing the
        // durable message without reopening the generation window, but never
        // replace a newer run/session's state.
        if (sendPendingToken == _sendPendingSeq &&
            afterWrite?.session?.id == updatedSession.id &&
            !afterWrite!.isGenerating &&
            !afterWrite.isPostGenRunning) {
          state = AsyncData(
            afterWrite.copyWith(session: updatedSession, isSendPending: false),
          );
        }
        await _commitAcceptedVariation(current.session!.id, acceptedAssistant);
        return;
      }
      // The session may have changed, or another operation (regenerate/continue)
      // may have started generating while the durable append was in flight —
      // bail out in either case.
      if (afterWrite == null ||
          afterWrite.isGenerating ||
          afterWrite.session?.id != updatedSession.id) {
        return;
      }
      state = AsyncData(
        afterWrite.copyWith(
          session: updatedSession,
          isGenerating: true,
          isSendPending: false,
          generationStartTime: DateTime.now(),
        ),
      );

      // Dispatch `afterUser` extension blocks. This is fire-and-forget — the
      // generation pipeline starts immediately, the post-gen service runs
      // the chain in the background and persists its own InfoBlocks.
      unawaited(_dispatchAfterUserBlocks(updatedSession, genId: genId));

      try {
        // Commit the exact visible green/blue swipe, never whichever Ledger
        // call happened to finish most recently.
        //
        // Deliberately after the `isGenerating` publish: these are three more
        // DB round-trips, and the typing bubble is injected off that flag, so
        // running them in front of it delayed the bubble by their full cost on
        // every send. They still run before `_runGeneration`, which is the
        // ordering that matters — prompt assembly reads the committed snapshot
        // and the activated facts. Inside this `try` so a failure settles the
        // generation state it now runs behind, instead of escaping with
        // `isGenerating` stuck true.
        await _commitAcceptedVariation(current.session!.id, acceptedAssistant);
        if (!ownsSend()) return;

        final charRepo = ref.read(characterRepoProvider);
        final character = await charRepo.getById(arg);
        if (!ownsSend()) return;
        if (character != null) {
          final talkativeness = character.extensions['talkativeness'];
          if (talkativeness is num && talkativeness < 1.0) {
            final roll = DateTime.now().microsecond % 100 / 100.0;
            if (roll > talkativeness) {
              abortHandler.clearStreaming();
              state = AsyncData(
                current.copyWith(session: updatedSession, isGenerating: false),
              );
              return;
            }
          }
        }

        await _runGeneration(
          updatedSession,
          current,
          genId: genId,
          guidanceText: guidanceText,
        );
      } catch (e, st) {
        debugPrint('[ChatNotifier] send setup failed: $e\n$st');
        if (!ownsSend()) return;
        final latest = state.value;
        if (latest?.session?.id == updatedSession.id) {
          state = AsyncData(
            latest!.copyWith(
              isGenerating: false,
              isGeneratingImage: false,
              isPostGenRunning: false,
              error: e.toString(),
            ),
          );
        }
      }
    } finally {
      if (durableAcceptance != null && !durableAcceptance.isCompleted) {
        durableAcceptance.complete(false);
      }
      if (sendPendingToken == _sendPendingSeq) _sendInFlight = false;
      _clearSendPending(sendPendingToken);
      // A send that never reached the pipeline (session gone, ownership lost,
      // a throw) owns the phase it set above and has to put it back. The
      // pipeline already resets it on the paths that did reach it, so this is
      // a no-op there; the guard keeps it from clobbering whichever run took
      // ownership instead.
      final settled = state.value;
      if (ref.mounted &&
          abortHandler.isCurrentGen(genId) &&
          settled != null &&
          !settled.isGenerating &&
          !settled.isSendPending &&
          !settled.isPostGenRunning) {
        setGenerationPhase(ref, arg, GenerationPhase.idle);
      }
    }
  }

  /// Drops [ChatState.isSendPending] if [token]'s send still owns it. The
  /// normal path clears the flag atomically with the `isGenerating` publish;
  /// this covers the returns that never get there (session gone, ownership
  /// lost, a throw) so the Regenerate button cannot stay withheld for the rest
  /// of the session. A newer send owns a newer token and is left alone.
  void _clearSendPending(int token) {
    if (token != _sendPendingSeq) return;
    if (!ref.mounted) return;
    final latest = state.value;
    if (latest == null || !latest.isSendPending) return;
    state = AsyncData(latest.copyWith(isSendPending: false));
  }

  /// Records that the assistant variation the user was looking at when they
  /// sent is the accepted one: commits its tracker snapshot and activates the
  /// knowledge facts anchored to it. No-op when the send had no preceding
  /// assistant message, or when that variation carries no snapshot.
  /// This belongs to the accepted user append: Stop cancels the reply, not the
  /// preceding variation's acceptance. The caller rechecks run ownership before
  /// launching any generation after this durable work settles.
  Future<void> _commitAcceptedVariation(
    String sessionId,
    ChatMessage? acceptedAssistant,
  ) async {
    if (acceptedAssistant == null) return;
    final snapshotRepo = ref.read(trackerSnapshotRepoProvider);
    final committedSnapshot = await snapshotRepo.getByAnchor(
      sessionId: sessionId,
      messageId: acceptedAssistant.id,
      swipeId: acceptedAssistant.swipeId,
      agentSwipeId: acceptedAssistant.agentSwipeId,
    );
    if (committedSnapshot == null) return;
    if (!ref.mounted) return;
    await snapshotRepo.commit(
      sessionId: committedSnapshot.sessionId,
      messageId: committedSnapshot.messageId,
      swipeId: committedSnapshot.swipeId,
      agentSwipeId: committedSnapshot.agentSwipeId,
    );
    if (!ref.mounted) return;
    await ref
        .read(characterKnowledgeFactRepoProvider)
        .activateAnchor(
          sessionId: sessionId,
          messageId: committedSnapshot.messageId,
          swipeId: committedSnapshot.swipeId,
          agentSwipeId: committedSnapshot.agentSwipeId,
        );
  }

  /// Waits for the pending frame to be built before returning, so an
  /// optimistic state update is actually pushed to the WebView bridge before
  /// the caller starts heavy synchronous work (session JSON encode/decode) on
  /// the UI isolate. Without this the update is scheduled but the frame that
  /// carries it can be starved until the write finishes — exactly the delay
  /// the optimistic update exists to remove. The timeout keeps the send path
  /// alive if no frame is produced (e.g. the app is backgrounded).
  Future<void> _yieldToFrame() async {
    Future<void>? endOfFrame;
    try {
      endOfFrame = SchedulerBinding.instance.endOfFrame;
    } catch (e) {
      // No binding (headless / unit tests) — there is no frame to wait on.
      debugPrint('[ChatNotifier] frame yield skipped: $e');
    }
    if (endOfFrame == null) return;
    await endOfFrame.timeout(
      const Duration(milliseconds: 200),
      onTimeout: () {},
    );
  }

  Future<void> _dispatchAfterUserBlocks(
    ChatSession session, {
    required int genId,
  }) async {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    try {
      if (!ref.mounted || !abortHandler.isCurrentGen(genId)) return;
      final charRepo = ref.read(characterRepoProvider);
      final character = await charRepo.getById(arg);
      if (!ref.mounted || !abortHandler.isCurrentGen(genId)) return;
      if (character == null) return;
      final post = ref.read(extensionPostGenServiceProvider);
      await post.runAfterUserBlocks(
        charId: arg,
        session: session,
        character: character,
        persona: ref.read(
          effectivePersonaForChatProvider((charId: arg, sessionId: session.id)),
        ),
      );
    } catch (e) {
      debugPrint('[ChatNotifier] afterUser dispatch failed: $e');
    }
  }

  Future<void> regenerateLastAssistant({
    String? guidanceText,
    bool studioFinalOnly = false,
    String? expectedMessageId,
  }) async {
    final preparation = state.value;
    final expectedSessionId = preparation?.session?.id;
    final expectedFinalTarget = studioFinalOnly
        ? preparation?.messages.lastOrNull
        : null;
    final canPaintPreparation =
        preparation?.session != null &&
        preparation!.isGenerating == false &&
        preparation.isGeneratingImage == false &&
        preparation.isPostGenRunning == false;
    if (canPaintPreparation) {
      setGenerationPhase(ref, arg, GenerationPhase.preparing);
      state = AsyncData(
        preparation.copyWith(
          isSendPending: true,
          generationStartTime: DateTime.now(),
        ),
      );
    }
    try {
      await _withForegroundMutation(
        () => _regenerateLastAssistant(
          guidanceText: guidanceText,
          studioFinalOnly: studioFinalOnly,
          expectedMessageId: expectedMessageId,
          expectedFinalTarget: expectedFinalTarget,
          expectedSessionId: expectedSessionId,
        ),
      );
    } finally {
      final current = state.value;
      if (current != null &&
          current.session?.id == expectedSessionId &&
          current.isSendPending) {
        state = AsyncData(current.copyWith(isSendPending: false));
        setGenerationPhase(ref, arg, GenerationPhase.idle);
      }
    }
  }

  Future<void> _regenerateLastAssistant({
    String? guidanceText,
    bool studioFinalOnly = false,
    String? expectedMessageId,
    ChatMessage? expectedFinalTarget,
    required String? expectedSessionId,
  }) async {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    if (!ref.mounted) return;
    final maintenance = ref
        .read(chatNativeOwnerRegistryProvider)
        .beforeSessionSelection();
    if (maintenance != null) await maintenance;
    if (!ref.mounted) return;
    if (state.value?.session?.id != expectedSessionId) return;
    if (ref.read(editingMessageIdProvider(arg)) != null) return;
    if (state.value?.isGenerating == true ||
        state.value?.isPostGenRunning == true) {
      await abortGeneration();
    }
    await _sessionWrites.settle();
    if (!ref.mounted) return;
    if (ref.read(editingMessageIdProvider(arg)) != null) return;
    final current = state.value;
    if (current == null ||
        current.session == null ||
        current.session!.id != expectedSessionId ||
        current.isGenerating ||
        current.isGeneratingImage ||
        current.isPostGenRunning) {
      return;
    }
    final lastIdx = current.messages.length - 1;
    if (lastIdx < 0) return;

    final lastMsg = current.messages[lastIdx];
    if (expectedMessageId != null && lastMsg.id != expectedMessageId) return;
    if (studioFinalOnly && lastMsg.role != 'assistant') return;
    bool sameFinalTarget(ChatMessage? target) =>
        expectedFinalTarget != null &&
        target != null &&
        target.id == expectedFinalTarget.id &&
        target.swipeId == expectedFinalTarget.swipeId &&
        jsonEncode(target.swipesMeta) ==
            jsonEncode(expectedFinalTarget.swipesMeta);
    if (studioFinalOnly && !sameFinalTarget(lastMsg)) return;
    // A writer-only retry keeps the instruction that produced this phase.
    if (studioFinalOnly) guidanceText = lastMsg.guidanceText;

    final genId = abortHandler.nextGenId();
    final budgetSession = current.session!.copyWith(
      messages: lastMsg.role == 'assistant'
          ? current.messages.take(lastIdx).toList()
          : current.messages,
    );
    if (!await _checkContextBudget(
      budgetSession,
      genId: genId,
      requiredMessageId: budgetSession.messages.lastOrNull?.id,
    )) {
      return;
    }

    if (studioFinalOnly && !sameFinalTarget(state.value?.messages.lastOrNull)) {
      return;
    }

    if (lastMsg.role == 'user') {
      state = AsyncData(
        current.copyWith(
          isGenerating: true,
          isSendPending: false,
          generationStartTime: DateTime.now(),
        ),
      );
      final promptSession = current.session!.copyWith(
        messages: current.messages,
        updatedAt: currentTimestampSeconds(),
      );
      // Re-running the reply to a guided message re-uses that message's own
      // instruction: it is the one its bubble shows, so a regenerate that
      // dropped it would answer a prompt the chat no longer describes.
      await _runGeneration(
        promptSession,
        current,
        genId: genId,
        saveSession: current.session!,
        guidanceText: guidanceText ?? lastMsg.guidanceText,
      );
      return;
    }

    // Guidance on a reply that already exists is a guided *swipe*: the new
    // variation carries it, and the bubble shows it for as long as that
    // variation is the one on screen.
    final guidanceType = guidanceText != null && guidanceText.trim().isNotEmpty
        ? 'SWIPE'
        : 'GENERATION';

    final prevAssistant = lastMsg;
    final regenTargetId = prevAssistant.id;
    abortHandler.restorationMessage = prevAssistant;
    abortHandler.writerOnlyGeneration = studioFinalOnly;

    // Open the result slot immediately. This is UI-only; saveSession and the
    // restoration snapshot still hold the original variation for Stop.
    final pending = studioFinalOnly
        ? null
        : planFullRegenSlot(prevAssistant, '', <String, dynamic>{});

    final clearedMsg = prevAssistant.copyWith(
      content: '',
      // Writer-only regeneration keeps the completed Think visible above the
      // empty streaming body. Only a full regeneration discards that phase.
      reasoning: studioFinalOnly ? prevAssistant.reasoning : null,
      isTyping: true,
      genTime: null,
      tokens: null,
      time: null,
      isError: false,
      swipes: pending?.swipes ?? prevAssistant.swipes,
      swipeId: pending?.index ?? prevAssistant.swipeId,
      swipesMeta: pending?.meta ?? prevAssistant.swipesMeta,
      agentSwipes: studioFinalOnly ? prevAssistant.agentSwipes : const [],
      agentSwipeId: studioFinalOnly ? prevAssistant.agentSwipeId : 0,
      // The pending variation owns the instruction from the moment it opens,
      // so the block is up while the reply streams; a plain regenerate clears
      // whatever the previous variation showed.
      guidanceText: guidanceType == 'SWIPE' ? guidanceText : null,
      guidanceType: guidanceType,
    );
    final clearedMessages = [...current.messages];
    clearedMessages[lastIdx] = clearedMsg;
    final clearedSession = current.session!.copyWith(
      messages: clearedMessages,
      updatedAt: currentTimestampSeconds(),
    );

    state = AsyncData(
      ChatState(
        session: clearedSession,
        isGenerating: true,
        generationStartTime: DateTime.now(),
        regenTargetId: regenTargetId,
        visibleStartIndex: current.visibleStartIndex,
      ),
    );

    final promptMessages = [...current.messages];
    promptMessages.removeAt(lastIdx);
    final promptSession = current.session!.copyWith(
      messages: promptMessages,
      updatedAt: currentTimestampSeconds(),
    );

    await _runGeneration(
      promptSession,
      current,
      genId: genId,
      saveSession: current.session!,
      guidanceText: guidanceText,
      guidanceType: guidanceType,
      regenTargetId: regenTargetId,
      studioFinalOnly: studioFinalOnly,
    );
  }

  /// Impersonation: generate the user's next message from the preset's
  /// `impersonationPrompt` and stream it into the compose box (never into the
  /// chat). Optional [guidanceText] steers it via the guided-impersonation
  /// wrapper. Mirrors hydall/Glaze `startImpersonation`.
  Future<void> impersonate({String? guidanceText}) async {
    await _withForegroundMutation(
      () => _impersonate(
        guidanceText: guidanceText,
        expectedSessionId: state.value?.session?.id,
      ),
    );
  }

  Future<void> _impersonate({
    String? guidanceText,
    required String? expectedSessionId,
  }) async {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    if (!ref.mounted) return;
    final maintenance = ref
        .read(chatNativeOwnerRegistryProvider)
        .beforeSessionSelection();
    if (maintenance != null) await maintenance;
    if (!ref.mounted) return;
    if (ref.read(editingMessageIdProvider(arg)) != null) return;
    await _sessionWrites.settle();
    if (!ref.mounted) return;
    if (ref.read(editingMessageIdProvider(arg)) != null) return;
    final current = state.value;
    if (current == null ||
        current.session == null ||
        current.session!.id != expectedSessionId ||
        current.isGenerating ||
        current.isGeneratingImage ||
        current.isPostGenRunning) {
      return;
    }
    final session = current.session!;
    // Held for the message this run is about to write: the send stamps it on
    // the user bubble as GUIDED IMPERSONATION. An unguided run clears it so a
    // previous instruction cannot follow an unrelated message.
    _pendingImpersonationGuidance =
        (guidanceText != null && guidanceText.trim().isNotEmpty)
        ? guidanceText.trim()
        : null;
    // Impersonation never restores a chat message on abort — clear any stale
    // restoration target left by a prior regenerate so Stop only drops the
    // streamed input text.
    abortHandler.restorationMessage = null;
    final genId = abortHandler.nextGenId();
    final service = ImpersonationService(
      ref: ref,
      charId: arg,
      isAborted: () => !abortHandler.isCurrentGen(genId),
    );

    final impersonationPrompt = service.resolveImpersonationPrompt(session.id);
    if (impersonationPrompt == null) {
      ref.read(impersonationNeedsConfigProvider(arg).notifier).state = true;
      return;
    }

    ref.read(impersonationStateProvider(arg).notifier).state =
        const ImpersonationState(active: true, text: '');
    state = AsyncData(
      current.copyWith(isGenerating: true, generationStartTime: DateTime.now()),
    );

    try {
      await service.run(
        session: session,
        impersonationPrompt: impersonationPrompt,
        guidanceText: guidanceText,
        setCancelToken: (token) =>
            abortHandler.setCancelToken(token, genId: genId),
        onDelta: (text) {
          if (!ref.mounted || !abortHandler.isCurrentGen(genId)) return;
          ref.read(impersonationStateProvider(arg).notifier).state =
              ImpersonationState(active: true, text: text);
        },
      );
    } catch (e, st) {
      debugPrint('[ChatNotifier] impersonation failed: $e\n$st');
    } finally {
      if (ref.mounted) {
        // Settle the impersonation state (keep whatever text streamed so far so
        // the user can edit/send it) regardless of who won the genId race.
        final impersonation = ref.read(impersonationStateProvider(arg));
        if (impersonation.active) {
          ref.read(impersonationStateProvider(arg).notifier).state =
              ImpersonationState(active: false, text: impersonation.text);
        }
        // Only clear the generating flag if this run still owns the slot; an
        // abort/newer generation already reset it otherwise.
        if (abortHandler.isCurrentGen(genId)) {
          final latest = state.value;
          if (latest != null && latest.isGenerating) {
            state = AsyncData(latest.copyWith(isGenerating: false));
          }
        }
      }
    }
  }

  /// Extend the trailing assistant message with a fresh generation, then fold
  /// the result back into that message. Runs the ordinary chat pipeline —
  /// same transport, same protocol, same post-generation stages as a send —
  /// with the continue instruction injected right after the reply being
  /// extended. See `docs/INVARIANTS.md` INV-CM1..INV-CM4.
  Future<void> continueMessage() async {
    await _withForegroundMutation(
      () => _continueMessage(state.value?.session?.id),
    );
  }

  Future<void> _continueMessage(String? expectedSessionId) async {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    if (!ref.mounted) return;
    final maintenance = ref
        .read(chatNativeOwnerRegistryProvider)
        .beforeSessionSelection();
    if (maintenance != null) await maintenance;
    if (!ref.mounted) return;
    if (ref.read(editingMessageIdProvider(arg)) != null) return;
    await _sessionWrites.settle();
    if (!ref.mounted) return;
    if (ref.read(editingMessageIdProvider(arg)) != null) return;
    final current = state.value;
    if (current == null ||
        current.session == null ||
        current.session!.id != expectedSessionId ||
        current.isGenerating ||
        current.isGeneratingImage ||
        current.isPostGenRunning) {
      return;
    }
    final lastIdx = current.messages.length - 1;
    if (lastIdx < 0) return;
    final lastMsg = current.messages[lastIdx];
    if (lastMsg.role != 'assistant') {
      // Nothing to extend when the user spoke last — the useful action there
      // is a plain reply to that message. `regenerateLastAssistant` already
      // routes a trailing user message through the full generation pipeline
      // (post-gen stages included), so reuse it instead of continuing an
      // assistant message that is no longer at the end of the chat.
      if (lastMsg.role == 'user') await regenerateLastAssistant();
      return;
    }

    final genId = abortHandler.nextGenId();
    if (!await _checkContextBudget(
      current.session!,
      genId: genId,
      requiredMessageId: lastMsg.id,
    )) {
      return;
    }
    // Continuation never rolls a message back on abort; drop any restoration
    // snapshot a previous regenerate left behind so Stop cannot re-append it.
    abortHandler.restorationMessage = null;
    state = AsyncData(
      current.copyWith(
        isGenerating: true,
        generationStartTime: DateTime.now(),
        continuationTargetId: lastMsg.id,
      ),
    );

    final promptSession = current.session!.copyWith(
      messages: current.messages,
      updatedAt: currentTimestampSeconds(),
    );
    await _runGeneration(
      promptSession,
      current,
      genId: genId,
      continueTargetId: lastMsg.id,
    );
  }

  /// Read-only preflight before appending a user turn or opening a new swipe.
  /// It retains the same claim through preparation: Stop cannot restart it.
  Future<bool> _checkContextBudget(
    ChatSession session, {
    required int genId,
    String? requiredMessageId,
  }) async {
    final ref = this.ref;
    final abortHandler = _abortHandler;
    final initial = state.value;
    bool owns() =>
        ref.mounted &&
        abortHandler.isCurrentGen(genId) &&
        identical(state.value, initial) &&
        state.value?.session?.id == session.id &&
        ref.read(editingMessageIdProvider(arg)) == null;
    try {
      final turn = await ref
          .read(studioTurnConfigResolverProvider)
          .resolve(session.id);
      if (!owns()) return false;
      // Studio has independent final/agent budgets, not the ordinary preset.
      if (turn.enabled) return true;
      final inputs = await ref
          .read(promptPayloadBuilderProvider)
          .collectInputs(charId: arg, session: session);
      if (!owns()) return false;
      final result = await buildFromInputsInIsolate(
        inputs,
        boundedOrdinaryHistory:
            boundedOrdinarySendPromptEnabled && requiredMessageId != null,
      );
      if (!owns()) return false;
      if (promptFitsContext(
        inputs.apiConfig,
        result.breakdown,
        requiredMessageId: requiredMessageId,
      )) {
        return true;
      }
      ref.read(contextBudgetNoticeProvider(arg).notifier).state++;
      return false;
    } catch (error) {
      if (!owns()) return false;
      // Existing pipeline owns missing configuration and other build errors.
      // Only a proven budget failure rejects preparation here.
      debugPrint('[ChatNotifier] context preflight unavailable: $error');
      return true;
    }
  }

  Future<void> _runGeneration(
    ChatSession session,
    ChatState current, {
    int? genId,
    ChatSession? saveSession,
    String? guidanceText,
    String guidanceType = 'GENERATION',
    String? regenTargetId,
    String? continueTargetId,
    bool studioFinalOnly = false,
  }) {
    final runGenId = genId ?? _abortHandler.nextGenId();
    if (!ref.mounted || !_abortHandler.isCurrentGen(runGenId)) {
      return Future<void>.value();
    }
    // The typing bubble is already on screen (isGenerating flipped true just
    // before this call), so name the phase it is actually in rather than
    // letting it claim the model is writing while the prompt is still being
    // assembled. Every later transition is published from the stage that
    // owns it; the pipeline resets to idle on the way out.
    setGenerationPhase(
      ref,
      arg,
      studioFinalOnly ? GenerationPhase.writer : GenerationPhase.preparing,
    );
    final pipeline = GenerationPipeline(
      ref: ref,
      charId: arg,
      abortHandler: _abortHandler,
      setState: (s) {
        state = s;
      },
      getState: () => state,
    );
    return pipeline.run(
      genId: runGenId,
      session: session,
      saveSession: saveSession,
      guidanceText: guidanceText,
      guidanceType: guidanceType,
      previousSwipes: null,
      regenTargetId: regenTargetId,
      continueTargetId: continueTargetId,
      studioFinalOnly: studioFinalOnly,
    );
  }

  /// Re-run POST-cleaner on an existing assistant message. Triggers a new
  /// 'cleaned' blue sub-swipe appended to the target message, cleaning the
  /// final (agentSwipes[0]) text. See [GenerationPipeline.rerunCleaner].
  Future<void> rerunCleaner(String messageId) async {
    await _withForegroundMutation(() => _rerunCleaner(messageId));
  }

  Future<void> _rerunCleaner(String messageId) async {
    if (!ref.mounted) return;
    final current = state.value;
    if (current == null || current.isGenerating || current.isPostGenRunning) {
      return;
    }
    final sessionId = current.session?.id;
    if (sessionId == null) return;
    final pipeline = GenerationPipeline(
      ref: ref,
      charId: arg,
      abortHandler: _abortHandler,
      setState: (s) {
        state = s;
      },
      getState: () => state,
    );
    await pipeline.rerunCleaner(sessionId: sessionId, messageId: messageId);
  }
}
