import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/llm/history_assembler.dart';
import 'package:glaze_flutter/core/llm/prompt/bounded_prompt_history.dart';
import 'package:glaze_flutter/core/llm/prompt/ordinary_prompt_history_cursor.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart';
import 'package:glaze_flutter/core/llm/prompt_worker.dart';
import 'package:glaze_flutter/core/llm/prompt_worker_codec.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/lorebook.dart';
import 'package:glaze_flutter/core/models/preset.dart';

const _history = PresetBlock(
  id: 'chatHistory',
  name: 'History',
  role: 'system',
  content: '',
);
const _depth = PresetBlock(
  id: 'depth',
  name: 'Depth',
  role: 'system',
  content: 'Depth rule',
  insertionMode: 'depth',
  depth: ChatMessageStorageRepo.maxReadPage * 3,
);

Future<ChatSession> _append(
  AppDatabase db, {
  String prefix = 'old 🐈',
  int pages = 3,
}) async {
  final chats = ChatRepo(db);
  await chats.insertIfAbsent(
    ChatSession(
      id: 'session',
      characterId: 'char',
      sessionIndex: 0,
      updatedAt: 1,
      messages: [
        for (var i = 0; i < ChatMessageStorageRepo.maxReadPage * pages; i++)
          ChatMessage(
            id: i == 0 ? 'dup' : 'old$i',
            role: 'user',
            content: prefix,
          ),
        const ChatMessage(id: 'dup', role: 'user', content: ''),
        const ChatMessage(
          id: 'dup',
          role: 'assistant',
          content: 'recent response',
          reasoning: 'kept thought',
          imagePath: '/example.png',
        ),
        const ChatMessage(
          id: 'hidden',
          role: 'assistant',
          content: '_ignored_ {{pick::1::2}}',
          isHidden: true,
        ),
      ],
    ),
  );
  final appended = await chats.appendUserMessageAndClearDraft(
    sessionId: 'session',
    message: const ChatMessage(id: 'fresh', role: 'user', content: 'send 🐈'),
    updatedAt: 2,
  );
  return appended!;
}

PromptPayload _payload(
  ChatSession session, {
  List<ChatMessage>? history,
  List<PresetBlock> blocks = const [_depth, _history],
  String trimMode = 'sliding',
  int contextSize = 140,
  List<Lorebook> lorebooks = const [],
}) => PromptPayload(
  character: const Character(id: 'char', name: 'Mira'),
  sessionId: session.id,
  history: history ?? session.messages,
  apiConfig: ApiConfig(
    id: 'api',
    contextSize: contextSize,
    maxTokens: 24,
    historyTrimMode: trimMode,
    reasoningHistoryCount: 1,
  ),
  preset: Preset(id: 'p', name: 'Preset', blocks: blocks),
  lorebooks: lorebooks,
  recalledMessageChunks: const [
    RecalledMessageChunk(text: 'Older fact', messageIds: ['old1']),
    RecalledMessageChunk(text: 'Visible fact', messageIds: ['dup']),
  ],
);

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  test(
    'SQLite tail and real worker preserve ordered wire and diagnostics',
    () async {
      final session = await _append(db);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: session,
        ownsSource: () => true,
      )!;
      final payload = _payload(session);
      final history = (await cursor.preparePlainTail(
        payload,
        useO200k: false,
      ))!;
      expect(history.omitted.count, greaterThan(250));
      expect(
        history.messages.where((row) => row.sourceMessageId == 'dup'),
        hasLength(2),
      );
      final compact = serializePayload(payload, cursorHistory: history);
      expect(compact['history'], isEmpty);
      expect(
        jsonEncode(compact).length,
        lessThan(jsonEncode(serializePayload(payload)).length),
      );

      final temp = await Directory.systemTemp.createTemp('cursor_send_prompt');
      addTearDown(() => temp.delete(recursive: true));
      final worker = await PromptWorker.createForTesting(
        appSupportPath: temp.path,
      );
      addTearDown(worker.dispose);
      final baseline = await worker.buildPrompt(payload);
      final actual = await worker.buildPrompt(
        payload,
        cursorPlan: (history: history, useO200k: false),
      );
      expect(serializeResult(actual), serializeResult(baseline));
      expect(
        buildApiMessages(actual.messages, reasoningHistoryCount: 1),
        buildApiMessages(baseline.messages, reasoningHistoryCount: 1),
      );
      final mismatchedMode = await worker.buildPrompt(
        payload,
        cursorPlan: (history: history, useO200k: true),
      );
      expect(serializeResult(mismatchedMode), serializeResult(baseline));
    },
  );

  test(
    'injection, other trim, multiple slots, lore and read cap fall back',
    () async {
      final session = await _append(db);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: session,
        ownsSource: () => true,
      )!;
      for (final payload in [
        _payload(session, trimMode: 'stepped'),
        _payload(session, blocks: const [_history, _history]),
        _payload(
          session,
          lorebooks: const [Lorebook(id: 'lore', name: 'Lore')],
        ),
        _payload(session, contextSize: 10000),
        _payload(
          session,
          history: [
            session.messages.first.copyWith(content: 'injected'),
            ...session.messages.skip(1),
          ],
        ),
      ]) {
        expect(await cursor.preparePlainTail(payload, useO200k: false), isNull);
      }
    },
  );

  for (final pages in [3, 5]) {
    test('the worker compiles a raw tail when history needs a transform '
        '($pages pages)', () async {
      final session = await _append(
        db,
        pages: pages,
        prefix: '_quiet_ {{char}} waits',
      );
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: session,
        ownsSource: () => true,
      )!;
      final payload = _payload(session);
      // The plain read cannot compile emphasis or macros on the main isolate.
      expect(await cursor.preparePlainTail(payload, useO200k: false), isNull);
      final read = (await cursor.preparePromptRead(payload, useO200k: false))!;
      final raw = read.raw!;
      expect(read.plain, isNull);
      expect(
        raw.tail,
        hasLength(ChatMessageStorageRepo.maxReadPage * (pages >= 4 ? 2 : 1)),
      );
      expect(raw.tailIsWholeSource, isFalse);
      expect(
        raw.omittedContents,
        hasLength(session.messages.length - raw.tail.length),
      );
      final compact = serializePayload(payload, rawCursorHistory: raw);
      expect(compact['history'], isEmpty);
      expect(
        jsonEncode(compact).length,
        lessThan(jsonEncode(serializePayload(payload)).length ~/ 4),
      );

      final temp = await Directory.systemTemp.createTemp('raw_cursor_prompt');
      addTearDown(() => temp.delete(recursive: true));
      final worker = await PromptWorker.createForTesting(
        appSupportPath: temp.path,
      );
      addTearDown(worker.dispose);
      final baseline = await worker.buildPrompt(payload);
      final actual = await worker.buildPrompt(
        payload,
        rawCursorPlan: (raw: raw, useO200k: false),
      );
      expect(serializeResult(actual), serializeResult(baseline));
      expect(
        actual.breakdown.historyInputTextCodeUnits,
        baseline.breakdown.historyInputTextCodeUnits,
      );
      expect(
        buildApiMessages(actual.messages, reasoningHistoryCount: 1),
        buildApiMessages(baseline.messages, reasoningHistoryCount: 1),
      );
      // The same proof holds for an in-process compile.
      final decoded = jsonDecode(jsonEncode(compact)) as Map<String, dynamic>;
      final roundTripped = deserializeRawCursorHistory(decoded)!;
      expect(
        serializeResult(
          buildPrompt(
            deserializePayload(decoded),
            rawCursorHistory: roundTripped,
          ),
        ),
        serializeResult(baseline),
      );
      expect(roundTripped.omittedContents, raw.omittedContents);
      expect(
        roundTripped.tail.map((row) => row.content),
        raw.tail.map((row) => row.content),
      );

      // Reads that cannot prove the window build from the full history.
      final older = [
        for (final row in raw.tail.skip(1))
          row.copyWith(content: '{{roll::d6}}'),
        raw.tail.last,
      ];
      for (final unproven in [
        RawCursorHistory(
          tail: older,
          omittedContents: raw.omittedContents,
          tailIsWholeSource: false,
        ),
        RawCursorHistory(
          tail: [raw.tail.last],
          omittedContents: [
            ...raw.omittedContents,
            for (final row in raw.tail.take(raw.tail.length - 1)) row.content,
          ],
          tailIsWholeSource: false,
        ),
      ]) {
        final fallback = await worker.buildPrompt(
          payload,
          rawCursorPlan: (raw: unproven, useO200k: false),
        );
        expect(serializeResult(fallback), serializeResult(baseline));
      }
      final mismatched = await worker.buildPrompt(
        payload,
        rawCursorPlan: (raw: raw, useO200k: true),
      );
      expect(serializeResult(mismatched), serializeResult(baseline));
    });
  }

  test(
    'a macro in the omitted prefix keeps the whole prompt on fallback',
    () async {
      final session = await _append(db, prefix: r'literal\}');
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: session,
        ownsSource: () => true,
      )!;
      expect(
        await cursor.preparePlainTail(_payload(session), useO200k: false),
        isNull,
      );
      final read = await cursor.preparePromptRead(
        _payload(session),
        useO200k: false,
      );
      expect(read?.plain, isNull);
      expect(read?.raw?.omittedContents, isNotEmpty);
    },
  );
}
