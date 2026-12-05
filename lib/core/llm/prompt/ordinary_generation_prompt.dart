import '../../db/app_db.dart';
import '../../models/chat_message.dart';
import '../prompt_isolate.dart';
import '../tokenizer.dart';
import 'ordinary_prompt_history_cursor.dart';
import 'prompt_build_stale_exception.dart';
import 'prompt_payload.dart';
import 'prompt_result.dart';

/// A prepared history source for the ordinary generation worker. Callers keep
/// their cancellation checkpoint between the source read and the worker launch.
final class OrdinaryGenerationPrompt {
  const OrdinaryGenerationPrompt._(this._cursor, this._read, this._useO200k);

  final OrdinaryPromptHistoryCursor _cursor;
  final OrdinaryPromptCursorRead _read;
  final bool _useO200k;

  static Future<OrdinaryGenerationPrompt?>? prepare({
    required bool ordinarySend,
    required ChatSession session,
    required PromptPayload payload,
    required AppDatabase Function() readDatabase,
    required bool Function() ownsTurn,
  }) {
    if (!cursorOrdinarySendPromptEnabled || !ordinarySend) return null;
    final database = readDatabase();
    final cursor = OrdinaryPromptHistoryCursor.forAppend(
      database: database,
      session: session,
      ownsSource: () => ownsTurn() && identical(readDatabase(), database),
    );
    if (cursor == null) return null;
    final useO200k = o200kBaseLoaded;
    return cursor
        .preparePromptRead(payload, useO200k: useO200k)
        .then(
          (read) => read == null
              ? null
              : OrdinaryGenerationPrompt._(cursor, read, useO200k),
        );
  }

  static Future<PromptResult> build(
    PromptPayload payload, {
    required bool ordinarySend,
    required OrdinaryGenerationPrompt? source,
  }) {
    final plain = source?._read.plain;
    final raw = source?._read.raw;
    return buildPromptInIsolate(
      payload,
      debugLabel: 'generation',
      boundedOrdinaryHistory: boundedOrdinarySendPromptEnabled && ordinarySend,
      cursorPlan: plain == null
          ? null
          : (history: plain, useO200k: source!._useO200k),
      rawCursorPlan: raw == null
          ? null
          : (raw: raw, useO200k: source!._useO200k),
    );
  }

  Future<void> ensureCurrent() async {
    if (!await _cursor.isCurrent()) {
      throw const PromptBuildStaleException(
        'Chat history changed while preparing the request.',
      );
    }
  }
}
