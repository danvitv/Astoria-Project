import '../../db/app_db.dart';
import '../../db/repositories/chat_message_storage_repo.dart';
import '../../db/repositories/chat_repo.dart';
import '../../models/chat_message.dart';
import '../context_calculator.dart';
import '../history_assembler.dart';
import '../history_trim.dart';
import '../tokenizer.dart';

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
  }) async {
    if (calculator.historyTrimMode != HistoryTrimMode.sliding ||
        (useO200k && !o200kBaseLoaded) ||
        !await isCurrent()) {
      return null;
    }

    final trim = calculator.startSlidingHistoryTrim(historyBudget);
    int? position;
    var sourceCount = 0;
    while (!trim.isComplete && sourceCount < _state.messageCount) {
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
