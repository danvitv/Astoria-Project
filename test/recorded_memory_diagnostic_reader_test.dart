import 'dart:convert';
import 'package:glaze_flutter/core/llm/diagnostics/generation_runtime_call_facts.dart';
import 'package:glaze_flutter/core/llm/transport/chat_transport_request.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_memory_decisions.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_memory_entries.dart';
import 'package:glaze_flutter/core/llm/memory_selector.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/preset.dart';

void main() {
  Map<String, dynamic> coverage(String viewpoint) => {
    'knowledgeFilter': {
      'viewpoint': viewpoint,
      'subjects': viewpoint == 'links_filter_inactive' ? 0 : 1,
      'deniedEvents': 0,
      'deniedSpeech': 0,
      'invalidEvents': 0,
      'excludedEntries': 0,
      'restrictedSourceIds': 0,
      'historyRemoved': 0,
      'recallSourceFence': false,
    },
    'entryIds': const <String>[],
    'candidatesTotal': 0,
    'excludedBySourceWindow': 0,
    'budgetTrimmed': false,
    'memoryMacroMissing': false,
  };

  test(
    'ordinary final pack distinguishes explicit removal and unknown omission',
    () {
      const selected = MemoryEntry(
        id: 'PRIVATE_A',
        content: 'PRIVATE_BODY that cannot fit in a single token',
      );
      const other = MemoryEntry(id: 'PRIVATE_B', content: 'PRIVATE_BODY');
      final result = buildPrompt(
        PromptPayload(
          character: const Character(id: 'c', name: 'PRIVATE'),
          history: const [],
          apiConfig: const ApiConfig(id: 'a'),
          sessionId: 'session',
          preset: const Preset(
            id: 'preset',
            name: 'preset',
            blocks: [
              PresetBlock(
                id: 'chat_history',
                name: 'History',
                role: 'system',
                content: '',
              ),
            ],
          ),
          memoryCoverage: coverage('manual'),
          memoryPackingMode: 'full',
          memorySelection: const MemorySelection(
            entries: [selected],
            budgetTokens: 1,
            allScores: [
              MemoryCandidateScore(entry: selected, score: 2),
              MemoryCandidateScore(entry: other, score: 1),
            ],
          ),
        ),
      );
      final facts = result.recordedRecallFacts!;
      final memory = facts['memoryDecisions'] as Map<String, Object?>;
      final rows = memory['entryDecisions'] as List;
      expect(rows.map((e) => e['decision']), [
        'budget_removed',
        'not_packed_unknown',
      ]);
      expect(
        rows.first['digest'],
        RecordedMemoryEntries.fingerprint('session', selected),
      );
      expect(
        rows.first['digest'],
        isNot(RecordedMemoryEntries.fingerprint('other', selected)),
      );
      expect(jsonEncode(memory), isNot(contains('PRIVATE')));
      for (final invalid in [
        {...memory, 'budgetTrimmed': false},
        {
          ...memory,
          'entryDecisions': [rows.first, rows.first],
        },
        {
          ...memory,
          'entryDecisions': [
            {'digest': rows.first['digest'], 'decision': 'PRIVATE'},
          ],
        },
      ]) {
        final diagnosis = RecordedMemoryDecisions.assessment(
          {'memoryDecisions': invalid},
          null,
          revisionReference: (_) => 'opaque',
        );
        expect(diagnosis, isNot(contains('entryDecisions')));
        expect(diagnosis['unknown'], contains('entry_decisions_unavailable'));
        expect(diagnosis['observations'], contains('scored'));
      }
    },
  );

  test('ordinary reader rejects Ledger-derived viewpoints', () {
    expect(
      RecordedMemoryDecisions.capture(
        coverage('ledger_present_focus'),
        mode: MemoryDecisionMode.ordinary,
        budgetTokens: null,
      ),
      isNull,
    );
  });

  test('ordinary fallback remains typed and contains no raw data', () {
    final result = RecordedMemoryDecisions.capture(
      coverage('character_fallback'),
      fallback: true,
      mode: MemoryDecisionMode.ordinary,
      budgetTokens: null,
    );
    expect(result?['mode'], 'ordinary');
    expect(result, isNot(contains('packedEntries')));
    expect(result?['viewpoint'], 'character_fallback');
    expect(result!.keys, isNot(contains('entryIds')));
  });

  test(
    'Studio reader accepts Ledger viewpoint without exposing Ledger data',
    () {
      final result = RecordedMemoryDecisions.capture(
        coverage('ledger_all_present'),
        mode: MemoryDecisionMode.studio,
        budgetTokens: null,
      );
      expect(result?['mode'], 'studio');
      expect(result?['viewpoint'], 'ledger_all_present');
      expect(result!.keys, isNot(contains('entryIds')));
    },
  );

  test('older or malformed records are unavailable, not reinterpreted', () {
    expect(
      RecordedMemoryDecisions.capture(
        {'knowledgeFilter': <String, Object?>{}},
        mode: MemoryDecisionMode.studio,
        budgetTokens: null,
      ),
      isNull,
    );
  });

  test('legacy main memory is retained only without Studio attributes', () {
    final current = RecordedMemoryDecisions.capture(
      coverage('manual'),
      mode: MemoryDecisionMode.ordinary,
      budgetTokens: null,
    )!;
    final older = {...current, 'stateRouting': 'no_state_content'}
      ..remove('mode');
    expect(RecordedMemoryDecisions.validate(older), current);
    for (final key in ['canonSelected', 'excludedFacts', 'PRIVATE']) {
      expect(RecordedMemoryDecisions.validate({...older, key: 1}), isNull);
    }
    final diagnosis = RecordedMemoryDecisions.assessment({
      'memoryDecisions': {...older, 'viewpoint': 'ledger_present_focus'},
    }, null);
    expect(diagnosis['unknown'], contains('memory_decisions_unavailable'));
    expect(diagnosis.toString(), isNot(matches('ledger|canon|stateRouting')));
  });

  test(
    'no preset round trip reports skipped assembly without packing counts',
    () {
      final prompt = buildPrompt(
        PromptPayload(
          character: const Character(id: 'c', name: 'PRIVATE'),
          history: const [],
          apiConfig: const ApiConfig(id: 'a'),
          memoryCoverage: {
            ...coverage('manual'),
            'entryIds': ['PRIVATE'],
          },
          memoryContent: 'PRIVATE',
          recalledMessagesContent: 'PRIVATE',
        ),
      );
      final request = ChatTransportRequest(
        endpoint: 'https://example.invalid',
        apiKey: '',
        model: 'fixture',
        maxTokens: 100,
        temperature: 0,
        topP: 1,
        messages: const [],
      );
      final payload = GenerationRuntimeCallFacts.payload(
        request: GenerationRuntimeCallFacts.constructedRequest(request),
        elapsedMs: 0,
        chunkCount: 0,
        firstChunkMs: null,
        maxChunkGapMs: 0,
        contentOffset: 0,
        reasoningOffset: 0,
        completionReason: 'complete',
        recallPacking: prompt.recordedRecallFacts,
      );
      final saved = GenerationRuntimeCallFacts.fromSavedPayload(
        jsonEncode(payload),
      )!;
      final packing = saved['recallPacking'] as Map<String, Object?>;
      expect(packing['packingOutcome'], 'no_preset');
      expect(packing['assembledBlock'], 'absent');
      final assessment = RecordedMemoryDecisions.assessment(packing, null);
      expect((assessment['observations'] as Map)['assembly'], 'no_preset');
      expect(assessment['hypotheses'], isEmpty);
      expect(
        jsonEncode(payload),
        isNot(matches('PRIVATE|packedEntries|packingCandidates|canon|ledger')),
      );
    },
  );
}
