import '../../llm/game_time.dart';
import '../../models/ledger_raw_tracker_state.dart';
import '../../models/historical_message_window.dart';
import '../../models/tracker.dart';
import '../app_db.dart';
import 'chat_repo.dart';
import 'tracker_repo.dart';
import 'tracker_snapshot_repo.dart';

/// Ref-free snapshot-first Ledger reader for transaction-fenced canon reads.
///
/// It opens no transaction itself. Calls made inside an existing
/// [AppDatabase.transaction] use that transaction's database connection.
final class LedgerRawTrackerStateReader {
  LedgerRawTrackerStateReader(this.db)
    : _trackers = TrackerRepo(db),
      _snapshots = TrackerSnapshotRepo(db);

  final AppDatabase db;
  final TrackerRepo _trackers;
  final TrackerSnapshotRepo _snapshots;

  Future<LedgerRawTrackerState> read(
    String sessionId, {
    String? excludeSnapshotMessageId,
    HistoricalMessageWindow? historicalWindow,
  }) async {
    final snapshot = historicalWindow != null
        ? await _snapshots.getCommittedInWindow(sessionId, historicalWindow)
        : excludeSnapshotMessageId == null
        ? await _snapshots.getLatestCommitted(sessionId)
        : await _snapshots.getLatestCommittedExcludingMessage(
            sessionId,
            excludeSnapshotMessageId,
          );
    final controls = historicalWindow == null
        ? await _trackers.getLiveCanonControls(sessionId)
        : const <Tracker>[];
    final committed = snapshot?.trackers
        .where((tracker) => tracker.scope == 'ledger')
        .toList(growable: true);
    if (committed != null &&
        excludeSnapshotMessageId == null &&
        historicalWindow == null) {
      final chat = await ChatRepo(db).getById(sessionId);
      if (chat != null && chat.messages.isNotEmpty) {
        final selected = await _snapshots.getLatestCommittedForMessages(
          sessionId,
          chat.messages.where(
            (message) =>
                message.role == 'assistant' &&
                !message.isHidden &&
                !message.isError &&
                !message.isTyping,
          ),
          matches: (snapshot) =>
              GameTimeState.fromTrackers(
                snapshot.trackers.where((tracker) => tracker.scope == 'ledger'),
              ).format() !=
              null,
        );
        // Reconciliation owns the freshest general Ledger state, but story
        // time follows the selected transcript, never snapshot write order.
        final selectedClock = selected?.trackers.where(
          (tracker) =>
              tracker.scope == 'ledger' &&
              GameTimeState.trackerKeys.contains(tracker.name),
        );
        committed.removeWhere(
          (tracker) => GameTimeState.trackerKeys.contains(tracker.name),
        );
        if (selectedClock != null &&
            GameTimeState.fromTrackers(selectedClock).format() != null) {
          committed.addAll(selectedClock);
        } else {
          committed.addAll(await _trackers.getInitialGameTimeSeed(sessionId));
        }
      } else if (GameTimeState.fromTrackers(committed).format() == null) {
        // Legacy callers without a transcript have no selected anchor to
        // validate against; retain the existing missing-component fallback.
        final names = committed.map((tracker) => tracker.name).toSet();
        final liveClock = await _trackers.getCompleteGameTime(sessionId);
        committed.addAll(
          liveClock.where((tracker) => !names.contains(tracker.name)),
        );
      }
    }
    final bootstrap = snapshot == null
        ? await _trackers.getInitialGameTimeSeed(sessionId)
        : const <Tracker>[];
    return LedgerRawTrackerState(
      committedTrackers: committed ?? bootstrap,
      manualControls: controls,
    );
  }
}
