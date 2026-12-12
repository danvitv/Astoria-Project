import 'package:dio/dio.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/llm/diagnostics/studio_runtime_diagnostics.dart';
import '../../core/llm/generation_phase.dart';
import '../../core/models/chat_message.dart';
import '../../core/state/card_rewriter_providers.dart';
import '../../core/utils/id_generator.dart';
import '../extensions/services/extension_post_gen_service.dart';
import 'chat_provider.dart' show streamingStateProvider;
import 'state/generation_phase_provider.dart';
import 'state/post_cleaner_state_provider.dart'
    show PostCleanerState, cleanerCancelTokenProvider, postCleanerStateProvider;
import 'state/studio_cycle_state_provider.dart';
import 'chat_session_service.dart';
import 'chat_state.dart';
import 'services/continuation_message_merger.dart';
import 'services/studio_writer_pending.dart';
import 'services/variation_error_state.dart';

typedef AbortSessionMutation =
    Future<ChatSession?> Function(
      String sessionId,
      ChatSession? Function(ChatSession latest) mutate,
    );

class AbortHandler {
  final Ref _ref;
  final String _charId;
  final void Function(AsyncValue<ChatState>) _setState;
  final AsyncValue<ChatState> Function() _getState;
  final AbortSessionMutation _mutateSession;
  final Future<ChatSession?> Function(
    String sessionId,
    ChatSession? Function(ChatSession latest) mutate,
    bool Function() canCommit,
  )?
  _mutateContinuation;
  final Future<ChatSession?> Function(String sessionId) _loadSession;

  CancelToken? _cancelToken;
  int? _cancelTokenGenId;
  CancelToken? _imgGenCancelToken;
  final Set<CancelToken> _ownedTokens = Set<CancelToken>.identity();
  ChatMessage? _restorationMessage;
  int _activeGenId = 0;
  Future<void>? _abortFuture;
  bool _disposed = false;

  AbortHandler({
    required this._ref,
    required this._charId,
    required this._setState,
    required this._getState,
    required this._mutateSession,
    this._mutateContinuation,
    required this._loadSession,
  });

  bool writerOnlyGeneration = false;
  String? _studioWriterPendingOwnerId;

  int nextGenId() {
    writerOnlyGeneration = false;
    _studioWriterPendingOwnerId = null;
    return ++_activeGenId;
  }

  bool isCurrentGen(int genId) => !_disposed && _activeGenId == genId;

  /// A durable run nonce, distinct across provider rebuilds that reset genId.
  String? studioWriterPendingOwnerFor(int genId) {
    if (!isCurrentGen(genId)) return null;
    return _studioWriterPendingOwnerId ??= generateId();
  }

  /// Retires this owner without accessing Ref, publishing state or settling DB
  /// work. Unlike Stop, this is safe during provider lifetime cleanup.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _activeGenId++;
    final generationToken = _cancelToken;
    final imageToken = _imgGenCancelToken;
    _cancelToken = null;
    _imgGenCancelToken = null;
    generationToken?.cancel();
    imageToken?.cancel();
    _cancelOwnedTokens();
  }

  /// Captures transport ownership independently of shared provider state.
  void registerOwnedToken(CancelToken token) {
    if (_disposed) {
      if (!token.isCancelled) token.cancel();
      return;
    }
    _ownedTokens.add(token);
  }

  void unregisterOwnedToken(CancelToken token) {
    _ownedTokens.remove(token);
  }

  void _cancelOwnedTokens() {
    final tokens = _ownedTokens.toList(growable: false);
    _ownedTokens.clear();
    for (final token in tokens) {
      if (!token.isCancelled) token.cancel();
    }
  }

  // ignore: unnecessary_getters_setters
  ChatMessage? get restorationMessage => _restorationMessage;
  set restorationMessage(ChatMessage? msg) => _restorationMessage = msg;

  CancelToken? get imgGenCancelToken => _imgGenCancelToken;
  set imgGenCancelToken(CancelToken? t) {
    if (_disposed) {
      t?.cancel();
      return;
    }
    _imgGenCancelToken = t;
  }

  bool get isGeneratingImage =>
      _imgGenCancelToken != null && !(_imgGenCancelToken!.isCancelled);

  void setCancelToken(CancelToken token, {required int genId}) {
    if (!isCurrentGen(genId)) {
      token.cancel();
      return;
    }
    _cancelToken = token;
    _cancelTokenGenId = genId;
  }

  void abortImageGeneration() {
    if (!_ref.mounted) return;
    _imgGenCancelToken?.cancel();
  }

  void cancelImageGeneration() {
    if (!_ref.mounted) return;
    _imgGenCancelToken?.cancel();
  }

  void clearStreaming() {
    if (!_ref.mounted) return;
    _ref.read(streamingStateProvider(_charId).notifier).state =
        const StreamingState();
  }

  void clearStudioCycle() {
    if (!_ref.mounted) return;
    final cur = _ref.read(studioCycleStateProvider);
    if (cur.phase == StudioCyclePhase.running ||
        cur.phase == StudioCyclePhase.writingFinal) {
      _ref.read(studioCycleStateProvider.notifier).state =
          const StudioCycleState.idle();
    }
  }

  Future<void> abortGeneration() {
    final active = _abortFuture;
    if (active != null) return active;
    final future = _abortGeneration();
    _abortFuture = future;
    return future.whenComplete(() {
      if (identical(_abortFuture, future)) _abortFuture = null;
    });
  }

  Future<void> _abortGeneration() async {
    if (_disposed || !_ref.mounted) return;
    final pendingOwnerId = _studioWriterPendingOwnerId;
    _studioWriterPendingOwnerId = null;
    final writerOnly = writerOnlyGeneration;
    writerOnlyGeneration = false;
    final restorationSnapshot = _restorationMessage;
    _restorationMessage = null;
    final stoppedToken = _cancelTokenGenId == _activeGenId
        ? _cancelToken
        : null;
    final abortGenId = ++_activeGenId;
    final StreamingState partialStreaming = _ref.read(
      streamingStateProvider(_charId),
    );
    _cancelToken?.cancel();
    _cancelToken = null;
    _imgGenCancelToken?.cancel();
    _imgGenCancelToken = null;
    _cancelOwnedTokens();
    // Cancel any in-flight post-gen work (cleaner, fact-checker, ledger).
    // The ledger shares the cleaner's CancelToken, so one cancel covers both.
    final cleanerToken = _ref.read(cleanerCancelTokenProvider);
    if (cleanerToken != null && !cleanerToken.isCancelled) {
      cleanerToken.cancel('User aborted post-gen');
    }
    _ref.read(cleanerCancelTokenProvider.notifier).state = null;
    _ref.read(extensionPostGenServiceProvider).cancelBlocks();
    final sessionId = _getState().value?.session?.id;
    if (sessionId != null) {
      _ref.read(automatedCardEvolutionServiceProvider).cancelSession(sessionId);
    }
    _ref.read(postCleanerStateProvider.notifier).state =
        const PostCleanerState.idle();
    clearStreaming();
    clearStudioCycle();
    setGenerationPhase(_ref, _charId, GenerationPhase.idle);

    if (!_ref.mounted || !isCurrentGen(abortGenId)) return;
    final current = _getState().value;
    if (current != null && (current.isGenerating || current.isPostGenRunning)) {
      final session = current.session;
      bool ownsAbort() =>
          _ref.mounted &&
          isCurrentGen(abortGenId) &&
          _getState().value?.session?.id == session?.id;
      try {
        ChatSession? durableSession;
        if (session != null && writerOnly) {
          durableSession = await _loadSession(session.id);
        } else {
          if (session != null && pendingOwnerId != null) {
            final interrupted = 'error_request_cancelled'.tr();
            durableSession = await _mutateSession(session.id, (latest) {
              if (!ownsAbort()) return null;
              return StudioWriterPending.recover(
                latest,
                ownerId: pendingOwnerId,
                interruptedText: interrupted,
                partialText: partialStreaming.text,
                partialReasoning: partialStreaming.reasoning,
              );
            });
          }
          if (!ownsAbort()) return;
          durableSession ??= await _finalizeAbortWithPartial(
            current,
            partialStreaming,
            restorationSnapshot,
            stoppedToken,
            ownsAbort,
          );
        }
        if (!ownsAbort()) return;
        if (durableSession != null) {
          ChatSessionService.updateCache(durableSession);
        }
        // A missing durable row is not permission to show the retry's
        // optimistic typing placeholder as if it were a saved variation.
        final settled = writerOnly && durableSession == null
            ? ChatState(visibleStartIndex: current.visibleStartIndex)
            : current;
        _setState(
          AsyncData(
            settled.copyWith(
              session: durableSession,
              isGenerating: false,
              isGeneratingImage: false,
              isPostGenRunning: false,
              regenTargetId: null,
              continuationTargetId: null,
            ),
          ),
        );
      } catch (error) {
        if (!ownsAbort()) return;
        ChatSession? durableSession;
        try {
          if (session != null) durableSession = await _loadSession(session.id);
        } catch (_) {
          // The failed save remains the reported error. Still settle Stop.
        }
        if (!ownsAbort()) return;
        if (durableSession != null) {
          ChatSessionService.updateCache(durableSession);
        }
        final settled = writerOnly && durableSession == null
            ? ChatState(visibleStartIndex: current.visibleStartIndex)
            : current;
        _setState(
          AsyncData(
            settled.copyWith(
              session: durableSession,
              isGenerating: false,
              isGeneratingImage: false,
              isPostGenRunning: false,
              regenTargetId: null,
              continuationTargetId: null,
              error: 'Failed to save the aborted response: $error',
            ),
          ),
        );
      }
    } else if (current != null && current.isSendPending) {
      // The accepted user append may still be in flight. Its owner will publish
      // the durable message when it settles, but must not launch a reply.
      _setState(AsyncData(current.copyWith(isSendPending: false)));
    } else if (current != null && current.isGeneratingImage) {
      _setState(AsyncData(current.copyWith(isGeneratingImage: false)));
    }
  }

  /// Stop pressed while `continueMessage()` was streaming. The partial text
  /// belongs to the message being continued — merge it in place (exactly what
  /// the completed run would have done) instead of appending a separate
  /// assistant bubble, which would contradict what the WebView already shows.
  Future<ChatSession?> _finalizeContinuationAbort(
    ChatState current,
    StreamingState partialStreaming,
    String continuationId,
    CancelToken? stoppedToken,
    bool Function() ownsAbort,
  ) async {
    final messages = current.session?.messages ?? const <ChatMessage>[];
    final idx = messages.indexWhere((m) => m.id == continuationId);
    final partialText = partialStreaming.text.trim();
    final session = current.session;
    if (session == null) return null;
    final settle = stoppedToken == null
        ? null
        : StudioRuntimeDiagnostics.takeContinuationStopEvidence(
            stoppedToken,
            session.id,
          );
    if (partialText.isEmpty || idx < 0) {
      settle?.call(
        partialText.isEmpty
            ? StudioContinuationStop.noUsableText
            : StudioContinuationStop.rejected,
      );
      return _loadSession(session.id);
    }

    final expected = messages[idx];
    final ChatSession? updated;
    try {
      ChatSession? mutate(ChatSession latest) {
        if (!ownsAbort()) return null;
        final latestIdx = latest.messages.indexWhere(
          (m) => m.id == continuationId,
        );
        if (latestIdx < 0 || latestIdx != latest.messages.length - 1) {
          return null;
        }
        final target = latest.messages[latestIdx];
        if (target.content != expected.content ||
            target.swipeId != expected.swipeId ||
            target.agentSwipeId != expected.agentSwipeId) {
          return null;
        }
        final merged = mergeContinuationMessage(
          target,
          ChatMessage(
            id: continuationId,
            role: 'assistant',
            content: partialText,
            reasoning: partialStreaming.reasoning,
          ),
        );
        final updatedMessages = [...latest.messages]..[latestIdx] = merged;
        return latest.copyWith(messages: updatedMessages);
      }

      final guardedMutation = _mutateContinuation;
      updated = guardedMutation == null
          ? await _mutateSession(session.id, mutate)
          : await guardedMutation(session.id, mutate, ownsAbort);
    } catch (_) {
      settle?.call(StudioContinuationStop.failed);
      rethrow;
    }
    settle?.call(
      updated == null
          ? StudioContinuationStop.rejected
          : StudioContinuationStop.committed,
    );
    return updated ?? _loadSession(session.id);
  }

  Future<ChatSession?> _finalizeAbortWithPartial(
    ChatState current,
    StreamingState partialStreaming,
    ChatMessage? restoration,
    CancelToken? stoppedToken,
    bool Function() ownsAbort,
  ) async {
    final session = current.session;
    if (session == null) return null;

    final continuationId = current.continuationTargetId;
    if (continuationId != null) {
      return _finalizeContinuationAbort(
        current,
        partialStreaming,
        continuationId,
        stoppedToken,
        ownsAbort,
      );
    }

    final regenId = current.regenTargetId;

    if (regenId != null && restoration != null) {
      final String partialText = partialStreaming.text;
      if (partialText.isEmpty) return _loadSession(session.id);
      final updatedSession = await _mutateSession(session.id, (latest) {
        final idx = latest.messages.indexWhere((m) => m.id == regenId);
        if (idx < 0) return null;
        final target = latest.messages[idx];
        if (target.content != restoration.content ||
            target.swipeId != restoration.swipeId ||
            target.agentSwipeId != restoration.agentSwipeId) {
          return null;
        }
        final pending = current.messages
            .where((m) => m.id == regenId)
            .firstOrNull;
        final partialMeta = <String, dynamic>{
          'reasoning': partialStreaming.reasoning,
          if (pending != null && pending.guidanceText != null) ...{
            'guidanceText': pending.guidanceText,
            'guidanceType': pending.guidanceType,
          },
        };
        final slot = planFullRegenSlot(target, partialText, partialMeta);
        final partialAgentSwipe = AgentSwipe(
          content: partialText,
          reasoning: partialStreaming.reasoning,
          parentSwipeId: slot.index,
        );
        partialMeta['agentSwipes'] = [partialAgentSwipe.toJson()];
        partialMeta['agentSwipeId'] = 0;
        final updated = target.copyWith(
          content: partialText,
          swipeId: slot.index,
          swipes: slot.swipes,
          swipesMeta: slot.meta,
          reasoning: partialStreaming.reasoning,
          genTime: null,
          tokens: null,
          time: null,
          continuationOffset: null,
          studioOutputs: const [],
          triggeredLorebooks: const [],
          triggeredMemories: const [],
          guidanceText: pending?.guidanceText,
          guidanceType: pending?.guidanceType ?? 'GENERATION',
          isAllReasoning: false,
          agentSwipes: [partialAgentSwipe],
          agentSwipeId: 0,
          isTyping: false,
          // Partial text becomes a fresh (healthy) swipe; with nothing
          // streamed we put the pre-regen variation back untouched — an
          // errored one included, so cancelling a regen over an error does
          // not launder the error away.
          isError: false,
          swipeDirection: 'right',
        );
        final updatedMessages = [...latest.messages];
        updatedMessages[idx] = updated;
        return latest.copyWith(messages: updatedMessages);
      });
      return updatedSession ?? _loadSession(session.id);
    }

    if (restoration != null) {
      final updatedSession = await _mutateSession(session.id, (latest) {
        if (latest.messages.any((message) => message.id == restoration.id)) {
          return latest;
        }
        final expectedTailId = session.messages.isEmpty
            ? null
            : session.messages.last.id;
        final latestTailId = latest.messages.isEmpty
            ? null
            : latest.messages.last.id;
        if (latestTailId != expectedTailId) return null;
        return latest.copyWith(messages: [...latest.messages, restoration]);
      });
      return updatedSession ?? _loadSession(session.id);
    }

    final String partialText = partialStreaming.text;
    final String? partialReasoning = partialStreaming.reasoning;
    final bool hasPartial =
        partialText.isNotEmpty ||
        (partialReasoning != null && partialReasoning.isNotEmpty);

    final currentMessages = session.messages;
    final lastMsg = currentMessages.isNotEmpty ? currentMessages.last : null;
    final bool lastIsEmptyAssistant =
        lastMsg != null &&
        lastMsg.role == 'assistant' &&
        lastMsg.content.isEmpty &&
        (lastMsg.reasoning == null || lastMsg.reasoning!.isEmpty);

    if (hasPartial) {
      final partialMsg = ChatMessage(
        id: generateId(),
        role: 'assistant',
        content: partialText,
        reasoning: partialReasoning,
        isTyping: false,
        timestamp: DateTime.now().millisecondsSinceEpoch,
        swipes: [partialText],
        swipeId: 0,
        swipesMeta: [<String, dynamic>{}],
      );
      final baseMessages = lastIsEmptyAssistant
          ? currentMessages.sublist(0, currentMessages.length - 1)
          : currentMessages;
      final expectedTailId = baseMessages.isEmpty ? null : baseMessages.last.id;
      final updatedSession = await _mutateSession(session.id, (latest) {
        final latestTailId = latest.messages.isEmpty
            ? null
            : latest.messages.last.id;
        if (latestTailId != expectedTailId) return null;
        return latest.copyWith(messages: [...latest.messages, partialMsg]);
      });
      return updatedSession ?? _loadSession(session.id);
    }

    return _loadSession(session.id);
  }
}
