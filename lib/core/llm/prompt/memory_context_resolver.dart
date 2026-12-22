import '../../models/chat_message.dart';
import '../../models/character_knowledge_fact.dart';
import 'effective_canon_prompt_formatter.dart';
import 'effective_canon_token_packer.dart';
import '../game_time.dart';
import '../memory_excerpt_selector.dart';
import '../memory_selector.dart';
import 'memory_prompt_packer.dart';

export 'memory_prompt_packer.dart' show ResolvedMemoryContent;

final class MemoryContextResolution {
  final MemorySelection selection;
  final MemoryExcerptSelection excerptSelection;
  final ResolvedMemoryContent? content;
  final List<TriggeredEntry> triggeredEntries;

  const MemoryContextResolution({
    required this.selection,
    required this.excerptSelection,
    required this.content,
    required this.triggeredEntries,
  });
}

final class MemoryContextResolver {
  const MemoryContextResolver();

  MemoryContextResolution resolve({
    required MemorySelection selection,
    required Set<String> visibleMessageIds,
    required bool disableSourceWindowExclusion,
    required bool excerptingEnabled,
    required String packingMode,
    required int excerptTokensPerChunk,
    required int excerptChunksPerEntry,
    required int chunkFirstTopEntries,
    required int chunkFirstTopChunks,
    String? summaryExcerpt,
    EffectiveCanonPromptProjection? canon,
    EffectiveCanonPackingDiagnostics? packing,
    GameTimeState gameTime = const GameTimeState(),
  }) {
    final sourceWindowFiltered = _refilterSelection(
      selection,
      visibleMessageIds: visibleMessageIds,
      chunkBudgeting: packingMode == 'chunk_first',
      disableSourceWindowExclusion: disableSourceWindowExclusion,
    );
    final refiltered = sourceWindowFiltered.withEventAnnotations(
      selection.eventAnnotationsByEntryId,
    );
    const packer = MemoryPromptPacker();
    // Only selected, affirmative claims can cover a verbatim historical
    // body. Deferred items and hearsay must never consume its evidence.
    final covered = <(String, int, int, String)>{};
    if (canon != null &&
        packing != null &&
        (selection.linksVisibleText != null ||
            selection.eventAnnotationsByEntryId.isNotEmpty)) {
      for (final f in packing.selectedFacts(canon)) {
        if (f.epistemicState != CharacterKnowledgeEpistemicState.confirmed &&
            f.epistemicState != CharacterKnowledgeEpistemicState.observed) {
          continue;
        }
        covered.add((
          f.sourceMessageId,
          f.sourceSwipeId,
          f.sourceAgentSwipeId,
          f.object.trim(),
        ));
      }
    }
    final excerpted = packer.pack(
      selection: refiltered,
      linksVisibleText: selection.linksVisibleText,
      excerptingEnabled: excerptingEnabled,
      packingMode: packingMode,
      excerptTokensPerChunk: excerptTokensPerChunk,
      excerptChunksPerEntry: excerptChunksPerEntry,
      chunkFirstTopEntries: chunkFirstTopEntries,
      chunkFirstTopChunks: chunkFirstTopChunks,
      gameTime: gameTime,
      summaryExcerpt: summaryExcerpt,
    );
    final content = excerpted.items.isEmpty
        ? null
        : packer.format(
            excerpted.items,
            covered: covered,
            summaryExcerpt: summaryExcerpt,
            gameTime: gameTime,
          );
    return MemoryContextResolution(
      selection: refiltered,
      excerptSelection: excerpted,
      content: content,
      triggeredEntries: excerpted.entries
          .map(
            (entry) => TriggeredEntry(
              id: entry.id,
              name: entry.title.isNotEmpty ? entry.title : entry.id,
              source: 'memory',
            ),
          )
          .toList(growable: false),
    );
  }

  MemorySelection _refilterSelection(
    MemorySelection previous, {
    required Set<String> visibleMessageIds,
    required bool chunkBudgeting,
    required bool disableSourceWindowExclusion,
  }) {
    if (previous.selectionMode == 'legacy' || visibleMessageIds.isEmpty) {
      return previous;
    }
    final needsRefilter = previous.allScores.any(
      (score) =>
          !score.excludedBySourceWindow &&
          score.entry.messageIds.isNotEmpty &&
          score.entry.messageIds.any(visibleMessageIds.contains),
    );
    if (!needsRefilter) return previous;
    return MemorySelector.select(
      MemorySelectionInput(
        selectionMode: previous.selectionMode,
        linksVisibleText: previous.linksVisibleText,
        entries: previous.allScores.map((score) => score.entry).toList(),
        keywordMatchedTerms: {
          for (final score in previous.allScores)
            if (score.matchedKeys.isNotEmpty) score.entry.id: score.matchedKeys,
        },
        visibleMessageIds: visibleMessageIds,
        maxInjectionTokens: previous.budgetTokens,
        maxInjectedEntries: previous.entryCap > 0
            ? previous.entryCap
            : previous.entries.length,
        sourceWindowExclusion: !disableSourceWindowExclusion,
        diversityAware: false,
        chunkBudgeting: chunkBudgeting,
      ),
    );
  }
}
