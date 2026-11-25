import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/llm/history_assembler.dart';
import 'package:glaze_flutter/core/llm/prompt/ordinary_prompt_history_cursor.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart';
import 'package:glaze_flutter/core/llm/prompt_worker.dart';
import 'package:glaze_flutter/core/llm/prompt_worker_codec.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/preset.dart';

/// Opt-in measurement on a disposable row-backed copy. It never prints session
/// identifiers or message text, only counts, sizes and timings.
void main() {
  final path = Platform.environment['ASTORIA_SEND_REHEARSAL_DB'];
  final sessionId =
      Platform.environment['ASTORIA_SEND_REHEARSAL_SESSION'] ??
      'mvx1zaj2008r_0';
  test(
    'measure ordinary Send preparation on a disposable migrated copy',
    () async {
      driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
      final db = AppDatabase.forTesting(
        NativeDatabase.createInBackground(File(path!)),
      );
      addTearDown(db.close);
      final chats = ChatRepo(db);
      final watch = Stopwatch()..start();
      final session = (await chats.getById(sessionId))!;
      final loadMs = watch.elapsedMilliseconds;
      final textUnits = session.messages.fold<int>(
        0,
        (sum, message) => sum + message.content.length,
      );

      final blockers = <String, int>{};
      var visible = 0;
      var largest = 0;
      for (final message in session.messages) {
        largest = largest > message.content.length
            ? largest
            : message.content.length;
        if (message.isHidden || message.isTyping) continue;
        visible++;
        final text = message.content;
        if (HistoryAssembler.canUseUnchangedContent(text)) continue;
        final reason = text.contains('{')
            ? 'macro'
            : text.contains('_')
            ? 'underscore'
            : 'other';
        blockers[reason] = (blockers[reason] ?? 0) + 1;
      }

      final appended = await chats.appendUserMessageAndClearDraft(
        sessionId: sessionId,
        message: const ChatMessage(
          id: 'rehearsal-send',
          role: 'user',
          content: 'Continue the scene.',
        ),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      expect(appended, isNotNull);
      final cursor = OrdinaryPromptHistoryCursor.forAppend(
        database: db,
        session: appended!,
        ownsSource: () => true,
      );
      final state = ChatRepo.appendedStorageFor(db, appended);

      PromptPayload payload(int contextSize) => PromptPayload(
        character: Character(id: appended.characterId, name: 'Rehearsal'),
        sessionId: appended.id,
        history: appended.messages,
        apiConfig: ApiConfig(
          id: 'rehearsal',
          contextSize: contextSize,
          maxTokens: 800,
          historyTrimMode: 'sliding',
          reasoningHistoryCount: 1,
        ),
        preset: const Preset(
          id: 'rehearsal',
          name: 'Rehearsal',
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

      final worker = await PromptWorker.createForTesting(
        appSupportPath: (await Directory.systemTemp.createTemp(
          'send_rehearsal',
        )).path,
      );
      addTearDown(worker.dispose);
      final results = <String, Object?>{};
      if (state != null && cursor != null) {
        // Diagnostics only: counts, never text or identifiers.
        final storage = ChatMessageStorageRepo(db);
        final page = await storage.readPageBefore(
          state,
          position: null,
          limit: ChatMessageStorageRepo.maxReadPage,
        );
        final page2 = page == null || page.isEmpty
            ? null
            : await storage.readPageBefore(
                state,
                position: page.first.row.positionKey,
                limit: ChatMessageStorageRepo.maxReadPage,
              );
        final rows = [...?page2, ...?page];
        final offset = appended.messages.length - rows.length;
        final mismatches = <String, int>{};
        if (page != null) {
          for (var i = 0; i < rows.length; i++) {
            final row = rows[i].message;
            final snapshotRow = appended.messages[offset + i];
            for (final (name, differs) in [
              ('role', row.role != snapshotRow.role),
              ('hidden', row.isHidden != snapshotRow.isHidden),
              ('typing', row.isTyping != snapshotRow.isTyping),
              ('imageHidden', row.imageHidden != snapshotRow.imageHidden),
              ('reasoning', row.reasoning != snapshotRow.reasoning),
              ('content', row.content != snapshotRow.content),
            ]) {
              if (differs) mismatches[name] = (mismatches[name] ?? 0) + 1;
            }
          }
        }
        results['alignment'] = {
          'state_count': state.messageCount,
          'snapshot_count': appended.messages.length,
          'rows': rows.length,
          'mismatches': mismatches,
        };
      }
      for (final contextSize in [16000, 32000, 128000]) {
        final full = payload(contextSize);
        watch.reset();
        final read = await cursor?.preparePromptRead(full, useO200k: false);
        final plain = read?.plain;
        final raw = read?.raw;
        final prepareMs = watch.elapsedMilliseconds;
        watch.reset();
        final baseline = await worker.buildPrompt(full);
        final baselineMs = watch.elapsedMilliseconds;
        final fullBytes = jsonEncode(serializePayload(full)).length;
        Object? row;
        if (plain != null || raw != null) {
          watch.reset();
          final compact = raw != null
              ? await worker.buildPrompt(
                  full,
                  rawCursorPlan: (raw: raw, useO200k: false),
                )
              : await worker.buildPrompt(
                  full,
                  cursorPlan: (history: plain!, useO200k: false),
                );
          final compactMs = watch.elapsedMilliseconds;
          final compactBytes = jsonEncode(
            serializePayload(full, cursorHistory: plain, rawCursorHistory: raw),
          ).length;
          final equal =
              serializeResult(compact).toString() ==
              serializeResult(baseline).toString();
          final omitted = plain?.omitted.count ?? raw!.omittedContents.length;
          row = {
            'mode': raw != null ? 'raw' : 'plain',
            'omitted_prefix': omitted,
            'tail': plain?.messages.length ?? raw!.tail.length,
            'kept': compact.messages.where((m) => m.isHistory).length,
            'prepare_ms': prepareMs,
            'prompt_ms': compactMs,
            'payload_code_units': compactBytes,
            'equal': equal,
          };
          expect(equal, isTrue);
          expect(
            compact.breakdown.historyInputTextCodeUnits,
            baseline.breakdown.historyInputTextCodeUnits,
          );
        }
        results['ctx_$contextSize'] = {
          'cursor': row ?? 'fallback',
          'prompt_ms': baselineMs,
          'payload_code_units': fullBytes,
        };
      }

      if (state != null) {
        watch.reset();
        final page = await ChatMessageStorageRepo(
          db,
        ).readPageBefore(state, position: null, limit: 20);
        results['opening_page'] = {
          'rows': page?.length,
          'text_units': page?.fold<int>(
            0,
            (sum, row) => sum + row.message.content.length,
          ),
          'ms': watch.elapsedMilliseconds,
          // Approximation of the opening list's own rejection rules.
          'unshowable': page?.where((row) {
            final m = row.message;
            final text = m.content.trim();
            return text.isEmpty ||
                m.isHidden ||
                m.isTyping ||
                m.isError ||
                RegExp(r'[[`]|\{\{|!\[', caseSensitive: false).hasMatch(text);
          }).length,
          'fully_plain': page?.where((row) {
            final text = row.message.content;
            return !RegExp(
              r'[<>`{}*_\[\]#|~!\\&]|https?://|^\s*(?:[-+]\s|\d+[.)]\s| {4}|\t)',
              caseSensitive: false,
              multiLine: true,
            ).hasMatch(text);
          }).length,
        };
      }
      // ignore: avoid_print
      print(
        jsonEncode({
          'messages': session.messages.length,
          'visible': visible,
          'text_code_units': textUnits,
          'largest_message': largest,
          'cursor_available': cursor != null,
          'load_ms': loadMs,
          'blockers': blockers,
          ...results,
        }),
      );
    },
    skip: path == null,
    timeout: const Timeout(Duration(minutes: 20)),
  );
}
