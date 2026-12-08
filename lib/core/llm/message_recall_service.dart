import 'dart:async';

import 'package:dio/dio.dart';

import '../db/repositories/embedding_repo.dart';
import '../models/chat_message.dart';
import 'chat_message_embedding_service.dart';
import 'embedding_service.dart';
import 'message_recall_compute.dart';
import 'message_recall_decisions.dart';
import 'message_recall_query.dart';
import 'message_recall_result.dart';
import 'transport/llm_capture_context.dart';

export 'message_recall_result.dart';

typedef IndexedRecallSource = ({ChatMessage message, int position});

/// Returns the anchor's adjacent rows in chronological order, with no omitted
/// role barriers. Null indicates the captured snapshot is no longer current.
typedef IndexedContinuityNeighborReader =
    Future<List<ChatMessage>?> Function(
      String anchorId,
      int position, {
      required bool backwards,
    });

/// Best-effort exact-source recall. Database/network calls stay on the owning
/// isolate; source validation, vector decoding and ranking run in workers.
/// Prompt assembly still packs all ranked candidates after its visible cutoff.
class MessageRecallService {
  final EmbeddingRepo _repo;
  final EmbeddingService _embeddingService;
  final Future<PreparedRecallCandidates> Function(RecallPreparationInput)
  prepare;
  final Future<RankedRecallCandidates> Function(RecallRankingInput) rank;

  static const double defaultSimilarityThreshold = 0.25;

  MessageRecallService(
    this._repo,
    this._embeddingService, {
    this.prepare = prepareRecallInIsolate,
    this.rank = rankRecallInIsolate,
  });

  Future<MessageRecallResult> recall({
    required String sessionId,
    required String currentText,
    required EmbeddingConfig config,
    List<ChatMessage> recentHistory = const [],
    double threshold = defaultSimilarityThreshold,
    Set<String> visibleMessageIds = const {},
    Set<String>? allowedSourceMessageIds,
    Map<String, ChatMessage>? sourceMessages,
    Future<Map<String, ChatMessage>?> Function(Set<String>)? readIndexedSources,
    Future<Map<String, IndexedRecallSource>?> Function(Set<String>)?
    readPositionedIndexedSources,
    IndexedContinuityNeighborReader? readIndexedContinuityNeighbors,
    Future<bool> Function()? indexedSourcesCurrent,
    CancelToken? cancelToken,
    bool Function()? shouldAbort,
    Set<String> participantAliases = const {},
    bool recordRetrievalDecisions = false,
  }) async {
    final query = MessageRecallQuery.build(
      currentText: currentText,
      history: recentHistory,
    );
    final counters = <String, int>{
      'rows': 0,
      'sourceRejected': 0,
      'visibleRejected': 0,
      'hashRejected': 0,
      'unusableVectors': 0,
      'indexErrors': 0,
      'invalidText': 0,
      'candidates': 0,
      'dimensionMismatch': 0,
      'aboveThreshold': 0,
    };
    MessageRecallResult finish(
      MessageRecallReason reason, [
      List<MessageRecallMatch> matches = const [],
      RecallRetrievalDecisions? retrievalDecisions,
    ]) => MessageRecallResult(
      matches: List.unmodifiable(matches),
      reason: reason,
      query: query,
      counters: Map.unmodifiable({...counters, 'ranked': matches.length}),
      retrievalDecisions: retrievalDecisions,
    );
    bool aborted() =>
        cancelToken?.isCancelled == true || shouldAbort?.call() == true;

    try {
      if (aborted()) return finish(MessageRecallReason.cancelled);
      if (config.endpoint.isEmpty) {
        return finish(MessageRecallReason.endpointNotConfigured);
      }
      if (query.isEmpty) return finish(MessageRecallReason.emptyQuery);
      if (!threshold.isFinite) return finish(MessageRecallReason.invalidLimits);
      final rows = await _repo.getBySource('chat_message', sessionId);
      if (aborted()) return finish(MessageRecallReason.cancelled);
      counters['rows'] = rows.length;
      if (rows.isEmpty) return finish(MessageRecallReason.emptyIndex);
      final indexed =
          readIndexedSources != null || readPositionedIndexedSources != null;
      final referencedIds = indexed || sourceMessages == null
          ? null
          : await collectRecallSourceIds(rows);
      if (aborted()) return finish(MessageRecallReason.cancelled);
      final prepared = await prepare(
        RecallPreparationInput(
          rows: rows,
          sources: indexed ? null : sourceMessages,
          allowedIds: allowedSourceMessageIds,
          // A ranged excerpt may attribute to only one message in a group.
          // Do not reject a grouped hint because some other member is visible.
          visibleIds: indexed ? const {} : visibleMessageIds,
          referencedIds: referencedIds,
          requireSourceIds: indexed,
        ),
      );
      if (aborted()) return finish(MessageRecallReason.cancelled);
      counters.addAll(prepared.counters);
      if (prepared.candidates.isEmpty) {
        return finish(MessageRecallReason.noUsableCandidates);
      }

      final queryChunks = await _embeddingService
          .getEmbeddingsWithChunks(
            [query],
            config,
            cancelToken: cancelToken,
            captureContext: LlmCaptureContext(
              stage: 'embedding.recall',
              sessionId: sessionId,
            ),
          )
          .timeout(const Duration(seconds: 30));
      if (aborted()) return finish(MessageRecallReason.cancelled);
      if (queryChunks.isEmpty ||
          queryChunks.any(
            (chunk) =>
                chunk.vector.isEmpty ||
                chunk.vector.any((value) => !value.isFinite),
          )) {
        return finish(MessageRecallReason.embeddingEmpty);
      }
      final queryDim = queryChunks.first.vector.length;
      if (queryChunks.any((chunk) => chunk.vector.length != queryDim)) {
        return finish(MessageRecallReason.dimensionMismatch);
      }
      final lexical = MessageRecallQuery.lexicalContinuityWithEvidence(
        currentText: currentText,
        history: recentHistory,
      );
      var ranked = await rank(
        RecallRankingInput(
          prepared.candidates,
          queryChunks.map((chunk) => chunk.vector).toList(),
          threshold,
          counters,
          queryText: lexical.text,
          participantAliases: participantAliases,
          recordRetrievalDecisions: recordRetrievalDecisions,
        ),
      );
      // Worker completion never owns publication: cancellation/source ownership
      // may change while its synchronous CPU job is executing.
      if (aborted()) return finish(MessageRecallReason.cancelled);
      counters.addAll(ranked.counters);
      counters['lexicalAntecedentAdded'] = lexical.antecedentAdded ? 1 : 0;
      final hasExplicitParticipantAlias = participantAliases.any(
        (alias) => _containsWhole(currentText, alias),
      );
      var continuitySources = sourceMessages;
      final hadIndexedAdmission = indexed && ranked.matches.isNotEmpty;
      if (hadIndexedAdmission) {
        final sourceIds = <String>{};
        final admittedChunks = <String, Set<int>>{};
        for (final hit in ranked.matches) {
          sourceIds.addAll(hit.messageIds);
          (admittedChunks[hit.entryId] ??= {}).add(hit.chunkIndex);
        }
        final Map<String, ChatMessage>? selected;
        final Map<String, int>? positions;
        if (readPositionedIndexedSources != null) {
          final positioned = await readPositionedIndexedSources(sourceIds);
          if (positioned == null || aborted()) {
            return finish(MessageRecallReason.cancelled);
          }
          selected = {
            for (final id in sourceIds)
              if (positioned[id] case final source?) id: source.message,
          };
          positions = {
            for (final id in sourceIds)
              if (positioned[id] case final source?) id: source.position,
          };
        } else {
          selected = await readIndexedSources!(sourceIds);
          positions = null;
        }
        if (selected == null || aborted()) {
          return finish(MessageRecallReason.cancelled);
        }
        // When the compatibility reader also supplies a source snapshot,
        // only accept IDs from that snapshot and keep its absolute ordinals.
        final verificationSources = positions != null || sourceMessages == null
            ? selected
            : {
                for (final id in sourceIds)
                  if (sourceMessages.containsKey(id) &&
                      selected.containsKey(id))
                    id: selected[id]!,
              };
        ranked = await verifyIndexedRecallInIsolate(
          RecallPreparationInput(
            rows: rows
                .where((row) => admittedChunks.containsKey(row.entryId))
                .toList(),
            sources: verificationSources,
            allowedIds: allowedSourceMessageIds,
            visibleIds: visibleMessageIds,
            referencedIds: sourceIds,
            sourceOrder: sourceMessages?.keys,
            sourcePositions: positions,
            admittedChunks: admittedChunks,
          ),
          ranked,
        );
        if (aborted()) return finish(MessageRecallReason.cancelled);
        counters.addAll(ranked.counters);
        if (readIndexedContinuityNeighbors != null && positions != null) {
          final absolutePositions = positions;
          // Use the same earliest attributed source as the legacy scan.
          // Never probe neighbors until the winning anchor's source is proven.
          continuitySources = null;
          final anchor = _continuityAnchor(
            ranked.matches,
            hasExplicitParticipantAlias,
          );
          if (anchor != null) {
            final orderedIds = anchor.messageIds.toList()
              ..sort(
                (a, b) =>
                    absolutePositions[a]!.compareTo(absolutePositions[b]!),
              );
            final id = orderedIds.first;
            final message = verificationSources[id]!;
            if (_eligiblePairMessage(message, allowedSourceMessageIds) &&
                !visibleMessageIds.contains(id)) {
              final backwards = message.role == 'assistant';
              final neighbors = await readIndexedContinuityNeighbors(
                id,
                positions[id]!,
                backwards: backwards,
              );
              if (neighbors == null || aborted()) {
                return finish(MessageRecallReason.cancelled);
              }
              continuitySources = {
                if (!backwards) id: message,
                for (final neighbor in neighbors)
                  if (neighbor.id != id) neighbor.id: neighbor,
                if (backwards) id: message,
              };
            }
          }
        }
      }
      if (indexedSourcesCurrent != null && !await indexedSourcesCurrent()) {
        return finish(MessageRecallReason.cancelled);
      }
      if (aborted()) return finish(MessageRecallReason.cancelled);
      MessageRecallResult finishRanked(
        MessageRecallReason reason, [
        List<MessageRecallMatch> matches = const [],
        int? pairedPosition,
      ]) => finish(
        reason,
        matches,
        RecallRetrievalDecisions.finish(
          consideredCount: prepared.candidates.length,
          admissions: ranked.recordedAdmissions,
          verifiedPositions: ranked.matches
              .map((match) => match.rankingInputPosition)
              .nonNulls,
          finalInputPositions: matches.map(
            (match) => match.rankingInputPosition,
          ),
          pairedPosition: pairedPosition,
        ),
      );
      if (ranked.matches.isNotEmpty) {
        int? pairedPosition;
        final matches = _withContinuityPair(
          ranked.matches,
          continuitySources,
          allowedSourceMessageIds,
          hasExplicitParticipantAlias: hasExplicitParticipantAlias,
          visibleIds: indexed ? visibleMessageIds : const {},
          useExactPairOffsets: indexed,
          onPair: (position) => pairedPosition = position,
        );
        return finishRanked(
          MessageRecallReason.success,
          matches,
          pairedPosition,
        );
      }
      if (hadIndexedAdmission) {
        return finishRanked(MessageRecallReason.noUsableCandidates);
      }
      if (counters['dimensionMismatch'] == prepared.candidates.length) {
        return finishRanked(MessageRecallReason.dimensionMismatch);
      }
      return finishRanked(MessageRecallReason.belowThreshold);
    } on TimeoutException {
      return finish(
        aborted() ? MessageRecallReason.cancelled : MessageRecallReason.timeout,
      );
    } on DioException catch (error) {
      return finish(
        aborted() || error.type == DioExceptionType.cancel
            ? MessageRecallReason.cancelled
            : MessageRecallReason.error,
      );
    } catch (_) {
      // Never retain exception strings containing endpoints or credentials.
      return finish(
        aborted() ? MessageRecallReason.cancelled : MessageRecallReason.error,
      );
    }
  }

  List<MessageRecallMatch> _withContinuityPair(
    List<MessageRecallMatch> matches,
    Map<String, ChatMessage>? sources,
    Set<String>? allowedIds, {
    required bool hasExplicitParticipantAlias,
    Set<String> visibleIds = const {},
    bool useExactPairOffsets = false,
    required void Function(int?) onPair,
  }) {
    final anchor = _continuityAnchor(matches, hasExplicitParticipantAlias);
    if (anchor == null || sources == null || sources.isEmpty) {
      return matches;
    }
    final ordered = sources.values.toList(growable: false);
    final anchorIndex = ordered.indexWhere(
      (message) => anchor.messageIds.contains(message.id),
    );
    if (anchorIndex < 0) return matches;
    final anchorMessage = ordered[anchorIndex];
    ChatMessage? user;
    ChatMessage? assistant;
    if (anchorMessage.role == 'user') {
      user = anchorMessage;
      for (var i = anchorIndex + 1; i < ordered.length; i++) {
        if (ordered[i].role == 'user') break;
        if (_eligiblePairMessage(ordered[i], allowedIds) &&
            ordered[i].role == 'assistant') {
          assistant = ordered[i];
          break;
        }
      }
    } else if (anchorMessage.role == 'assistant') {
      assistant = anchorMessage;
      for (var i = anchorIndex - 1; i >= 0; i--) {
        if (ordered[i].role == 'assistant') break;
        if (_eligiblePairMessage(ordered[i], allowedIds) &&
            ordered[i].role == 'user') {
          user = ordered[i];
          break;
        }
      }
    }
    if (user == null || assistant == null) return matches;
    if (!_eligiblePairMessage(user, allowedIds) ||
        !_eligiblePairMessage(assistant, allowedIds) ||
        visibleIds.contains(user.id) ||
        visibleIds.contains(assistant.id)) {
      return matches;
    }
    final pair = [user, assistant];
    final raw = ChatMessageEmbeddingService.formatChunk(pair);
    final userOffset = useExactPairOffsets
        ? user.role.length + 2
        : raw.indexOf(user.content);
    final assistantOffset = useExactPairOffsets
        ? userOffset + user.content.length + 2 + assistant.role.length + 2
        : raw.indexOf(assistant.content);
    final spans = <MessageRecallSourceSpan>[
      MessageRecallSourceSpan(
        messageId: user.id,
        role: user.role,
        sourceStart: 0,
        sourceEnd: user.content.length,
        excerptStart: userOffset,
        excerptEnd: userOffset + user.content.length,
      ),
      MessageRecallSourceSpan(
        messageId: assistant.id,
        role: assistant.role,
        sourceStart: 0,
        sourceEnd: assistant.content.length,
        excerptStart: assistantOffset,
        excerptEnd: assistantOffset + assistant.content.length,
      ),
    ];
    final pairMatch = MessageRecallMatch(
      entryId: '${anchor.entryId}:continuity-pair',
      chunkIndex: anchor.chunkIndex,
      text:
          '[Verified raw source pair: user message=${user.id}; '
          'assistant message=${assistant.id}]\n$raw',
      rawText: raw,
      score: anchor.score + 1,
      continuityScore: anchor.continuityScore,
      messageIds: [user.id, assistant.id],
      sourceSpans: spans,
      rankingInputPosition: anchor.rankingInputPosition,
    );
    onPair(anchor.rankingInputPosition);
    return [
      pairMatch,
      ...matches.where(
        (match) => !match.messageIds.any(pairMatch.messageIds.contains),
      ),
    ];
  }

  MessageRecallMatch? _continuityAnchor(
    List<MessageRecallMatch> matches,
    bool hasExplicitParticipantAlias,
  ) {
    if (!hasExplicitParticipantAlias) return null;
    for (final match in matches) {
      if (match.continuityScore >= 0.45) {
        return match.messageIds.isEmpty ? null : match;
      }
    }
    return null;
  }

  bool _eligiblePairMessage(ChatMessage message, Set<String>? allowedIds) =>
      !message.isHidden &&
      !message.isTyping &&
      !message.isError &&
      message.content.trim().isNotEmpty &&
      (message.role == 'user' || message.role == 'assistant') &&
      (allowedIds == null || allowedIds.contains(message.id));

  bool _containsWhole(String text, String value) {
    final alias = value.trim();
    if (alias.isEmpty) return false;
    return RegExp(
      '(^|[^\\p{L}\\p{N}_])${RegExp.escape(alias)}([^\\p{L}\\p{N}_]|\$)',
      caseSensitive: false,
      unicode: true,
    ).hasMatch(text);
  }
}
