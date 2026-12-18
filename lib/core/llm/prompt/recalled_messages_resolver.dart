import '../game_time.dart';
import '../diagnostics/recorded_recall_fragment_decisions.dart';
import '../memory_temporal_context.dart';
import '../tokenizer.dart';
import 'recalled_message_chunk.dart';

/// Packs original source text before outbound macros/regexes change its spaces.
/// The budget is estimated tokens, not a promise about a provider's tokenizer.
final class RecalledMessagesResolver {
  static const defaultMaxTokens = 5000;
  static const defaultTopK = 8;

  const RecalledMessagesResolver();

  String? resolve({
    required List<RecalledMessageChunk> chunks,
    required Set<String> visibleMessageIds,
    String? fallbackContent,
    bool disableSourceWindowExclusion = false,
    GameTimeState gameTime = const GameTimeState(),
    int maxTokens = defaultMaxTokens,
    int topK = defaultTopK,
  }) => resolveWithDiagnostics(
    chunks: chunks,
    visibleMessageIds: visibleMessageIds,
    fallbackContent: fallbackContent,
    disableSourceWindowExclusion: disableSourceWindowExclusion,
    gameTime: gameTime,
    maxTokens: maxTokens,
    topK: topK,
  ).content;

  RecalledMessagesResolution resolveWithDiagnostics({
    required List<RecalledMessageChunk> chunks,
    required Set<String> visibleMessageIds,
    String? fallbackContent,
    bool disableSourceWindowExclusion = false,
    GameTimeState gameTime = const GameTimeState(),
    int maxTokens = defaultMaxTokens,
    int topK = defaultTopK,
    int Function(String)? tokenCounter,
  }) {
    final countTokens = tokenCounter ?? estimateTokens;
    final counterKind = tokenCounter != null
        ? 'custom'
        : o200kBaseLoaded
        ? 'o200k_base_estimate'
        : 'approx_chars_per_4';
    var visibleRejected = 0;
    var duplicates = 0;
    var tokens = 0;
    final selected = <RecalledMessageChunk>[];
    final fragmentFacts = <int, Map<String, Object?>>{};
    final packedOrdinals = <int>[];
    void decide(int ordinal, String decision, {int? cost}) {
      const ceiling = RecordedRecallFragmentDecisions.maxFragments;
      if (ordinal >= ceiling && (cost == null || selected.length > ceiling)) {
        return;
      }
      final rankingInputPosition = chunks[ordinal].rankingInputPosition;
      fragmentFacts[ordinal] = {
        'candidatePosition': ordinal + 1,
        'packingDecision': decision,
        if (cost != null) ...{
          'packedPosition': selected.length,
          'estimatedBlockUnits': cost,
          RecordedRecallFragmentDecisions.retrievalPositionField:
              ?rankingInputPosition,
        },
      };
    }

    List<int> recordedOrdinals() {
      const ceiling = RecordedRecallFragmentDecisions.maxFragments;
      final retained = packedOrdinals.take(ceiling).toSet();
      for (var i = 0; i < chunks.length && retained.length < ceiling; i++) {
        retained.add(i);
      }
      return retained.toList()..sort();
    }

    String remainingDecision = 'group_limit';
    RecalledMessagesResolution finish(String? content, String reason) =>
        RecalledMessagesResolution(
          content: content,
          fragmentDecisions: {
            'candidateCount': chunks.length,
            'budgetUnits': maxTokens,
            'topK': topK,
            'estimatedBlockUnits': tokens,
            'estimator': counterKind,
            'fragments': [
              for (final ordinal in recordedOrdinals())
                fragmentFacts[ordinal] ??
                    {
                      'candidatePosition': ordinal + 1,
                      'packingDecision': remainingDecision,
                    },
            ],
          },
          diagnostics: {
            'stage': 'prompt_context_packing',
            'budgetBasis': 'source_before_prompt_transforms',
            'tokenCounter': counterKind,
            'budgetTokens': maxTokens,
            'budgetPolicy': 'include_crossing_fragment_then_stop',
            'estimatedTokens': tokens,
            'budgetExceeded': tokens > maxTokens,
            'reason': reason,
            'candidates': chunks.length,
            'visibleRejected': visibleRejected,
            'duplicates': duplicates,
            'selected': [
              for (final chunk in selected)
                {
                  'entryId': chunk.entryId,
                  'chunkIndex': chunk.chunkIndex,
                  'score': chunk.score,
                  'sourceIds': chunk.messageIds,
                  'chars': chunk.text.length,
                },
            ],
          },
        );
    if (maxTokens <= 0 || topK <= 0) {
      remainingDecision = 'invalid_limits';
      return finish(null, 'invalidLimits');
    }
    if (chunks.isEmpty) {
      if (fallbackContent == null || fallbackContent.trim().isEmpty) {
        return finish(null, 'empty');
      }
      final content =
          '${historicalMemoryHeader(gameTime)}\n'
          '${memoryOccurrence(null)}\n$fallbackContent';
      final cost = countTokens(content);
      tokens = cost;
      return finish(content, 'legacyContent');
    }

    // Retain the whole ranked pool until this consumer's history is known.
    // Source-window exclusions must not consume top-K or the token budget.
    final eligible = <({RecalledMessageChunk chunk, int ordinal})>[];
    for (final (ordinal, chunk) in chunks.indexed) {
      if (!disableSourceWindowExclusion &&
          chunk.messageIds.any(visibleMessageIds.contains)) {
        visibleRejected++;
        decide(ordinal, 'already_visible');
        continue;
      }
      if (chunk.text.trim().isNotEmpty) {
        eligible.add((chunk: chunk, ordinal: ordinal));
      } else {
        decide(ordinal, 'empty_text');
      }
    }
    eligible.sort((a, b) {
      final score = (b.chunk.score ?? 0).compareTo(a.chunk.score ?? 0);
      return score != 0 ? score : a.ordinal.compareTo(b.ordinal);
    });
    final groupCounts = <String, int>{};
    final seenTexts = <String>{};
    final processed = <int>{};
    for (var pass = 1; pass <= 2; pass++) {
      for (final item in eligible) {
        if (processed.contains(item.ordinal)) continue;
        final chunk = item.chunk;
        final group = chunk.messageIds.isNotEmpty
            ? chunk.messageIds.join('\u001f')
            : chunk.entryId ?? 'legacy:${item.ordinal}';
        if ((groupCounts[group] ?? 0) >= pass) continue;
        processed.add(item.ordinal);
        final fingerprint = (chunk.rawText ?? chunk.text)
            .replaceAll(RegExp(r'\s+'), ' ')
            .trim();
        if (seenTexts.contains(fingerprint)) {
          duplicates++;
          decide(item.ordinal, 'duplicate_text');
          continue;
        }
        // Count the exact entire source block, including attribution, occurrence
        // headers and wrapper. No truncated evidence and no transformed spaces.
        final proposed = _render([...selected, chunk], gameTime);
        final cost = countTokens(proposed);
        selected.add(chunk);
        packedOrdinals.add(item.ordinal);
        decide(item.ordinal, 'packed', cost: cost);
        seenTexts.add(fingerprint);
        groupCounts[group] = (groupCounts[group] ?? 0) + 1;
        tokens = cost;
        // The last relevant fragment is indivisible evidence. Include it even
        // when it crosses the soft limit; never substitute a cheaper candidate.
        if (tokens >= maxTokens || selected.length >= topK) {
          remainingDecision = tokens >= maxTokens
              ? selected.length >= topK
                    ? 'budget_and_top_k_stopped'
                    : 'budget_stopped'
              : 'top_k_stopped';
          return finish(
            _renderWithPositions(
              selected,
              packedOrdinals,
              fragmentFacts,
              gameTime,
            ),
            'success',
          );
        }
      }
    }
    return finish(
      selected.isEmpty
          ? null
          : _renderWithPositions(
              selected,
              packedOrdinals,
              fragmentFacts,
              gameTime,
            ),
      selected.isNotEmpty ? 'success' : 'empty',
    );
  }

  String _renderWithPositions(
    List<RecalledMessageChunk> chunks,
    List<int> ordinals,
    Map<int, Map<String, Object?>> facts,
    GameTimeState gameTime,
  ) => _render(
    chunks,
    gameTime,
    onFragment: (index, start, end) {
      facts[ordinals[index]]?.addAll({'blockStart': start, 'blockEnd': end});
    },
  );

  String _render(
    List<RecalledMessageChunk> chunks,
    GameTimeState gameTime, {
    void Function(int index, int start, int end)? onFragment,
  }) {
    final block = StringBuffer();
    block.writeln('<recalled_messages>');
    block.writeln(historicalMemoryHeader(gameTime));
    block.writeln(
      'Semantically relevant raw message chunks from earlier in this chat. '
      'Use them as historical source text, preserving speaker perspective.',
    );
    for (final (index, chunk) in chunks.indexed) {
      final text = chunk.text.trim();
      if (text.isEmpty) continue;
      block.writeln('---');
      block.writeln(memoryOccurrence(chunk.ledgerRange));
      final start = block.length;
      block.writeln(text);
      onFragment?.call(index, start, start + text.length);
    }
    block.writeln('</recalled_messages>');
    return block.toString().trim();
  }
}

class RecalledMessagesResolution {
  final String? content;
  final Map<String, dynamic> diagnostics;
  final Map<String, Object?> fragmentDecisions;

  const RecalledMessagesResolution({
    this.content,
    required this.diagnostics,
    this.fragmentDecisions = const {},
  });

  Map<String, dynamic> withCoverage(Map<String, dynamic> coverage) {
    final rawRecall = coverage['rawRecall'];
    return {
      ...coverage,
      'rawRecall': {
        if (rawRecall is Map)
          // The per-candidate facts belong to the recorded request only.
          ...(Map<String, dynamic>.from(rawRecall)
            ..remove('retrievalDecisions')),
        'finalPacking': diagnostics,
      },
    };
  }
}
