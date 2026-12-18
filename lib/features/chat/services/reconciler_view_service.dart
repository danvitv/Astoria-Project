import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/app_db.dart';
import '../../../core/db/repositories/ledger_debug_run_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_checkpoint_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart';
import '../../../core/db/repositories/tracker_snapshot_repo.dart';
import '../../../core/llm/studio_ledger_reconciliation.dart';
import '../../../core/models/chat_message.dart';
import '../../../core/state/db_provider.dart';
import 'ledger_recovery_chain.dart';

export '../../../core/db/repositories/ledger_debug_run_repo.dart'
    show LedgerDebugSummary;
export '../../../core/db/repositories/ledger_reconciliation_run_repo.dart'
    show ReconciliationCommitSummary;

enum ReconciliationRunViewStatus {
  unchecked,
  current,
  invalidated,
  stale,
  chainCorrupt,
}

typedef ReconcilerCursor = ({int createdAt, String id});
typedef ReconcilerPage<T> = ({List<T> rows, int remaining});
typedef ReconcilerDetailKey = ({String sessionId, String id});

final class ReconciliationRunView {
  ReconciliationRunView(
    this.row, {
    required ReconciliationRunIntegrity integrity,
    ReconcilerEvidenceView? evidence,
  }) : messageIds = _decodeMessageIds(row.anchorsJson),
       approximateOperations = _decodeOperations(row.opsAppliedJson),
       _ordinals = evidence?.messageOrdinals,
       status = integrity is! ReconciliationRunValid
           ? ReconciliationRunViewStatus.chainCorrupt
           : row.invalidationReason != null
           ? ReconciliationRunViewStatus.invalidated
           : evidence == null
           ? ReconciliationRunViewStatus.unchecked
           : evidence.logicalIds.contains(row.id)
           ? ReconciliationRunViewStatus.current
           : ReconciliationRunViewStatus.stale;

  final ReconciliationCommitSummary row;
  final List<String> messageIds;
  final List<String> approximateOperations;
  final ReconciliationRunViewStatus status;
  final Map<String, int>? _ordinals;

  bool get _hasCompleteOrdinals =>
      messageIds.isNotEmpty &&
      (_ordinals?.keys.isNotEmpty ?? false) &&
      messageIds.every(_ordinals!.containsKey);

  int? get firstMessageOrdinal =>
      _hasCompleteOrdinals ? _ordinals![messageIds.first] : null;
  int? get lastMessageOrdinal =>
      _hasCompleteOrdinals ? _ordinals![messageIds.last] : null;

  static List<String> _decodeMessageIds(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final anchor in decoded)
          if (anchor is Map && anchor['messageId'] is String)
            anchor['messageId'] as String,
      ];
    } catch (_) {
      return const [];
    }
  }

  static List<String> _decodeOperations(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is List
          ? decoded.whereType<String>().toList(growable: false)
          : const [];
    } catch (_) {
      return const [];
    }
  }
}

final class ReconcilerViewSnapshot {
  const ReconcilerViewSnapshot({
    required this.integrity,
    required this.commits,
    required this.debugRuns,
    required this.checkpoint,
  });

  final ReconciliationRunIntegrity integrity;
  final ReconcilerPage<ReconciliationCommitSummary> commits;
  final ReconcilerPage<LedgerDebugSummary> debugRuns;
  final LedgerReconciliationCheckpoint? checkpoint;
  bool get chainIsValid => integrity is ReconciliationRunValid;
}

/// Explicitly requested exact logical projection; not tied to visible pages.
final class ReconcilerEvidenceView {
  const ReconcilerEvidenceView({
    required this.integrity,
    required this.logicalIds,
    required this.messageOrdinals,
    required this.missingLedgerTarget,
    required this.regenerationTarget,
    this.reconciliationDue = false,
    this.missingLedgerChain = const [],
    this.readyLedgerEndpoint,
  });

  final ReconciliationRunIntegrity integrity;
  final Set<String> logicalIds;
  final Map<String, int> messageOrdinals;
  final ChatMessage? missingLedgerTarget;
  final ReconciliationCommitSummary? regenerationTarget;
  final bool reconciliationDue;
  final List<ChatMessage> missingLedgerChain;
  final ChatMessage? readyLedgerEndpoint;
}

class ReconcilerViewService {
  const ReconcilerViewService({
    required LedgerReconciliationRunRepo runRepo,
    required LedgerDebugRunRepo debugRepo,
    required LedgerReconciliationCheckpointRepo checkpointRepo,
    required TrackerSnapshotRepo snapshotRepo,
  }) : this._(runRepo, debugRepo, checkpointRepo, snapshotRepo);

  const ReconcilerViewService._(
    this._runRepo,
    this._debugRepo,
    this._checkpointRepo,
    this._snapshotRepo,
  );

  final LedgerReconciliationRunRepo _runRepo;
  final LedgerDebugRunRepo _debugRepo;
  final LedgerReconciliationCheckpointRepo _checkpointRepo;
  final TrackerSnapshotRepo _snapshotRepo;

  static const initialPageSize = 10;
  static const nextPageSize = 20;

  Future<ReconcilerViewSnapshot> load(String sessionId) async {
    final (integrity, commits) = await _runRepo.openCommitHistory(
      sessionId,
      limit: initialPageSize,
    );
    final debugRuns = await _debugRepo.reconciliationPage(
      sessionId,
      limit: initialPageSize,
    );
    final checkpoint = await _checkpointRepo.get(sessionId);
    return ReconcilerViewSnapshot(
      integrity: integrity,
      commits: commits,
      debugRuns: debugRuns,
      checkpoint: checkpoint,
    );
  }

  Future<ReconcilerPage<ReconciliationCommitSummary>> loadMoreCommits(
    String sessionId,
    ReconcilerCursor before,
  ) => _runRepo.commitPage(sessionId, before: before, limit: nextPageSize);

  Future<ReconcilerPage<LedgerDebugSummary>> loadMoreDebugRuns(
    String sessionId,
    ReconcilerCursor before,
  ) => _debugRepo.reconciliationPage(
    sessionId,
    before: before,
    limit: nextPageSize,
  );

  Future<LedgerDebugRunRow?> debugDetail(ReconcilerDetailKey key) =>
      _debugRepo.reconciliationDetail(key.sessionId, key.id);

  Future<ReconciliationEffectDetail?> effectDetail(ReconcilerDetailKey key) =>
      _runRepo.readEffectDetail(key.sessionId, key.id);

  Future<ReconcilerEvidenceView> loadEvidence(String sessionId) async {
    final (:audit, :messages) = await _runRepo.readSessionAuditWithTranscript(
      sessionId,
    );
    final checkpoint = await _checkpointRepo.get(sessionId);
    final transcript = [
      for (final message in messages)
        ChatMessage.fromJson(message as Map<String, dynamic>),
    ];
    final head = audit.logical.lastOrNull;
    final hasEffect =
        head != null && await _runRepo.hasEffect(sessionId, head.id);
    final endpoint = _nextEndpoint(
      transcript,
      checkpoint: checkpoint,
      previousEndMessageId: head?.endMessageId,
    );
    final endpointSnapshot = endpoint == null
        ? null
        : await _snapshotRepo.getByAnchor(
            sessionId: sessionId,
            messageId: endpoint.id,
            swipeId: endpoint.swipeId,
            agentSwipeId: endpoint.agentSwipeId,
          );
    return ReconcilerEvidenceView(
      integrity: audit.integrity,
      logicalIds: {for (final row in audit.logical) row.id},
      messageOrdinals: {
        for (final entry in transcript.indexed) entry.$2.id: entry.$1 + 1,
      },
      missingLedgerTarget: endpointSnapshot?.committed == true
          ? null
          : endpoint,
      reconciliationDue: endpoint != null,
      readyLedgerEndpoint: endpointSnapshot?.committed == true
          ? endpoint
          : null,
      missingLedgerChain:
          endpoint == null || endpointSnapshot?.committed == true
          ? const []
          : await readLedgerRecoveryChain(
              snapshots: _snapshotRepo,
              sessionId: sessionId,
              transcript: transcript,
              endpoint: endpoint,
            ),
      regenerationTarget: !hasEffect
          ? null
          : (
              id: head.id,
              ordinal: head.ordinal,
              createdAt: head.createdAt,
              anchorsJson: head.anchorsJson,
              opsAppliedJson: head.opsAppliedJson,
              rangeHash: head.rangeHash,
              chainHash: head.chainHash,
              invalidationReason: null,
            ),
    );
  }

  ChatMessage? _nextEndpoint(
    List<ChatMessage> messages, {
    required LedgerReconciliationCheckpoint? checkpoint,
    required String? previousEndMessageId,
  }) {
    final trigger = messages.reversed.where((message) {
      return message.role == 'assistant' &&
          !message.isError &&
          !message.isTyping &&
          !message.isHidden &&
          message.content.trim().isNotEmpty;
    }).firstOrNull;
    if (trigger == null) return null;
    final plan = const LedgerReconciliationPlanner().plan(
      messages: messages,
      currentAssistantMessageId: trigger.id,
      checkpoint: checkpoint,
      previousEndMessageId: previousEndMessageId,
    );
    return plan?.endMessage;
  }
}

final reconcilerViewServiceProvider = Provider<ReconcilerViewService>((ref) {
  return ReconcilerViewService(
    runRepo: ref.watch(ledgerReconciliationRunRepoProvider),
    debugRepo: ref.watch(ledgerDebugRunRepoProvider),
    checkpointRepo: ref.watch(ledgerReconciliationCheckpointRepoProvider),
    snapshotRepo: ref.watch(trackerSnapshotRepoProvider),
  );
});

final reconcilerViewProvider = FutureProvider.autoDispose
    .family<ReconcilerViewSnapshot, String>((ref, sessionId) {
      return ref.watch(reconcilerViewServiceProvider).load(sessionId);
    });

final reconcilerEvidenceProvider = FutureProvider.autoDispose
    .family<ReconcilerEvidenceView, String>((ref, sessionId) async {
      final service = ref.watch(reconcilerViewServiceProvider);
      // Reload whenever commit history is refreshed (automatic Ledger, sync,
      // and manual actions). Old logical IDs cannot classify a new page.
      await ref.watch(reconcilerViewProvider(sessionId).future);
      return service.loadEvidence(sessionId);
    });

final reconcilerDebugDetailProvider = FutureProvider.autoDispose
    .family<LedgerDebugRunRow?, ReconcilerDetailKey>((ref, key) {
      return ref.watch(reconcilerViewServiceProvider).debugDetail(key);
    });

final reconcilerEffectDetailProvider = FutureProvider.autoDispose
    .family<ReconciliationEffectDetail?, ReconcilerDetailKey>((ref, key) {
      return ref.watch(reconcilerViewServiceProvider).effectDetail(key);
    });
