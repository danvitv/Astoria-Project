import 'dart:convert';
import 'package:glaze_flutter/core/llm/diagnostics/generation_runtime_call_facts.dart';
import 'package:glaze_flutter/core/llm/transport/chat_transport_request.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_memory_decisions.dart';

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
