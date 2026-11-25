import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/llm/context_calculator.dart';
import 'package:glaze_flutter/core/llm/history_assembler.dart';
import 'package:glaze_flutter/core/llm/history_trim.dart';
import 'package:glaze_flutter/core/llm/macro_engine.dart';
import 'package:glaze_flutter/core/llm/prompt/ordinary_prompt_history_cursor.dart';
import 'package:glaze_flutter/core/llm/tokenizer.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';

void main() {
  late AppDatabase db;
  late ChatRepo chats;
  final assembler = HistoryAssembler(
    const MacroContext(charName: 'Mira', charId: 'char', sessionId: ''),
  );

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    chats = ChatRepo(db);
  });
  tearDown(() => db.close());

  Future<ChatSession> appendTo(List<ChatMessage> messages) async {
    await chats.insertIfAbsent(
      ChatSession(
        id: 'session',
        characterId: 'char',
        sessionIndex: 0,
        updatedAt: 1,
        messages: messages,
      ),
    );
    final appended = await chats.appendUserMessageAndClearDraft(
      sessionId: 'session',
      message: const ChatMessage(id: 'fresh', role: 'user', content: 'send'),
      updatedAt: 2,
    );
    return appended!;
  }

  test(
    'direct row edits retire the cursor even without a storage bump',
    () async {
      final appended = await appendTo(const []);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: appended,
        ownsSource: () => true,
      )!;
      final storage = ChatMessageStorageRepo(db);
      final state = await storage.stateFor(appended.id);
      expect(await cursor.isCurrent(), isTrue);
      await (db.update(
        db.chatMessageRows,
      )..where((row) => row.sessionId.equals(appended.id))).write(
        ChatMessageRowsCompanion(
          messageJson: Value(
            jsonEncode(appended.messages.single.copyWith(content: 'changed')),
          ),
        ),
      );
      expect(await storage.stateFor(appended.id), state);
      expect(await cursor.isCurrent(), isFalse);
    },
  );

  test(
    'identical replacement under the same ID cannot reuse the cursor',
    () async {
      final original = await appendTo(const []);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: original,
        ownsSource: () => true,
      )!;
      await chats.delete(original.id);
      final replacement = await appendTo(const []);
      expect(replacement.messages, original.messages);
      expect(await cursor.isCurrent(), isFalse);
      expect(
        await cursor.readSlidingTail(
          calculator: ContextCalculator(contextSize: 100, maxTokens: 10),
          historyBudget: 90,
          assemble: (_) => throw StateError('retired cursor decoded a row'),
          useO200k: false,
        ),
        isNull,
      );
    },
  );

  test(
    'slides across pages exactly like the full compiler, then stops',
    () async {
      const pageSize = ChatMessageStorageRepo.maxReadPage;
      final appended = await appendTo([
        for (var i = 0; i < pageSize * 3; i++)
          ChatMessage(
            id: 'm$i',
            role: 'assistant',
            content: 'text',
            reasoning: i == pageSize * 2 - 1 ? 'older reasoning' : null,
          ),
        const ChatMessage(id: 'duplicate', role: 'user', content: ''),
        const ChatMessage(
          id: 'duplicate',
          role: 'assistant',
          content: '_{{char}}_',
          reasoning: 'private reasoning',
          extraImagePaths: ['/attachment.png'],
        ),
        const ChatMessage(
          id: 'hidden',
          role: 'assistant',
          content: 'hidden',
          isHidden: true,
        ),
        const ChatMessage(
          id: 'typing',
          role: 'assistant',
          content: 'typing',
          isTyping: true,
        ),
      ]);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: appended,
        ownsSource: () => true,
      )!;
      final fullHistory = assembler.assemble(appended.messages);
      for (final (reasoningCount, excludeReasoning) in [
        (0, false),
        (1, false),
        (-1, false),
        (1, true),
      ]) {
        final calculator = ContextCalculator(
          contextSize: pageSize + 45,
          maxTokens: 25,
          reasoningHistoryCount: reasoningCount,
          excludeReasoningFromContextBudget: excludeReasoning,
        );
        final expected = runWithTokenizerMode(
          false,
          () => calculator.calculate(
            staticBlocks: const [StaticBlock(id: 'preset', content: 'system')],
            historyMessages: fullHistory,
            lorebookReserveTokens: 1,
            memoryTokens: 2,
          ),
        );
        var assembledRows = 0;
        final tail = await cursor.readSlidingTail(
          calculator: calculator,
          historyBudget: expected.historyBudget,
          assemble: (message) {
            assembledRows++;
            return assembler.assembleMessage(message);
          },
          useO200k: false,
        );
        expect(
          tail?.map((message) => message.toJson()),
          expected.trimmedHistory.map((message) => message.toJson()),
        );
        expect(tail!.length, greaterThan(pageSize));
        expect(assembledRows, lessThan(pageSize * 2));
        expect(tail.last.sourceMessageId, 'fresh');
      }
    },
  );

  test(
    'budget never skips an oversized message to reach a cheaper one',
    () async {
      final appended = await appendTo(const [
        ChatMessage(id: 'cheap', role: 'user', content: ''),
        ChatMessage(id: 'blocker', role: 'assistant', content: 'too expensive'),
        ChatMessage(id: 'empty', role: 'user', content: ''),
      ]);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: appended,
        ownsSource: () => true,
      )!;
      final calculator = ContextCalculator(contextSize: 10, maxTokens: 5);
      final visited = <String>[];
      Future<List<PromptMessage>?> read(int budget) => cursor.readSlidingTail(
        calculator: calculator,
        historyBudget: budget,
        assemble: (message) {
          visited.add(message.id);
          return assembler.assembleMessage(message);
        },
        useO200k: false,
      );
      expect((await read(1))?.map((message) => message.sourceMessageId), [
        'empty',
        'fresh',
      ]);
      expect(visited, ['fresh', 'empty', 'blocker']);
      visited.clear();
      expect(await read(0), isEmpty);
      expect(visited, isEmpty);
    },
  );

  test(
    'unbound, stepped, retired, and same-count stale inputs stay out',
    () async {
      final appended = await appendTo(const []);
      var ownsSource = true;
      OrdinaryPromptHistoryCursor? open(ChatSession session) =>
          OrdinaryPromptHistoryCursor.forAppend(
            database: db,
            session: session,
            ownsSource: () => ownsSource,
          );
      expect(open(appended.copyWith(draft: 'copy')), isNull);
      final cursor = open(appended)!;
      Future<List<PromptMessage>?> read(String mode) => cursor.readSlidingTail(
        calculator: ContextCalculator(
          contextSize: 10,
          maxTokens: 5,
          historyTrimMode: mode,
        ),
        historyBudget: 5,
        assemble: assembler.assembleMessage,
        useO200k: false,
      );
      expect(await read(HistoryTrimMode.stepped), isNull);
      expect(await read(HistoryTrimMode.sliding), hasLength(1));
      expect(
        await cursor.readSlidingTail(
          calculator: ContextCalculator(contextSize: 10, maxTokens: 5),
          historyBudget: 5,
          assemble: (message) {
            ownsSource = false;
            return assembler.assembleMessage(message);
          },
          useO200k: false,
        ),
        isNull,
      );
      // A separate owner still cannot reuse the old append after a same-count edit.
      final staleCursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: appended,
        ownsSource: () => true,
      )!;
      await chats.mutateMessage(
        sessionId: appended.id,
        messageId: 'fresh',
        updatedAt: 3,
        mutate: (message) => message.copyWith(content: 'edited'),
      );
      expect(await staleCursor.isCurrent(), isFalse);
      expect(
        await staleCursor.readSlidingTail(
          calculator: ContextCalculator(contextSize: 10, maxTokens: 5),
          historyBudget: 5,
          assemble: (_) => throw StateError('stale row reached the compiler'),
          useO200k: false,
        ),
        isNull,
      );
    },
  );
}
