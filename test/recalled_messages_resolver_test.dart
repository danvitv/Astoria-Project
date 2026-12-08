import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:glaze_flutter/core/llm/diagnostics/generation_runtime_call_facts.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_recall_facts.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_recall_fragment_decisions.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_runtime_source_projection.dart';
import 'package:glaze_flutter/core/llm/prompt/recalled_message_chunk.dart';
import 'package:glaze_flutter/core/llm/prompt/recalled_messages_resolver.dart';
import 'package:glaze_flutter/core/llm/tokenizer.dart';
import 'package:glaze_flutter/core/llm/transport/chat_transport_request.dart';

void main() {
  const resolver = RecalledMessagesResolver();

  Map<String, Object?> record(
    RecalledMessagesResolution result, {
    String? finalBlock,
  }) => RecordedRecallFacts.fromPacking(
    recall: null,
    packing: result.diagnostics,
    fragmentDecisions: {
      ...result.fragmentDecisions,
      if (result.content case final block?)
        RecordedRecallFragmentDecisions.captureDigestField:
            RecordedRecallFragmentDecisions.captureDigest(block),
    },
    originalBlock: result.content,
    finalBlock: finalBlock ?? result.content,
    requestMessageIndex: result.content == null ? null : 1,
  )!;

  test('chat memory coverage does not retain recorded retrieval decisions', () {
    final resolution = resolver.resolveWithDiagnostics(
      chunks: const [],
      visibleMessageIds: const {},
    );
    final retrieval = <String, dynamic>{
      'reason': 'belowThreshold',
      'retrievalDecisions': {'consideredCount': 1, 'candidates': <Object?>[]},
    };
    final coverage = resolution.withCoverage({'rawRecall': retrieval});
    expect(coverage['rawRecall'], {
      'reason': 'belowThreshold',
      'finalPacking': resolution.diagnostics,
    });
    expect(retrieval.containsKey('retrievalDecisions'), isTrue);
  });

  test('records real packing decisions and exact UTF-16 capture ranges', () {
    final result = resolver.resolveWithDiagnostics(
      chunks: const [
        RecalledMessageChunk(
          text: 'hidden by private-id',
          messageIds: ['private-id'],
        ),
        RecalledMessageChunk(text: '  '),
        RecalledMessageChunk(
          text: '  🐈 first\n---\nrepeat  ',
          messageIds: ['group-a'],
          score: 3,
        ),
        RecalledMessageChunk(
          text: 'an alias header',
          rawText: '🐈 first --- repeat',
          score: 2,
        ),
        RecalledMessageChunk(
          text: 'second',
          messageIds: ['group-a'],
          score: 1.5,
        ),
        RecalledMessageChunk(
          text: 'crossing from a different group',
          messageIds: ['group-b'],
          score: 1,
        ),
      ],
      visibleMessageIds: const {'private-id'},
      maxTokens: 10,
      tokenCounter: (block) => block.contains('crossing') ? 13 : 7,
    );
    final saved = jsonEncode(record(result));
    expect(saved, isNot(contains('private-id')));
    expect(saved, isNot(contains('first')));
    expect(saved, isNot(contains('group-a')));
    final facts = (jsonDecode(saved) as Map).cast<String, Object?>();
    final projection = RecordedRecallFragmentDecisions.project(
      facts,
      capturedBlockIsExact: true,
      capturedText: result.content,
    )!;
    final rows = (projection['fragments'] as List).cast<Map<String, Object?>>();
    expect(rows.map((row) => row['candidatePosition']), [1, 2, 3, 4, 5, 6]);
    expect(rows.map((row) => row['packingDecision']), [
      'already_visible',
      'empty_text',
      'packed',
      'duplicate_text',
      'budget_stopped',
      'packed',
    ]);
    expect(rows[2]['packedPosition'], 1);
    expect(rows[5]['packedPosition'], 2);
    expect(rows[5]['estimatedBlockUnits'], 13);
    expect(
      result.content!.substring(
        rows[2]['captureStart'] as int,
        rows[2]['captureEnd'] as int,
      ),
      '🐈 first\n---\nrepeat',
    );
    expect(
      result.content!.substring(
        rows[5]['captureStart'] as int,
        rows[5]['captureEnd'] as int,
      ),
      'crossing from a different group',
    );
    expect(jsonEncode(projection), isNot(contains('blockStart')));
    expect(jsonEncode(projection), isNot(contains('captureBlockDigest')));

    for (final (packing, exact, displayed) in [
      (facts, false, result.content),
      (facts, true, 'too short'),
      (facts, true, result.content!.replaceFirst('repeat', 'REPEAT')),
      (record(result, finalBlock: 'transformed'), true, result.content),
      ({...facts, 'requestMessageIndex': null}, true, result.content),
    ]) {
      final unpositioned = RecordedRecallFragmentDecisions.project(
        packing,
        capturedBlockIsExact: exact,
        capturedText: displayed,
      );
      expect(unpositioned, isNotNull);
      expect(jsonEncode(unpositioned), isNot(contains('captureStart')));
    }
  });

  test('bounds the saved pool and drops malformed extensions only', () {
    final result = resolver.resolveWithDiagnostics(
      chunks: List.generate(
        50,
        (index) => RecalledMessageChunk(text: 'text $index'),
      ),
      visibleMessageIds: const {},
      topK: 1,
      tokenCounter: (_) => 1,
    );
    final facts = record(result);
    final payload = GenerationRuntimeCallFacts.payload(
      request: GenerationRuntimeCallFacts.constructedRequest(
        const ChatTransportRequest(
          endpoint: 'https://example.test/v1',
          apiKey: '',
          model: 'fixture',
          messages: [
            {'role': 'system', 'content': 'request fixture'},
          ],
          maxTokens: 512,
          temperature: .5,
          topP: 1,
        ),
      ),
      elapsedMs: 6,
      chunkCount: 1,
      firstChunkMs: 5,
      maxChunkGapMs: 0,
      contentOffset: 1,
      reasoningOffset: 0,
      completionReason: 'complete',
      recallPacking: facts,
    );
    final persisted = GenerationRuntimeCallFacts.fromSavedPayload(
      jsonEncode({...payload, 'startedAtMs': 1, 'elapsedMs': 6}),
    );
    expect(persisted?['recallPacking'], facts);
    final generic = RecordedRuntimeSourceProjection.fromRuntime(persisted!);
    expect(generic, isNotNull);
    expect(jsonEncode(generic), isNot(contains('fragmentDecisions')));
    final diagnostics = RecordedRecallFragmentDecisions.project(
      persisted['recallPacking'] as Map<String, Object?>,
      capturedBlockIsExact: false,
      capturedText: null,
    )!;
    final rows = diagnostics['fragments'] as List;
    expect(diagnostics['candidateCount'], 50);
    expect(rows, hasLength(RecordedRecallFragmentDecisions.maxFragments));
    expect(diagnostics['omittedCount'], 50 - rows.length);
    expect(rows.last, containsPair('packingDecision', 'top_k_stopped'));
    final saved = facts['fragmentDecisions'] as Map<String, Object?>;
    final bad = RecordedRecallFacts.validate({
      ...facts,
      'fragmentDecisions': {...saved, 'unexpected': 'private-value'},
    });
    expect(bad, isNotNull);
    expect(bad!.containsKey('fragmentDecisions'), isFalse);
    expect(bad['selectedBeforeTransforms'], 1);
  });

  test('retains packed positions beyond the bounded exclusion sample', () {
    final result = resolver.resolveWithDiagnostics(
      chunks: [
        for (var i = 0; i < 49; i++)
          const RecalledMessageChunk(text: 'visible', messageIds: ['seen']),
        const RecalledMessageChunk(text: 'packed'),
      ],
      visibleMessageIds: const {'seen'},
    );
    final projection = RecordedRecallFragmentDecisions.project(
      record(result),
      capturedBlockIsExact: false,
      capturedText: null,
    )!;
    final rows = projection['fragments'] as List;
    expect(rows, hasLength(RecordedRecallFragmentDecisions.maxFragments));
    expect(rows.first, containsPair('packingDecision', 'already_visible'));
    expect(rows.last, containsPair('candidatePosition', 50));
    expect(rows.last, containsPair('packedPosition', 1));
  });

  test('uses legacy content only when structured chunks are absent', () {
    expect(
      resolver.resolve(
        chunks: const [],
        visibleMessageIds: const {},
        fallbackContent: '<recalled>legacy</recalled>',
      ),
      allOf(
        contains('Historical evidence'),
        contains('Occurred: story time unknown'),
        endsWith('<recalled>legacy</recalled>'),
      ),
    );
    expect(
      resolver.resolve(
        chunks: const [
          RecalledMessageChunk(text: 'structured', messageIds: ['visible']),
        ],
        visibleMessageIds: const {'visible'},
        fallbackContent: '<recalled>legacy</recalled>',
      ),
      isNull,
    );
  });

  test('excludes a chunk when any source message is visible', () {
    final content = resolver.resolve(
      chunks: const [
        RecalledMessageChunk(
          text: 'overlapping',
          messageIds: ['hidden', 'visible'],
        ),
        RecalledMessageChunk(text: 'retained', messageIds: ['other']),
        RecalledMessageChunk(text: 'no provenance'),
      ],
      visibleMessageIds: const {'visible'},
    );

    expect(content, isNot(contains('overlapping')));
    expect(content, contains('retained'));
    expect(content, contains('no provenance'));
  });

  test('formats retained chunks with the canonical wrapper', () {
    final content = resolver.resolve(
      chunks: const [
        RecalledMessageChunk(text: '  first  '),
        RecalledMessageChunk(text: 'second'),
      ],
      visibleMessageIds: const {},
    );

    expect(
      content,
      allOf(
        startsWith(
          '<recalled_messages>\n[Historical evidence, not current state]',
        ),
        contains('Current story point: unknown'),
        contains('preserving speaker perspective'),
        endsWith(
          '---\nOccurred: story time unknown\nfirst\n---\nOccurred: story time unknown\nsecond\n</recalled_messages>',
        ),
        isNot(contains('ground truth context')),
      ),
    );
  });

  test('bypass retains chunks that overlap the source window', () {
    final content = resolver.resolve(
      chunks: const [
        RecalledMessageChunk(text: 'retained', messageIds: ['visible']),
      ],
      visibleMessageIds: const {'visible'},
      disableSourceWindowExclusion: true,
    );

    expect(content, contains('retained'));
  });

  test('blank structured chunks do not resurrect fallback content', () {
    final content = resolver.resolve(
      chunks: const [RecalledMessageChunk(text: '   ')],
      visibleMessageIds: const {},
      fallbackContent: '<recalled>legacy</recalled>',
    );

    expect(content, isNot(contains('legacy')));
  });

  test('includes an oversized relevant fragment whole and stops', () {
    expect(RecalledMessagesResolver.defaultMaxTokens, 5000);
    final longButCheap = RecalledMessageChunk(
      entryId: 'cheap',
      text: 'cheap ' * 2000,
      score: .9,
    );
    const shortButExpensive = RecalledMessageChunk(
      entryId: 'expensive',
      text: 'expensive',
      score: 1,
    );
    final original = longButCheap.text;
    final result = resolver.resolveWithDiagnostics(
      chunks: [shortButExpensive, longButCheap],
      visibleMessageIds: const {},
      tokenCounter: (block) {
        expect(block, startsWith('<recalled_messages>'));
        expect(block, endsWith('</recalled_messages>'));
        // A deterministic tokenizer fixture: 200 envelope tokens, cheap text
        // 4800 tokens; the shorter expensive text exceeds the total budget.
        return 200 + (block.contains('expensive') ? 5000 : 4800);
      },
    );
    expect(result.diagnostics['estimatedTokens'], 5200);
    expect(result.diagnostics['budgetExceeded'], isTrue);
    expect(
      result.diagnostics['budgetPolicy'],
      'include_crossing_fragment_then_stop',
    );
    expect(result.content, contains('expensive'));
    expect(result.content, isNot(contains(original.trim())));
    expect(longButCheap.text, original);
  });

  test(
    'crosses the remaining budget without substituting a smaller fragment',
    () {
      final result = resolver.resolveWithDiagnostics(
        chunks: const [
          RecalledMessageChunk(entryId: 'a', text: 'first', score: 1),
          RecalledMessageChunk(entryId: 'b', text: 'crossing', score: .9),
          RecalledMessageChunk(entryId: 'c', text: 'cheaper', score: .8),
        ],
        visibleMessageIds: const {},
        tokenCounter: (block) => 3500 + (block.contains('crossing') ? 1800 : 0),
      );
      expect(result.diagnostics['estimatedTokens'], 5300);
      expect(result.diagnostics['selected'], hasLength(2));
      expect(result.content, contains('crossing'));
      expect(result.content, isNot(contains('cheaper')));
    },
  );

  test(
    'stops at exactly 5000 tokens and still allows long cheap source text',
    () {
      final source = 'cheap ' * 2000;
      final result = resolver.resolveWithDiagnostics(
        chunks: [
          RecalledMessageChunk(entryId: 'a', text: source, score: 1),
          const RecalledMessageChunk(entryId: 'b', text: 'later', score: .9),
        ],
        visibleMessageIds: const {},
        tokenCounter: (block) {
          expect(block, startsWith('<recalled_messages>'));
          expect(block, endsWith('</recalled_messages>'));
          return 5000;
        },
      );
      expect(result.diagnostics['estimatedTokens'], 5000);
      expect(result.diagnostics['budgetExceeded'], isFalse);
      expect(result.content!.length, greaterThan(6000));
      expect(result.content, contains(source.trim()));
      expect(result.content, isNot(contains('later')));
    },
  );

  test('excludes visible sources before top-K, budget and group diversity', () {
    final result = resolver.resolveWithDiagnostics(
      chunks: [
        for (var i = 0; i < 10; i++)
          RecalledMessageChunk(
            entryId: 'visible$i',
            messageIds: ['visible$i', 'boundary'],
            score: 1,
            text: 'visible $i',
          ),
        for (var i = 0; i < 4; i++)
          RecalledMessageChunk(
            entryId: 'old$i',
            messageIds: ['old$i'],
            score: .9,
            text: 'old evidence $i',
          ),
      ],
      visibleMessageIds: const {'boundary'},
      topK: 3,
      tokenCounter: (block) =>
          100 + 1000 * 'old evidence'.allMatches(block).length,
    );
    expect(result.diagnostics['visibleRejected'], 10);
    expect(result.diagnostics['estimatedTokens'], 3100);
    expect(result.diagnostics['selected'], hasLength(3));
    expect(result.content, isNot(contains('visible')));
    expect(result.content, contains('old evidence 2'));
  });

  test('diverse groups, exact-text deduplication, at most two per group', () {
    final result = resolver.resolveWithDiagnostics(
      chunks: const [
        RecalledMessageChunk(
          entryId: 'a',
          chunkIndex: 0,
          text: 'first',
          score: 1,
        ),
        RecalledMessageChunk(
          entryId: 'a',
          chunkIndex: 1,
          text: 'second',
          score: .99,
        ),
        RecalledMessageChunk(
          entryId: 'a',
          chunkIndex: 2,
          text: 'third',
          score: .98,
        ),
        RecalledMessageChunk(entryId: 'b', text: 'independent', score: .97),
        RecalledMessageChunk(entryId: 'c', text: ' first ', score: .96),
      ],
      visibleMessageIds: const {},
    );
    expect(
      (result.diagnostics['selected'] as List).map((item) => item['entryId']),
      ['a', 'b', 'a'],
    );
    expect(result.diagnostics['duplicates'], 1);
    expect(result.content, isNot(contains('third')));
    expect(
      result.diagnostics['estimatedTokens'],
      estimateTokens(result.content!),
    );
  });

  test(
    'legacy fallback is indivisible; an invalid budget still disables recall',
    () {
      expect(
        resolver.resolve(
          chunks: const [],
          visibleMessageIds: const {},
          fallbackContent: 'old evidence',
          maxTokens: 1,
        ),
        contains('old evidence'),
      );
      expect(
        resolver.resolve(
          chunks: const [RecalledMessageChunk(text: 'old evidence')],
          visibleMessageIds: const {},
          maxTokens: 0,
        ),
        isNull,
      );
    },
  );

  test('rank and raw-text metadata survive worker serialization', () {
    const source = RecalledMessageChunk(
      entryId: 'group',
      chunkIndex: 3,
      text: '[Verified source]\noriginal text',
      rawText: 'original text',
      messageIds: ['a', 'b'],
      ledgerRange: '1..2',
      score: .87,
    );
    expect(
      RecalledMessageChunk.fromJson(source.toJson()).toJson(),
      source.toJson(),
    );
  });
}
