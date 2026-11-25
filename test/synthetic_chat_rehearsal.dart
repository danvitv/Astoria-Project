// Synthetic, opt-in rehearsal of the ordinary Send path on a disposable
// database. It is shared by the Windows test and the Android entry point so
// that both platforms measure exactly the same generated chat.
//
// Nothing private is read: the chat is generated from fixed word lists with a
// deterministic generator whose row width follows the published averages of
// one real migrated chat (about 86 KB of stored JSON per message, of which
// about 2 KB is message text). Nothing is printed except counts, sizes,
// timings and memory: never message text or identifiers.
library;

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/llm/prompt/ordinary_prompt_history_cursor.dart';
import 'package:glaze_flutter/core/llm/prompt/prompt_payload.dart';
import 'package:glaze_flutter/core/llm/prompt/prompt_result.dart';
import 'package:glaze_flutter/core/llm/prompt_worker.dart';
import 'package:glaze_flutter/core/llm/prompt_worker_codec.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/preset.dart';

const syntheticSessionId = 'synthetic-session';
const syntheticCharacterId = 'synthetic-character';

const _contextSizes = [16000, 32000, 128000];

const _words = [
  'the',
  'room',
  'was',
  'quiet',
  'when',
  'she',
  'finally',
  'set',
  'the',
  'cup',
  'down',
  'and',
  'looked',
  'toward',
  'window',
  'where',
  'rain',
  'had',
  'left',
  'long',
  'trails',
  'on',
  'glass',
  'he',
  'said',
  'nothing',
  'for',
  'a',
  'while',
  'because',
  'some',
  'answers',
  'are',
  'better',
  'carried',
  'than',
  'spoken',
  'street',
  'below',
  'filled',
  'slowly',
  'with',
  'lamps',
  'that',
  'someone',
  'lit',
  'one',
  'after',
  'another',
  'as',
  'evening',
  'settled',
  'over',
  'city',
  'her',
  'hands',
  'rested',
  'on',
  'table',
  'between',
  'them',
  'like',
  'a',
  'question',
  'neither',
  'wanted',
  'to',
  'ask',
  'first',
  'but',
  'time',
  'moves',
  'even',
  'when',
  'people',
  'do',
  'not',
  'and',
  'so',
  'at',
  'last',
  'one',
  'of',
  'them',
  'began',
  'to',
  'speak',
  'about',
  'small',
  'things',
  'train',
  'schedule',
  'cold',
  'coffee',
  'anything',
  'that',
  'would',
  'let',
  'morning',
  'arrive',
  'without',
  'another',
  'silence',
  'between',
];

class _Random {
  int _state;

  _Random(this._state);

  int next(int max) {
    _state = (_state * 1103515245 + 12345) & 0x7fffffff;
    return _state % max;
  }
}

/// `mean` varied by a deterministic -30%..+30%.
int _around(_Random random, int mean) =>
    (mean * (70 + random.next(61)) / 100).round();

String _filler(_Random random, int target) {
  final buffer = StringBuffer();
  var sentences = 0;
  while (buffer.length < target) {
    final length = 8 + random.next(14);
    for (var i = 0; i < length; i++) {
      if (i > 0) buffer.write(' ');
      buffer.write(_words[random.next(_words.length)]);
    }
    buffer.write('.');
    if (++sentences % 4 == 0) {
      buffer.write('\n\n');
    } else {
      buffer.write(' ');
    }
  }
  return buffer.toString();
}

Map<String, dynamic> _output(_Random random, int index, String kind) => {
  'id': 'output-$index-$kind',
  'name': 'Synthetic output',
  'content': _filler(random, _around(random, 16500)),
};

List<String> _entryIds(_Random random, int index, int mean) => List.generate(
  _around(random, mean),
  (i) => 'entry-$index-$i-00000000-0000-0000-0000',
);

const _time = '2026-11-20T10:00:00.000Z';

/// Mirrors the stored width of a real assistant row: most bytes are swipe,
/// Studio and memory bookkeeping, the visible text is a small part.
ChatMessage _assistant(int index) {
  final random = _Random(index * 7919 + 13);
  final content = index % 200 == 101
      ? '${_filler(random, 600)} {{char}} ${_filler(random, 3300)}'
      : _filler(random, _around(random, 3900));
  final swipeMeta = <String, dynamic>{
    'genTime': '12.34',
    'reasoning': _filler(random, _around(random, 16500)),
    'tokens': 812,
    'time': _time,
    'studioOutputs': [_output(random, index, 'meta')],
    'triggeredLorebooks': [
      const TriggeredEntry(
        id: 'lore',
        name: 'Synthetic lore',
        lorebookName: 'Synthetic book',
        lorebookId: 'book',
        source: 'keyword',
      ).toJson(),
    ],
    'triggeredMemories': [
      const TriggeredEntry(
        id: 'memory',
        name: 'Synthetic memory',
        source: 'vector',
      ).toJson(),
    ],
    'agentSwipes': [
      AgentSwipe(
        content: _filler(random, _around(random, 7800)),
        kind: 'final',
        reasoning: _filler(random, _around(random, 16500)),
        genTime: '9.87',
        tokens: 411,
        time: _time,
        studioOutputs: [_output(random, index, 'agent')],
      ).toJson(),
    ],
    'agentSwipeId': 0,
  };
  return ChatMessage(
    id: 'synthetic-$index',
    role: 'assistant',
    content: content,
    timestamp: index * 60000,
    swipes: [content, _filler(random, _around(random, 3900))],
    swipeId: index % 16 == 0 ? 0 : 1,
    reasoning: _filler(random, _around(random, 14600)),
    genTime: '12.34',
    tokens: 812,
    swipesMeta: [swipeMeta],
    studioOutputs: [_output(random, index, 'top')],
    memoryCoverage: {
      'entryIds': _entryIds(random, index, 300),
      'needsRebuild': false,
      'stale': false,
      'injected': true,
      'candidatesTotal': 300,
      'budgetTokens': 4096,
      'packingMode': 'balanced',
      'memoryInjectionFingerprint': 'f' * 64,
    },
    time: _time,
  );
}

ChatMessage _user(int index) {
  final random = _Random(index * 7919 + 13);
  return ChatMessage(
    id: 'synthetic-$index',
    role: 'user',
    content: _filler(random, _around(random, 2300)),
    timestamp: index * 60000,
    memoryCoverage: {
      'entryIds': _entryIds(random, index, 150),
      'needsRebuild': false,
      'stale': false,
      'injected': true,
    },
    time: _time,
  );
}

List<ChatMessage> syntheticMessages(int count) => [
  for (var index = 0; index < count; index++)
    index.isEven ? _user(index) : _assistant(index),
];

PromptPayload _payload(ChatSession session, int contextSize) => PromptPayload(
  character: const Character(id: syntheticCharacterId, name: 'Mira'),
  sessionId: session.id,
  history: session.messages,
  apiConfig: ApiConfig(
    id: 'synthetic',
    contextSize: contextSize,
    maxTokens: 800,
    historyTrimMode: 'sliding',
    reasoningHistoryCount: 1,
  ),
  preset: const Preset(
    id: 'synthetic',
    name: 'Synthetic',
    blocks: [
      PresetBlock(
        id: 'chatHistory',
        name: 'History',
        role: 'system',
        content: '',
      ),
    ],
  ),
);

void _require(bool condition, String message) {
  if (!condition) throw StateError('Synthetic rehearsal failed: $message');
}

int _mb() => ProcessInfo.currentRss ~/ 1048576;

/// Creates the synthetic chat when the file does not exist, then measures on a
/// fresh connection. [open] is the platform's database constructor, so the
/// Android run uses the production native executor.
Future<Map<String, Object?>> runSyntheticChatRehearsal({
  required File file,
  required AppDatabase Function(File file) open,
  required Directory workerDirectory,
  int messageCount = 1028,
  int repeats = 3,
  bool compareBaseline = true,
}) async {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  final report = <String, Object?>{};
  report['rss_start_mb'] = _mb();
  report['compare_baseline'] = compareBaseline;
  final watch = Stopwatch();

  if (!await file.exists()) {
    watch
      ..reset()
      ..start();
    var db = open(file);
    await db.customSelect('SELECT 1').get();
    final chats = ChatRepo(db);
    await chats.insertIfAbsent(
      ChatSession(
        id: syntheticSessionId,
        characterId: syntheticCharacterId,
        sessionIndex: 0,
        updatedAt: 1,
        messages: syntheticMessages(messageCount),
      ),
    );
    report['generate_ms'] = watch.elapsedMilliseconds;
    report['generated_messages'] = messageCount;
    await db.close();
  }

  watch
    ..reset()
    ..start();
  final db = open(file);
  await db.customSelect('SELECT 1').get();
  report['open_ms'] = watch.elapsedMilliseconds;
  try {
    final chats = ChatRepo(db);
    report['platform'] = Platform.operatingSystem;
    report['repeats'] = repeats;
    report['db_bytes'] = await file.length();
    report['storage'] = (await ChatMessageMigrationRepo(
      db,
    ).status(syntheticSessionId)).name;
    _require(report['storage'] == 'rows', 'synthetic chat is not row-backed');

    var session = (await chats.getById(syntheticSessionId))!;
    final loads = <int>[];
    for (var i = 0; i < repeats; i++) {
      watch.reset();
      session = (await chats.getById(syntheticSessionId))!;
      loads.add(watch.elapsedMilliseconds);
    }
    report['load_ms'] = loads;
    report['messages'] = session.messages.length;
    report['text_code_units'] = session.messages.fold<int>(
      0,
      (sum, message) => sum + message.content.length,
    );
    report['rss_after_load_mb'] = _mb();

    // Warm both paths once: tokenizer tables and the worker are not timed.
    final worker = await PromptWorker.createForTesting(
      appSupportPath: workerDirectory.path,
    );
    var full = _payload(session, _contextSizes.first);
    if (compareBaseline) {
      await worker.buildPrompt(full);
    }

    final appends = <int>[];
    for (var i = 0; i < repeats; i++) {
      watch.reset();
      final appended = await chats.appendUserMessageAndClearDraft(
        sessionId: syntheticSessionId,
        message: ChatMessage(
          id: 'synthetic-send-$i',
          role: 'user',
          content: 'Continue the scene.',
          timestamp: 10,
        ),
        updatedAt: 20 + i,
      );
      appends.add(watch.elapsedMilliseconds);
      _require(appended != null, 'append $i');
      session = appended!;
    }
    report['append_ms'] = appends;
    report['messages_after_appends'] = session.messages.length;

    final cursor = OrdinaryPromptHistoryCursor.forAppend(
      database: db,
      session: session,
      ownsSource: () => true,
    );
    _require(cursor != null, 'no cursor for the fresh append');
    full = _payload(session, _contextSizes.first);
    if (compareBaseline) {
      watch.reset();
      final fullUnits = jsonEncode(serializePayload(full)).length;
      final payloadMs = watch.elapsedMilliseconds;
      report['full_payload_code_units'] = fullUnits;
      report['full_payload_json_ms'] = payloadMs;
    }
    watch.reset();
    final read = await cursor!.preparePromptRead(full, useO200k: false);
    _require(read != null, 'cursor read fell back');
    final compactUnits = jsonEncode(
      serializePayload(
        full,
        cursorHistory: read!.plain,
        rawCursorHistory: read.raw,
      ),
    ).length;
    report['compact_payload_code_units'] = compactUnits;
    report['rss_after_payload_mb'] = _mb();

    final contexts = <String, Object?>{};
    report['contexts'] = contexts;
    Future<PromptResult> buildCursor(
      PromptPayload payload,
      OrdinaryPromptCursorRead plan,
    ) => plan.raw != null
        ? worker.buildPrompt(
            payload,
            rawCursorPlan: (raw: plan.raw!, useO200k: false),
          )
        : worker.buildPrompt(
            payload,
            cursorPlan: (history: plan.plain!, useO200k: false),
          );
    if (!compareBaseline) {
      // Only this path is loaded: the baseline payload would raise the peak.
      await buildCursor(
        full,
        (await cursor.preparePromptRead(full, useO200k: false))!,
      );
    }
    for (final contextSize in _contextSizes) {
      full = _payload(session, contextSize);
      final prepare = <int>[];
      final build = <int>[];
      final baseline = <int>[];
      PromptResult? compact;
      PromptResult? reference;
      var kept = 0;
      var omitted = 0;
      var tail = 0;
      String mode = 'plain';
      for (var i = 0; i < repeats; i++) {
        watch.reset();
        final plan = await cursor.preparePromptRead(full, useO200k: false);
        prepare.add(watch.elapsedMilliseconds);
        _require(plan != null, 'cursor read $contextSize');
        watch.reset();
        compact = await buildCursor(full, plan!);
        build.add(watch.elapsedMilliseconds);
        if (compareBaseline) {
          watch.reset();
          reference = await worker.buildPrompt(full);
          baseline.add(watch.elapsedMilliseconds);
        }
      }
      // The read depends on the context size; report the one just measured.
      final measured = (await cursor.preparePromptRead(full, useO200k: false))!;
      mode = measured.raw != null ? 'raw' : 'plain';
      omitted =
          measured.plain?.omitted.count ?? measured.raw!.omittedContents.length;
      tail = measured.plain?.messages.length ?? measured.raw!.tail.length;
      kept = compact!.messages.where((m) => m.isHistory).length;
      final equal =
          !compareBaseline ||
          serializeResult(compact).toString() ==
              serializeResult(reference!).toString();
      contexts['ctx_$contextSize'] = {
        'mode': mode,
        'omitted_prefix': omitted,
        'tail': tail,
        'kept': kept,
        'prepare_ms': prepare,
        'prompt_ms': build,
        if (compareBaseline) 'baseline_ms': baseline,
        if (compareBaseline) 'equal': equal,
        'history_input_code_units': compact.breakdown.historyInputTextCodeUnits,
      };
      _require(equal, 'prompt differs at $contextSize');
    }
    report['rss_after_prompt_mb'] = _mb();
    report['peak_rss_mb'] = ProcessInfo.maxRss ~/ 1048576;

    final replies = <int>[];
    final swipes = <int>[];
    var base = (await chats.getById(syntheticSessionId))!;
    for (var i = 0; i < repeats; i++) {
      final reply = ChatMessage(
        id: 'synthetic-reply-$i',
        role: 'assistant',
        content: _filler(_Random(i + 5), 3900),
        reasoning: _filler(_Random(i + 9), 14600),
      );
      watch.reset();
      var committed = await chats.commitGenerationResult(
        baseSession: base,
        generatedSession: base.copyWith(messages: [...base.messages, reply]),
        regenTargetId: null,
      );
      replies.add(watch.elapsedMilliseconds);
      _require(committed != null, 'reply commit $i');
      base = committed!;
      final last = base.messages.last;
      final variations = [...last.swipes, last.content];
      watch.reset();
      committed = await chats.commitGenerationResult(
        baseSession: base,
        generatedSession: base.copyWith(
          messages: [
            ...base.messages.take(base.messages.length - 1),
            last.copyWith(
              content: last.content,
              swipes: variations,
              swipeId: variations.length - 1,
            ),
          ],
        ),
        regenTargetId: last.id,
      );
      swipes.add(watch.elapsedMilliseconds);
      _require(committed != null, 'swipe commit $i');
      base = committed!;
    }
    report['reply_commit_ms'] = replies;
    report['swipe_commit_ms'] = swipes;
    report['messages_final'] = base.messages.length;
    worker.dispose();
  } finally {
    await db.close();
  }
  return report;
}
