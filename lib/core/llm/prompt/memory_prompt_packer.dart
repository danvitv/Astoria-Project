import '../game_time.dart';
import '../memory_excerpt_selector.dart';
import '../memory_formatting.dart';
import '../memory_selector.dart';
import '../memory_theme.dart';
import '../tokenizer.dart';

final class ResolvedMemoryContent {
  final String hardBlockContent;
  final String macroContent;

  const ResolvedMemoryContent({
    required this.hardBlockContent,
    required this.macroContent,
  });
}

/// Packs bodies with room for their actual, expanded prompt envelopes.
/// The final guard also covers legacy first-entry fallbacks in the selector.
final class MemoryPromptPacker {
  const MemoryPromptPacker();

  MemoryExcerptSelection pack({
    required MemorySelection selection,
    required bool excerptingEnabled,
    required String packingMode,
    required int excerptTokensPerChunk,
    required int excerptChunksPerEntry,
    required int chunkFirstTopEntries,
    required int chunkFirstTopChunks,
    GameTimeState gameTime = const GameTimeState(),
    String? summaryExcerpt,
    String? linksVisibleText,
    Iterable<String> additionalLayers = const [],
  }) {
    final links =
        selection.selectionMode != 'legacy' &&
        (linksVisibleText != null ||
            selection.eventAnnotationsByEntryId.isNotEmpty);
    final visible = linksVisibleText == null
        ? const <String>{}
        : MemoryTheme.terms(linksVisibleText);
    final scores = {
      for (final score in selection.allScores) score.entry.id: score.score,
    };
    final budget = selection.budgetTokens;
    if (budget != null && budget <= 0) {
      return MemoryExcerptSelection(
        items: const [],
        totalTokens: 0,
        budgetRemoved: Set.unmodifiable(selection.entries.map((e) => e.id)),
        budgetTrimmed: selection.budgetTrimmed || selection.entries.isNotEmpty,
      );
    }

    MemoryExcerptSelection select(MemorySelection input) {
      final selected = !excerptingEnabled && packingMode != 'chunk_first'
          ? MemoryExcerptSelector.fullEntries(input)
          : MemoryExcerptSelector.select(
              input,
              packingMode: packingMode,
              maxExcerptTokensPerEntry: excerptTokensPerChunk,
              maxExcerptChunksPerEntry: excerptChunksPerEntry,
              chunkFirstTopEntries: chunkFirstTopEntries,
              chunkFirstTopChunks: chunkFirstTopChunks,
            );
      final items = <MemoryInjectionItem>[];
      final bundledEntryIds = <String>{};
      for (final item in selected.items) {
        final annotations = input.eventAnnotationsByEntryId[item.entry.id];
        if (annotations == null || annotations.isEmpty) {
          items.add(item);
          continue;
        }
        if (!bundledEntryIds.add(item.entry.id)) continue;
        final text = item.entry.content.trim();
        if (text.isEmpty) continue;
        items.add(
          MemoryInjectionItem(
            entry: item.entry,
            excerpt: false,
            text: text,
            tokenCost: estimateTokens(text),
            originalTokenCost: estimateTokens(item.entry.content),
            reason: 'event_bundle',
            eventAnnotations: List<MemoryEventPromptAnnotation>.unmodifiable(
              annotations,
            ),
          ),
        );
      }
      final limited = links ? _limitRepeats(items, visible, scores) : 0;
      return MemoryExcerptSelection(
        items: List.unmodifiable(items),
        themeRepeatsLimited: limited,
        totalTokens: selected.totalTokens,
        budgetTrimmed: selected.budgetTrimmed,
      );
    }

    int cost(List<MemoryInjectionItem> items) => items.isEmpty
        ? 0
        : estimateTokens(
            format(
              items,
              gameTime: gameTime,
              summaryExcerpt: summaryExcerpt,
            ).hardBlockContent,
          );

    var packed = select(selection);
    var bodyBudget = budget ?? 0;
    var trimmed = packed.budgetTrimmed;
    if (budget != null && budget > 0) {
      // Repack excerpts using measured overhead, not a fixed per-entry guess.
      for (var attempt = 0; attempt < 4; attempt++) {
        final excess = cost(packed.items) - budget;
        if (excess <= 0) break;
        trimmed = true;
        bodyBudget -= excess;
        if (bodyBudget <= 0 ||
            (!excerptingEnabled && packingMode != 'chunk_first') ||
            packingMode == 'full') {
          break;
        }
        packed = select(
          MemorySelection(
            selectionMode: selection.selectionMode,
            entries: selection.entries,
            allScores: selection.allScores,
            totalTokens: selection.totalTokens,
            budgetTokens: bodyBudget,
            entryCap: selection.entryCap,
            budgetTrimmed: true,
            excludedBySourceWindow: selection.excludedBySourceWindow,
            eventAnnotationsByEntryId: selection.eventAnnotationsByEntryId,
          ),
        );
      }
    }
    final items = packed.items
        .where((item) => item.text.trim().isNotEmpty)
        .toList();
    final removed = <String>{};
    while (budget != null && budget > 0 && cost(items) > budget) {
      var weakest = items.length - 1;
      for (var i = items.length - 2; i >= 0; i--) {
        if ((scores[items[i].entry.id] ?? 0) <
            (scores[items[weakest].entry.id] ?? 0)) {
          weakest = i;
        }
      }
      removed.add(items.removeAt(weakest).entry.id);
      trimmed = true;
    }
    return MemoryExcerptSelection(
      items: items,
      totalTokens: cost(items),
      budgetRemoved: Set.unmodifiable(removed),
      budgetTrimmed: trimmed || packed.budgetTrimmed,
      themeRepeatsLimited: packed.themeRepeatsLimited,
      saturationByTerm: links
          ? MemoryTheme.saturation([
              ?linksVisibleText,
              ...additionalLayers,
              if (items.isNotEmpty && summaryExcerpt != null) summaryExcerpt,
              for (final item in items) _layer(item),
            ])
          : const {},
    );
  }

  static String _layer(MemoryInjectionItem item) => [
    item.entry.title,
    item.text,
    for (final event in item.eventAnnotations) event.description,
  ].join('\n');

  // Two memory slots per cluster, one if history already covers it. Choose
  // by obligation and score but preserve the packer's chronological order.
  static int _limitRepeats(
    List<MemoryInjectionItem> items,
    Set<String> visible,
    Map<String, double> scores,
  ) {
    bool open(MemoryInjectionItem item) => item.eventAnnotations.any(
      (e) =>
          (e.kind == 'promise' || e.kind == 'agreement') &&
          (e.state == 'open' || e.state == 'continuing'),
    );
    final ranked = [...items]
      ..sort((a, b) {
        if (open(a) != open(b)) return open(a) ? -1 : 1;
        final byScore = (scores[b.entry.id] ?? 0.0).compareTo(
          scores[a.entry.id] ?? 0.0,
        );
        return byScore != 0 ? byScore : a.entry.id.compareTo(b.entry.id);
      });
    final kept = <Set<String>>[];
    final deferred = <MemoryInjectionItem>{};
    for (final item in ranked) {
      final terms = MemoryTheme.terms(_layer(item));
      final limit = MemoryTheme.repeats(terms, visible) ? 1 : 2;
      final repeats = kept.where((prior) => MemoryTheme.repeats(terms, prior));
      if (repeats.take(limit).length == limit) {
        deferred.add(item);
      } else {
        kept.add(terms);
      }
    }
    items.removeWhere(deferred.contains);
    return deferred.length;
  }

  ResolvedMemoryContent format(
    List<MemoryInjectionItem> items, {
    Set<(String, int, int, String)> covered = const {},
    GameTimeState gameTime = const GameTimeState(),
    String? summaryExcerpt,
  }) {
    String memory(bool header) => gameTime.expandMacros(
      formatMemoryItems(
        items,
        includeContextHeader: header,
        covered: covered,
        gameTime: gameTime,
      ),
    );
    return ResolvedMemoryContent(
      hardBlockContent: [
        if (summaryExcerpt?.trim().isNotEmpty == true)
          gameTime.expandMacros('Summary excerpt:\n$summaryExcerpt'),
        memory(true),
      ].join('\n\n'),
      macroContent: memory(false),
    );
  }
}
