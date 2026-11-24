import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/context_calculator.dart';
import 'package:glaze_flutter/core/llm/history_assembler.dart';
import 'package:glaze_flutter/core/llm/macro_engine.dart';
import 'package:glaze_flutter/core/llm/memory_selector.dart';
import 'package:glaze_flutter/core/llm/prompt/bounded_prompt_history.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart';
import 'package:glaze_flutter/core/llm/prompt_inputs.dart';
import 'package:glaze_flutter/core/llm/prompt_worker.dart';
import 'package:glaze_flutter/core/llm/prompt_worker_codec.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/lorebook.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/preset.dart';

const _slot = PresetBlock(
  id: 'chatHistory',
  name: 'History',
  role: 'system',
  content: '',
);

PresetBlock _depth(String id, int depth) => PresetBlock(
  id: id,
  name: id,
  role: 'system',
  content: id,
  insertionMode: 'depth',
  depth: depth,
);

PromptPayload _payload({
  int contextSize = 128,
  int reasoning = 1,
  bool excludeReasoning = false,
  String trimMode = 'sliding',
  bool duplicateSlot = false,
  String append = 'after {{getvar::tone}}',
  String latest = '_hello_ {{pick::first::second}} {{getvar::tone}}',
}) => PromptPayload(
  character: const Character(id: 'c', name: 'Mira'),
  preset: Preset(
    id: 'p',
    name: 'Preset',
    blocks: [
      const PresetBlock(
        id: 'rules',
        name: 'Rules',
        role: 'system',
        content: '{{setvar::tone::quiet}} {{lorebooks}}',
      ),
      _depth('before-all', 190),
      _depth('after-first', 162),
      _depth('ahead-of-suffix', 20),
      _depth('near-tail', 1),
      _depth('at-tail', 0),
      _slot,
      if (duplicateSlot) _slot,
      PresetBlock(
        id: 'last-user',
        name: 'Tail',
        role: 'system',
        content: append,
        appendToLastMessage: true,
      ),
    ],
    regexes: const [
      PresetRegex(
        id: 'r',
        name: 'r',
        regex: 'hello',
        replacement: 'hi',
        maxDepth: 0,
      ),
    ],
  ),
  history: [
    const ChatMessage(id: 'seed', role: 'user', content: 'ancient-key'),
    for (var i = 0; i < 160; i++)
      ChatMessage(
        id: 'm$i',
        role: 'assistant',
        content: '_old_ {{char}} $i 🐈',
        reasoning: i.isEven ? 'older reasoning' : null,
        swipes: ['obsolete metadata $i' * 50],
      ),
    const ChatMessage(id: 'dup', role: 'user', content: ''),
    const ChatMessage(
      id: 'dup',
      role: 'assistant',
      content: '[IMG:RESULT:/private.png|old view]',
      reasoning: 'recent thought',
      imagePath: '/hide.png',
      imageHidden: true,
    ),
    const ChatMessage(
      id: 'hidden',
      role: 'user',
      content: 'hidden',
      isHidden: true,
    ),
    const ChatMessage(
      id: 'typing',
      role: 'user',
      content: 'typing',
      isTyping: true,
    ),
    ChatMessage(
      id: 'fresh',
      role: 'user',
      content: latest,
      imagePath: '/one.png',
      extraImagePaths: const ['/two.png'],
    ),
  ],
  apiConfig: ApiConfig(
    id: 'api',
    contextSize: contextSize,
    maxTokens: 24,
    reasoningHistoryCount: reasoning,
    excludeReasoningFromContextBudget: excludeReasoning,
    historyTrimMode: trimMode,
  ),
  sessionVars: const {'__pick_version': '2'},
  lorebooks: const [
    Lorebook(
      id: 'world',
      name: 'World',
      entries: [
        LorebookEntry(
          id: 'ancient',
          keys: ['ancient-key'],
          position: 'lorebooksMacro',
          content: 'Lighthouse.',
        ),
      ],
    ),
  ],
  lorebookSettings: const LorebookGlobalSettings(
    scanDepth: 200,
    reserveValue: 7,
  ),
  recalledMessageChunks: const [
    RecalledMessageChunk(text: 'Old conversation', messageIds: ['seed']),
    RecalledMessageChunk(text: 'Already visible', messageIds: ['fresh']),
  ],
  memorySelection: const MemorySelection(
    entries: [
      MemoryEntry(id: 'memory', content: 'Old event', messageIds: ['seed']),
    ],
  ),
  memoryInjectionTarget: 'hard_block',
);

void main() {
  test(
    'a suffix ceiling retains only candidates and exact omitted statistics',
    () {
      final payload = _payload();
      const context = MacroContext(
        charName: 'Mira',
        charId: 'c',
        sessionId: '',
      );
      final calculator = ContextCalculator(contextSize: 128, maxTokens: 24);
      final bounded = BoundedPromptHistory.tryBuild(
        history: payload.history,
        macroContext: context,
        calculator: calculator,
        mutableMarker: null,
      )!;
      final full = HistoryAssembler(context).assemble(payload.history);
      final omitted = full.take(bounded.omitted.count);
      expect(bounded.omitted.count, greaterThan(120));
      expect(bounded.omitted.count + bounded.messages.length, full.length);
      expect(
        bounded.omitted.textCodeUnits,
        omitted.fold<int>(0, (n, m) => n + m.content.length),
      );
      expect(bounded.lastUserId, 'fresh');
      expect(bounded.messages.last.imagePaths, ['/one.png', '/two.png']);
    },
  );

  test(
    'a volatile macro reached through getvar forces chronological expansion',
    () {
      final bounded = BoundedPromptHistory.tryBuild(
        history: const [
          ChatMessage(
            id: 'old',
            role: 'assistant',
            content: '{{getvar::nested}}',
          ),
          ChatMessage(
            id: 'new',
            role: 'user',
            content: 'oversized latest turn',
          ),
        ],
        macroContext: const MacroContext(
          charName: 'Mira',
          charId: 'c',
          sessionId: '',
          sessionVars: {'nested': '{{random::one::two}}'},
        ),
        calculator: ContextCalculator(contextSize: 2, maxTokens: 1),
        mutableMarker: deferredMemoryPlaceholder,
      );
      expect(bounded, isNull);
    },
  );

  test(
    'worker preserves exact wire messages and diagnostics across policies',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'ordinary_send_prompt',
      );
      addTearDown(() => temp.delete(recursive: true));
      final worker = await PromptWorker.createForTesting(
        appSupportPath: temp.path,
      );
      addTearDown(worker.dispose);
      for (final payload in [
        _payload(),
        _payload(reasoning: -1, excludeReasoning: true),
        _payload(contextSize: 24),
        _payload(trimMode: 'stepped'),
        _payload(duplicateSlot: true),
        _payload(append: 'after {{memory}}'),
        _payload(latest: '{{random::one}} hello'),
      ]) {
        final baseline = await worker.buildPrompt(payload);
        final candidate = await worker.buildPrompt(
          payload,
          boundedOrdinaryHistory: true,
        );
        expect(serializeResult(candidate), serializeResult(baseline));
        expect(
          buildApiMessages(
            candidate.messages,
            reasoningHistoryCount: payload.apiConfig.reasoningHistoryCount,
          ),
          buildApiMessages(
            baseline.messages,
            reasoningHistoryCount: payload.apiConfig.reasoningHistoryCount,
          ),
        );
      }
      final payload = _payload(contextSize: 512);
      final result = await worker.buildPrompt(
        payload,
        boundedOrdinaryHistory: true,
      );
      expect(result.breakdown.cutoffIndex, greaterThan(120));
      expect(
        result.triggeredLorebooks.map((entry) => entry.id),
        contains('ancient'),
      );
      expect(
        result.messages
            .singleWhere((message) => message.sourceMessageId == 'fresh')
            .content,
        allOf(contains('*hi*'), contains('after quiet')),
      );
      final preflight = PromptInputs(
        character: payload.character,
        preset: payload.preset,
        history: payload.history,
        apiConfig: payload.apiConfig,
        sessionVars: payload.sessionVars,
        lorebooks: payload.lorebooks,
        lorebookSettings: payload.lorebookSettings,
      );
      expect(
        serializeResult(
          await worker.buildFromInputs(preflight, boundedOrdinaryHistory: true),
        ),
        serializeResult(await worker.buildFromInputs(preflight)),
      );
      final projected = serializePayload(payload, projectOrdinaryHistory: true);
      expect((projected['history'] as List)[1], isNot(contains('swipes')));
      expect(
        supportsBoundedOrdinaryHistory(_payload(trimMode: 'stepped')),
        isFalse,
      );
      expect(
        supportsBoundedOrdinaryHistory(_payload(duplicateSlot: true)),
        isFalse,
      );
    },
  );
}
