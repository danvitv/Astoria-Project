import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/app_db.dart';
import '../../../core/db/repositories/card_evolution_collector_run_repo.dart';
import '../../../core/db/repositories/card_evolution_observation_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart';
import '../../../core/db/repositories/llm_request_capture_repo.dart';
import '../../../core/models/card_evolution_observation.dart';
import '../../../core/state/db_provider.dart';

final class CollectorRunView {
  const CollectorRunView({
    required this.row,
    required this.exactCapture,
    required this.callEvents,
  });

  final CardEvolutionCollectorRunRow row;
  final ExactLlmPromptCapture? exactCapture;
  final List<LlmCallEventRow> callEvents;

  bool get canRetry => row.status == 'failed';
  bool get canRetryExact => row.status == 'failed' && exactCapture != null;

  String? get latestResponse {
    for (final event in callEvents.reversed) {
      if (event.responseText != null) return event.responseText;
    }
    return null;
  }

  LlmCallEventRow? get latestParserVerdict {
    for (final event in callEvents.reversed) {
      if (event.kind.startsWith('parser_')) return event;
    }
    return null;
  }
}

final class CollectorViewSnapshot {
  const CollectorViewSnapshot({
    required this.runPage,
    required this.observationPage,
    required this.completedCount,
    required this.blockingFailedRun,
  });

  final CollectorRunPage runPage;
  final CollectorObservationPage observationPage;
  final int completedCount;
  final CollectorBlockingFailure? blockingFailedRun;
}

typedef CollectorCadence = ({int pending, Map<String, int> startOrdinals});
typedef CollectorDetailKey = ({String sessionId, String id});

class CollectorViewService {
  const CollectorViewService({
    required CardEvolutionCollectorRunRepo collectorRepo,
    required CardEvolutionObservationRepo observationRepo,
    required LedgerReconciliationRunRepo reconciliationRepo,
    required LlmRequestCaptureRepo captureRepo,
  }) : this._(collectorRepo, observationRepo, reconciliationRepo, captureRepo);

  const CollectorViewService._(
    this._collectorRepo,
    this._observationRepo,
    this._reconciliationRepo,
    this._captureRepo,
  );

  final CardEvolutionCollectorRunRepo _collectorRepo;
  final CardEvolutionObservationRepo _observationRepo;
  final LedgerReconciliationRunRepo _reconciliationRepo;
  final LlmRequestCaptureRepo _captureRepo;

  Future<CollectorViewSnapshot> load(String sessionId) async {
    final (runs, observations, completed, blocker) = await (
      loadRuns(sessionId),
      loadObservations(sessionId),
      _collectorRepo.countCompleted(sessionId),
      _collectorRepo.readBlockingFailure(sessionId),
    ).wait;
    return CollectorViewSnapshot(
      runPage: runs,
      observationPage: observations,
      completedCount: completed,
      blockingFailedRun: blocker,
    );
  }

  Future<CollectorRunPage> loadRuns(String sessionId, {int? beforeOrdinal}) =>
      _collectorRepo.readPage(sessionId, beforeOrdinal: beforeOrdinal);

  Future<CollectorObservationPage> loadObservations(
    String sessionId, {
    CollectorObservationCursor? before,
  }) => _observationRepo.readCollectorPage(sessionId, before: before);

  /// Checking cadence is explicit: canonical chain/evidence validation is
  /// intentionally not part of the bounded first page or any detail lookup.
  Future<CollectorCadence> loadCadence(String sessionId) async {
    final runs = await _reconciliationRepo.readSession(sessionId);
    final pending = await _collectorRepo.countUnclaimedValidBatches(
      sessionId,
      validatedRuns: runs,
    );
    return (
      pending: pending,
      startOrdinals: Map<String, int>.unmodifiable({
        for (var i = collectorReconciliationBatchSize - 1; i < runs.length; i++)
          runs[i].id: runs[i - collectorReconciliationBatchSize + 1].ordinal,
      }),
    );
  }

  Future<CollectorRunView?> loadRunDetails(CollectorDetailKey key) async {
    final row = await _collectorRepo.getById(key.id);
    if (row == null || row.sessionId != key.sessionId) return null;
    final callId = row.lastCallId;
    if (callId == null) {
      return CollectorRunView(
        row: row,
        exactCapture: null,
        callEvents: const [],
      );
    }
    final (capture, events) = await (
      _captureRepo.exactPromptForCall(
        callId: callId,
        sessionId: row.sessionId,
        pipelineRunId: row.id,
        stage: 'card.collector',
      ),
      _captureRepo.callEventsForArtifact(row.sessionId, row.id),
    ).wait;
    return CollectorRunView(
      row: row,
      exactCapture: capture,
      callEvents: events,
    );
  }

  Future<CardEvolutionObservation?> loadObservationDetails(
    CollectorDetailKey key,
  ) => _observationRepo.findById(key.id, sessionId: key.sessionId);
}

final collectorViewServiceProvider = Provider<CollectorViewService>((ref) {
  return CollectorViewService(
    collectorRepo: ref.watch(cardEvolutionCollectorRunRepoProvider),
    observationRepo: ref.watch(cardEvolutionObservationRepoProvider),
    reconciliationRepo: ref.watch(ledgerReconciliationRunRepoProvider),
    captureRepo: ref.watch(llmRequestCaptureRepoProvider),
  );
});

final collectorViewProvider = FutureProvider.autoDispose
    .family<CollectorViewSnapshot, String>((ref, sessionId) {
      return ref.watch(collectorViewServiceProvider).load(sessionId);
    });

final collectorCadenceProvider = FutureProvider.autoDispose
    .family<CollectorCadence, String>((ref, sessionId) {
      ref.watch(collectorViewProvider(sessionId).future);
      return ref.watch(collectorViewServiceProvider).loadCadence(sessionId);
    }, retry: (_, _) => null);

final collectorRunDetailsProvider = FutureProvider.autoDispose
    .family<CollectorRunView?, CollectorDetailKey>((ref, key) {
      ref.watch(collectorViewProvider(key.sessionId).future);
      return ref.watch(collectorViewServiceProvider).loadRunDetails(key);
    }, retry: (_, _) => null);

final collectorObservationDetailsProvider = FutureProvider.autoDispose
    .family<CardEvolutionObservation?, CollectorDetailKey>((ref, key) {
      ref.watch(collectorViewProvider(key.sessionId).future);
      return ref
          .watch(collectorViewServiceProvider)
          .loadObservationDetails(key);
    }, retry: (_, _) => null);
