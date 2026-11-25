import '../../db/app_db.dart';
import '../../db/repositories/chat_message_storage_repo.dart';
import '../../db/repositories/chat_repo.dart';
import '../../models/chat_message.dart';
import '../context_calculator.dart';
import '../history_assembler.dart';
import '../history_trim.dart';
import '../prompt_builder.dart';
import '../tokenizer.dart';
import '../prompt_worker_codec.dart' show serializeOrdinaryHistoryRow;
import 'bounded_prompt_history.dart';

/// One exact history read for the ordinary Send prompt worker.
final class OrdinaryPromptCursorRead {
  const OrdinaryPromptCursorRead.plain(BoundedPromptHistory this.plain)
    : raw = null;
  const OrdinaryPromptCursorRead.raw(RawCursorHistory this.raw) : plain = null;

  final BoundedPromptHistory? plain;
  final RawCursorHistory? raw;
}

/// Opens only against the exact row-backed snapshot returned by a fresh append.
/// This cursor is for the prompt window, not historical retrieval.
final class OrdinaryPromptHistoryCursor {
  OrdinaryPromptHistoryCursor._(
    this._database,
    this._session,
    this._state,
    this._ownsSource,
  ) : _storage = ChatMessageStorageRepo(_database);

  static OrdinaryPromptHistoryCursor? forAppend({
    required AppDatabase database,
    required ChatSession session,
    required bool Function() ownsSource,
  }) {
    if (!ownsSource()) return null;
    final state = ChatRepo.appendedStorageFor(database, session);
    if (state == null) return null;
    return OrdinaryPromptHistoryCursor._(database, session, state, ownsSource);
  }

  final AppDatabase _database;
  final ChatSession _session;
  final ChatMessageStorageRepo _storage;
  final ChatMessageStorageStateRow _state;
  final bool Function() _ownsSource;

  /// Recheck at request publication if further asynchronous work follows.
  Future<bool> isCurrent() async =>
      _ownsSource() &&
      await ChatRepo.isAppendedStorageCurrent(_database, _session) &&
      _ownsSource();

  /// Use the existing Send snapshot only to prove the injector didn't change
  /// it and to count the exact omitted UTF-16 units. The worker receives only
  /// the compiled SQLite tail. Do not page a whole transcript already in RAM.
  Future<BoundedPromptHistory?> preparePlainTail(
    PromptPayload payload, {
    required bool useO200k,
  }) async {
    final admitted = _admit(payload);
    if (admitted == null || admitted.needsTransform) return null;

    final original = admitted.original;
    const pageSize = ChatMessageStorageRepo.maxReadPage;
    var count = 0;
    var units = 0;
    for (final row in original) {
      if (row.isHidden || row.isTyping) continue;
      count++;
      units += row.content.length;
    }

    final api = payload.apiConfig;
    final calculator = ContextCalculator(
      contextSize: api.contextSize,
      maxTokens: api.maxTokens,
      reasoningHistoryCount: api.reasoningHistoryCount,
      excludeReasoningFromContextBudget: api.excludeReasoningFromContextBudget,
      historyTrimMode: api.historyTrimMode,
    );
    final messages = await readSlidingTail(
      calculator: calculator,
      // Actual trims only subtract static, lore and memory costs from this.
      historyBudget: calculator.safeContext,
      assemble: HistoryAssembler.assembleUnchangedMessage,
      useO200k: useO200k,
      maxPages: _state.messageCount >= 4 * pageSize ? 2 : 1,
    );
    if (messages == null || messages.length >= count) return null;
    return BoundedPromptHistory.fromPlainTail(
      messages: messages,
      omittedCount: count - messages.length,
      omittedTextCodeUnits:
          units -
          messages.fold(0, (sum, message) => sum + message.content.length),
    );
  }

  /// Picks the cheapest exact read for one ordinary Send. Plain text is
  /// compiled on this isolate; any visible row needing a history transform
  /// (macro, underscore emphasis, image block) makes the worker compile a raw
  /// tail instead. Null means the caller must use the full history.
  Future<OrdinaryPromptCursorRead?> preparePromptRead(
    PromptPayload payload, {
    required bool useO200k,
  }) async {
    final admitted = _admit(payload);
    if (admitted == null) return null;
    if (!admitted.needsTransform) {
      final plain = await preparePlainTail(payload, useO200k: useO200k);
      return plain == null ? null : OrdinaryPromptCursorRead.plain(plain);
    }
    final raw = await prepareRawTail(payload);
    return raw == null ? null : OrdinaryPromptCursorRead.raw(raw);
  }

  /// Reads the newest raw rows and proves they are exactly the snapshot's
  /// suffix. Their text is not transformed here.
  Future<RawCursorHistory?> prepareRawTail(PromptPayload payload) async {
    final admitted = _admit(payload);
    if (admitted == null) return null;
    final original = admitted.original;
    const pageSize = ChatMessageStorageRepo.maxReadPage;
    final chronological = <ChatMessage>[];
    int? position;
    var read = 0;
    final pages = _state.messageCount >= 4 * pageSize ? 2 : 1;
    for (var index = 0; index < pages; index++) {
      final rows = await _storage.readPageBefore(
        _state,
        position: position,
        limit: pageSize,
      );
      if (rows == null || rows.isEmpty || !_ownsSource()) return null;
      read += rows.length;
      if (read > _state.messageCount ||
          (rows.length < pageSize && read != _state.messageCount)) {
        return null;
      }
      // Each page is oldest→newest and older than every page read before.
      chronological.insertAll(0, rows.map((entry) => entry.message));
      position = rows.first.row.positionKey;
      if (read == _state.messageCount) break;
    }
    if (!await isCurrent()) return null;
    final offset = _state.messageCount - read;
    for (var i = 0; i < read; i++) {
      final row = chronological[i];
      final snapshotRow = original[offset + i];
      if (row.role != snapshotRow.role ||
          row.isHidden != snapshotRow.isHidden ||
          row.isTyping != snapshotRow.isTyping ||
          row.imageHidden != snapshotRow.imageHidden ||
          row.reasoning != snapshotRow.reasoning ||
          row.content != snapshotRow.content) {
        return null;
      }
    }
    return RawCursorHistory(
      // Only the fields the worker's history window reads cross the boundary.
      tail: [
        for (final row in chronological)
          ChatMessage.fromJson(serializeOrdinaryHistoryRow(row)),
      ],
      omittedContents: [
        for (var i = 0; i < offset; i++)
          if (!original[i].isHidden && !original[i].isTyping)
            original[i].content,
      ],
      tailIsWholeSource: offset == 0,
    );
  }

  /// Shared admission: a supported policy, this exact fresh append, and an
  /// injector-unchanged snapshot. Reports whether any visible row needs a
  /// history transform.
  ({List<ChatMessage> original, bool needsTransform})? _admit(
    PromptPayload payload,
  ) {
    const pageSize = ChatMessageStorageRepo.maxReadPage;
    if (!supportsCursorOrdinaryHistory(payload) ||
        payload.sessionId != _session.id ||
        payload.history.length != _state.messageCount ||
        _state.messageCount < 2 * pageSize ||
        !_ownsSource()) {
      return null;
    }
    final original = _session.messages;
    if (original.length != payload.history.length) return null;
    var needsTransform = false;
    for (var i = 0; i < original.length; i++) {
      final row = payload.history[i];
      if (!identical(row, original[i])) return null;
      if (row.isHidden || row.isTyping) continue;
      if (HistoryAssembler.canUseUnchangedContent(row.content)) continue;
      needsTransform = true;
    }
    return (original: original, needsTransform: needsTransform);
  }

  /// Returns only the chronological, compiled history suffix, not a complete
  /// prompt or its full-input statistics. A null result means the caller cannot
  /// use this read (unsupported policy, stale revision, or retired owner).
  ///
  /// [assemble] must use the compiler's frozen, order-independent per-message
  /// transforms and return null only for rows excluded before trimming. Do not
  /// call this before resolving history-dependent lore, injections, or the
  /// exact budget.
  /// [useO200k] must be the full compiler's tokenizer mode, fixed across pages.
  Future<List<PromptMessage>?> readSlidingTail({
    required ContextCalculator calculator,
    required int historyBudget,
    required PromptMessage? Function(ChatMessage message) assemble,
    required bool useO200k,
    int? maxPages,
  }) async {
    if (calculator.historyTrimMode != HistoryTrimMode.sliding ||
        (useO200k && !o200kBaseLoaded) ||
        !await isCurrent()) {
      return null;
    }

    final trim = calculator.startSlidingHistoryTrim(historyBudget);
    int? position;
    var sourceCount = 0;
    var pages = 0;
    while (!trim.isComplete && sourceCount < _state.messageCount) {
      if (maxPages != null && pages >= maxPages) return null;
      pages++;
      final page = await _storage.readPageBefore(
        _state,
        position: position,
        limit: ChatMessageStorageRepo.maxReadPage,
      );
      if (page == null || page.isEmpty || !_ownsSource()) return null;
      sourceCount += page.length;
      if (sourceCount > _state.messageCount ||
          (page.length < ChatMessageStorageRepo.maxReadPage &&
              sourceCount != _state.messageCount)) {
        return null;
      }
      position = page.first.row.positionKey;
      runWithTokenizerMode(useO200k, () {
        for (final row in page.reversed) {
          final message = assemble(row.message);
          if (message != null && !trim.addOlder(message)) break;
        }
      });
      if (!_ownsSource()) return null;
    }

    return await isCurrent() ? trim.keptHistory : null;
  }
}
