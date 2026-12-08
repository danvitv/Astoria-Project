import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:math' as math;

import '../db/app_db.dart';
import '../db/repositories/embedding_repo.dart';
import '../models/chat_message.dart';
import '../utils/cast_helpers.dart';
import 'chat_message_embedding_service.dart';
import 'message_recall_decisions.dart';
import 'message_recall_result.dart';
import 'message_recall_selection.dart';

/// Immutable selected-source snapshot, deliberately excluding swipe variants,
/// Studio outputs, attachments and diagnostic graphs from the worker boundary.
class RecallPreparationInput {
  final List<EmbeddingRow> rows;
  final Map<String, ChatMessage>? sources;
  final Map<String, int> sourceOrdinals;
  final Set<String>? allowedIds;
  final Set<String> visibleIds;
  final bool requireSourceIds;
  final Map<String, Set<int>>? admittedChunks;

  factory RecallPreparationInput({
    required List<EmbeddingRow> rows,
    Map<String, ChatMessage>? sources,
    Set<String>? allowedIds,
    Set<String> visibleIds = const {},
    Set<String>? referencedIds,
    Iterable<String>? sourceOrder,
    Map<String, int>? sourcePositions,
    bool requireSourceIds = false,
    Map<String, Set<int>>? admittedChunks,
  }) {
    final selected = <String, ChatMessage>{};
    final ordinals = <String, int>{};
    if (sources != null) {
      final referenced =
          referencedIds ??
          _referencedSourceIds(rows.map((row) => row.retrievalHintsJson));
      for (final (ordinal, entry) in sources.entries.indexed) {
        if (!referenced.contains(entry.key)) continue;
        final message = entry.value;
        selected[entry.key] = ChatMessage(
          id: message.id,
          role: message.role,
          content: message.content,
          isHidden: message.isHidden,
          isTyping: message.isTyping,
          isError: message.isError,
        );
        if (sourcePositions != null) {
          final position = sourcePositions[entry.key];
          if (position != null) ordinals[entry.key] = position;
        } else if (sourceOrder == null) {
          ordinals[entry.key] = ordinal;
        }
      }
      if (sourcePositions == null && sourceOrder != null) {
        for (final (ordinal, id) in sourceOrder.indexed) {
          if (selected.containsKey(id)) ordinals[id] = ordinal;
        }
      }
    }
    return RecallPreparationInput._(
      rows,
      sources == null ? null : Map.unmodifiable(selected),
      Map.unmodifiable(ordinals),
      allowedIds == null ? null : Set.unmodifiable(allowedIds),
      Set.unmodifiable(visibleIds),
      requireSourceIds,
      admittedChunks,
    );
  }

  RecallPreparationInput._(
    this.rows,
    this.sources,
    this.sourceOrdinals,
    this.allowedIds,
    this.visibleIds,
    this.requireSourceIds,
    this.admittedChunks,
  );
}

Future<Set<String>> collectRecallSourceIds(List<EmbeddingRow> rows) {
  // Only metadata crosses this worker boundary, not vectors or chat rows.
  final hints = rows.map((row) => row.retrievalHintsJson).nonNulls.toList();
  return Isolate.run(() => _referencedSourceIds(hints));
}

Set<String> _referencedSourceIds(Iterable<String?> hints) {
  final ids = <String>{};
  for (final hint in hints.nonNulls) {
    try {
      final decoded = jsonDecode(hint);
      if (decoded is Map && decoded['messageIds'] is List) {
        final group = decoded['messageIds'] as List;
        ids.addAll(group.whereType<String>());
      }
    } on FormatException {
      // The preparation worker remains responsible for rejecting bad metadata.
    }
  }
  return ids;
}

class PreparedRecallCandidates {
  final List<MessageRecallCandidate> candidates;
  final Map<String, int> counters;

  const PreparedRecallCandidates(this.candidates, this.counters);
}

Future<PreparedRecallCandidates> prepareRecallInIsolate(
  RecallPreparationInput input,
) => Isolate.run(() => prepareRecallCandidates(input));

/// Source proofs remain identical to the caller-isolate path. The expensive
/// JSON/vector decoding, hashing and attribution now run off the UI isolate.
PreparedRecallCandidates prepareRecallCandidates(RecallPreparationInput input) {
  final counters = <String, int>{
    'rows': input.rows.length,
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
  final candidates = <MessageRecallCandidate>[];
  for (final row in input.rows) {
    if (row.errorJson != null) {
      counters['indexErrors'] = counters['indexErrors']! + 1;
    }
    final metadata = EmbeddingRepo.decodeRowMetadata(row);
    final rawIds = metadata?['messageIds'];
    final sourceIds = rawIds is List
        ? rawIds.whereType<String>().toList(growable: false)
        : const <String>[];
    if ((rawIds is List &&
            (sourceIds.length != rawIds.length ||
                sourceIds.any((id) => id.isEmpty) ||
                sourceIds.toSet().length != sourceIds.length)) ||
        (input.requireSourceIds && sourceIds.isEmpty) ||
        (input.allowedIds != null &&
            (sourceIds.isEmpty ||
                !sourceIds.every(input.allowedIds!.contains)))) {
      counters['sourceRejected'] = counters['sourceRejected']! + 1;
      continue;
    }
    String? groupedText;
    var sources = const <ChatMessage>[];
    if (input.sources != null) {
      final found = sourceIds.map((id) => input.sources![id]).toList();
      if (found.isEmpty ||
          found.any(
            (m) =>
                m == null ||
                m.isHidden ||
                m.isTyping ||
                m.isError ||
                (m.role != 'user' && m.role != 'assistant'),
          ) ||
          found.asMap().entries.any((e) => e.value!.id != sourceIds[e.key])) {
        counters['sourceRejected'] = counters['sourceRejected']! + 1;
        continue;
      }
      sources = found.cast<ChatMessage>();
      groupedText = ChatMessageEmbeddingService.formatChunk(sources);
      if (computeHash(groupedText) != row.textHash) {
        counters['hashRejected'] = counters['hashRejected']! + 1;
        continue;
      }
    }
    final admitted = input.admittedChunks?[row.entryId];
    List<List<double>>? vectors;
    if (input.admittedChunks == null) {
      vectors = EmbeddingRepo.decodeRowVectors(row);
      if (row.vectorsBlob == null ||
          row.vectorsBlob!.isEmpty ||
          vectors == null ||
          vectors.isEmpty ||
          vectors.any((v) => v.isEmpty || v.any((n) => !n.isFinite))) {
        counters['unusableVectors'] = counters['unusableVectors']! + 1;
        continue;
      }
    } else if (admitted == null || admitted.isEmpty) {
      continue;
    }
    final texts = <int, String>{};
    final ranges = <int, ({Object? start, Object? end})>{};
    final duplicates = <int>{};
    final chunks = metadata?['chunks'];
    if (chunks is List) {
      for (final chunk in chunks) {
        if (chunk is! Map) continue;
        final index = chunk['index'];
        final text = chunk['text'];
        if (index is! int || text is! String) continue;
        if (texts.containsKey(index)) duplicates.add(index);
        texts[index] = text;
        if (chunk.containsKey('groupStart') || chunk.containsKey('groupEnd')) {
          ranges[index] = (start: chunk['groupStart'], end: chunk['groupEnd']);
        }
      }
    }
    for (final index in admitted ?? Iterable<int>.generate(vectors!.length)) {
      final text = texts[index];
      if (duplicates.contains(index) ||
          text == null ||
          text.trim().isEmpty ||
          (groupedText != null && !groupedText.contains(text))) {
        counters['invalidText'] = counters['invalidText']! + 1;
        continue;
      }
      var ids = sourceIds;
      var spans = const <MessageRecallSourceSpan>[];
      final range = ranges[index];
      if (range != null && groupedText != null) {
        final start = range.start;
        final end = range.end;
        if (start is! int ||
            end is! int ||
            start < 0 ||
            end > groupedText.length ||
            end != start + text.length ||
            groupedText.substring(start, end) != text) {
          counters['invalidText'] = counters['invalidText']! + 1;
          continue;
        }
        spans = MessageRecallSelection.recoverSources(
          groupedText,
          text,
          sources,
          groupStart: start,
        );
        if (spans.length != 1) {
          counters['invalidText'] = counters['invalidText']! + 1;
          continue;
        }
        final span = spans.single;
        final source = sources.singleWhere((m) => m.id == span.messageId);
        final contentStart = start + span.excerptStart - span.sourceStart;
        if (start < contentStart - source.role.length - 2 ||
            end > contentStart + source.content.length) {
          counters['invalidText'] = counters['invalidText']! + 1;
          continue;
        }
        ids = [span.messageId];
      } else if (groupedText != null) {
        spans = MessageRecallSelection.recoverSources(
          groupedText,
          text,
          sources,
        );
      }
      if (ids.any(input.visibleIds.contains)) {
        counters['visibleRejected'] = counters['visibleRejected']! + 1;
        continue;
      }
      candidates.add(
        MessageRecallCandidate(
          entryId: row.entryId,
          chunkIndex: index,
          text: text,
          // Keep worker-to-caller-to-worker transfer contiguous, rather than
          // synchronously copying hundreds of thousands of boxed doubles on UI.
          // During indexed proof, the earlier ranking already consumed these
          // vectors, so no second decoding or vector copy is needed.
          vector: vectors == null
              ? const []
              : Float64List.fromList(vectors[index]).asUnmodifiableView(),
          messageIds: ids,
          sourceSpans: spans,
          sourceOrdinal: ids
              .map((id) => input.sourceOrdinals[id] ?? -1)
              .fold(-1, math.max),
        ),
      );
    }
  }
  counters['candidates'] = candidates.length;
  return PreparedRecallCandidates(
    List.unmodifiable(candidates),
    Map.unmodifiable(counters),
  );
}

/// Proves the admitted subset against selected SQLite source bodies. All other
/// rows have already been scored and cannot produce matches, regardless of
/// their source proof. Recency is applied using verified (not grouped hint)
/// attribution and absolute transcript positions, never fetched-list indices.
Future<RankedRecallCandidates> verifyIndexedRecallInIsolate(
  RecallPreparationInput input,
  RankedRecallCandidates admitted,
) => Isolate.run(() {
  final verified = prepareRecallCandidates(input);
  final counters = Map<String, int>.of(admitted.counters);
  for (final key in [
    'sourceRejected',
    'hashRejected',
    'invalidText',
    'visibleRejected',
  ]) {
    counters[key] = counters[key]! + verified.counters[key]!;
  }
  final matches = MessageRecallSelection.finalizeVerified(
    admitted.matches,
    verified.candidates,
  );
  counters['aboveThreshold'] = matches.length;
  return RankedRecallCandidates(
    matches,
    counters,
    recordedAdmissions: admitted.recordedAdmissions,
  );
});

class RecallRankingInput {
  final List<MessageRecallCandidate> candidates;
  final List<List<double>> queryVectors;
  final double threshold;
  final Map<String, int> counters;
  final String queryText;
  final Set<String> participantAliases;
  final bool recordRetrievalDecisions;
  const RecallRankingInput(
    this.candidates,
    this.queryVectors,
    this.threshold,
    this.counters, {
    this.queryText = '',
    this.participantAliases = const {},
    this.recordRetrievalDecisions = false,
  });
}

class RankedRecallCandidates {
  final List<MessageRecallMatch> matches;
  final Map<String, int> counters;
  final List<RecallRetrievalDecision> recordedAdmissions;
  const RankedRecallCandidates(
    this.matches,
    this.counters, {
    this.recordedAdmissions = const [],
  });
}

Future<RankedRecallCandidates> rankRecallInIsolate(RecallRankingInput input) =>
    Isolate.run(() => rankRecallCandidates(input));

RankedRecallCandidates rankRecallCandidates(RecallRankingInput input) {
  final counters = Map<String, int>.of(input.counters);
  final recordedAdmissions = input.recordRetrievalDecisions
      ? <RecallRetrievalDecision>[]
      : null;
  final matches = MessageRecallSelection.rank(
    candidates: input.candidates,
    queryVectors: input.queryVectors,
    threshold: input.threshold,
    counters: counters,
    queryText: input.queryText,
    participantAliases: input.participantAliases,
    recordedAdmissions: recordedAdmissions,
  );
  return RankedRecallCandidates(
    matches,
    counters,
    recordedAdmissions: recordedAdmissions ?? const [],
  );
}
