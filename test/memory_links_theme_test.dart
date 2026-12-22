import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/memory_selector.dart';
import 'package:glaze_flutter/core/llm/prompt_worker_codec.dart';
import 'package:glaze_flutter/core/llm/prompt/memory_context_resolver.dart';
import 'package:glaze_flutter/core/llm/prompt/memory_prompt_packer.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';

const _entries = [
  MemoryEntry(id: 'a', content: 'морс драники'),
  MemoryEntry(id: 'b', content: 'морс драники'),
  MemoryEntry(id: 'c', content: 'школа экзамен'),
  MemoryEntry(id: 'd', content: 'морс драники'),
];

void main() {
  test('worker retains ranking evidence and reads older candidates', () {
    final wire = serializeMemorySelection(
      MemorySelection(
        entries: [_entries.first],
        allScores: [
          MemoryCandidateScore(
            entry: _entries.first,
            score: 4,
            isCore: true,
            salienceScore: 0.7,
            emotionalScore: 0.3,
            entityScore: 1,
            emotionalTags: const ['joy'],
            narrativeFlags: const ['promise'],
          ),
        ],
      ),
    );
    final candidate = deserializeMemorySelection(wire)!.allScores.single;
    expect(candidate.isCore, isTrue);
    expect(candidate.salienceScore, 0.7);
    expect(candidate.emotionalScore, 0.3);
    expect(candidate.entityScore, 1);
    expect(candidate.emotionalTags, ['joy']);
    expect(candidate.narrativeFlags, ['promise']);
    final old = deserializeMemoryScore({'entry': {'id': 'old'}, 'score': 2});
    expect(old.isCore, isFalse);
    expect(old.narrativeFlags, isEmpty);
    expect(old.score, 2);
  });

  test('resolved prompt counts summary once and prioritizes distinct themes', () {
    final result = const MemoryContextResolver().resolve(
      selection: const MemorySelection(
        entries: _entries,
        linksVisibleText: 'морс драники',
      ),
      visibleMessageIds: const {},
      disableSourceWindowExclusion: false,
      excerptingEnabled: false,
      packingMode: 'full',
      excerptTokensPerChunk: 100,
      excerptChunksPerEntry: 1,
      chunkFirstTopEntries: 2,
      chunkFirstTopChunks: 1,
      summaryExcerpt: 'морс корабль корабль',
    );
    expect(result.triggeredEntries, hasLength(2));
    expect(result.content!.hardBlockContent, contains('школа экзамен'));
    expect(result.excerptSelection.saturationByTerm['морс'], 3);
    expect(result.excerptSelection.saturationByTerm.containsKey('корабль'), isFalse);
  });

  for (final chunks in [false, true]) {
    test('diversifies before the entry or chunk floor (chunks=$chunks)', () {
      final result = MemorySelector.select(
        MemorySelectionInput(
          entries: _entries,
          maxInjectedEntries: 2,
          linksVisibleText: '',
          chunkBudgeting: chunks,
        ),
      );
      expect(result.entries.take(2).map((e) => e.id), ['a', 'c']);
      expect(result.allScores.first.diversityPenalty, 0);
      expect(result.allScores[2].diversityPenalty, greaterThan(0));
    });
  }

  test('history demotes a theme but only full provenance excludes', () {
    final result = MemorySelector.select(
      const MemorySelectionInput(
        entries: [
          ..._entries,
          MemoryEntry(id: 'seen', content: 'морс', messageIds: ['1']),
          MemoryEntry(id: 'partial', content: 'морс', messageIds: ['1', '2']),
        ],
        visibleMessageIds: {'1'},
        linksVisibleText: 'Морсом',
      ),
    );
    expect(result.entries.first.id, 'c');
    expect(result.entries.map((e) => e.id), contains('partial'));
    expect(result.excludedBySourceWindow, 1);
    expect(result.allScores.last.entry.id, 'seen');
  });

  test('without history two slots remain; ordinary memory is unchanged', () {
    List<String> packedIds(String? visible) => const MemoryPromptPacker()
        .pack(
          selection: const MemorySelection(entries: _entries),
          linksVisibleText: visible,
          excerptingEnabled: false,
          packingMode: 'full',
          excerptTokensPerChunk: 100,
          excerptChunksPerEntry: 1,
          chunkFirstTopEntries: 2,
          chunkFirstTopChunks: 1,
        )
        .entries
        .map((e) => e.id)
        .toList();
    expect(packedIds(''), unorderedEquals(['a', 'b', 'c']));
    expect(packedIds(null), unorderedEquals(['a', 'b', 'c', 'd']));
  });

  test('visible repeat slot keeps promise and counts only packed layers', () {
    final packed = const MemoryPromptPacker().pack(
      selection: const MemorySelection(
        entries: _entries,
        eventAnnotationsByEntryId: {
          'd': [
            MemoryEventPromptAnnotation(
              eventId: 'e',
              kind: 'promise',
              description: 'морс морс',
              state: 'continuing',
              relation: 'source',
            ),
          ],
        },
      ),
      linksVisibleText: 'МОРС драники морс',
      additionalLayers: const ['морс морс'],
      summaryExcerpt: 'морс',
      excerptingEnabled: false,
      packingMode: 'full',
      excerptTokensPerChunk: 100,
      excerptChunksPerEntry: 1,
      chunkFirstTopEntries: 2,
      chunkFirstTopChunks: 1,
    );
    expect(packed.entries.map((e) => e.id), unorderedEquals(['c', 'd']));
    expect(packed.themeRepeatsLimited, 2);
    expect(packed.budgetTrimmed, isFalse);
    expect(packed.saturationByTerm['морс'], 4);
    expect(packed.saturationByTerm.containsKey('школа'), isFalse);
  });
}
