import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../utils/id_generator.dart';
import '../../utils/time_helpers.dart';
import '../app_db.dart';
import 'ledger_reconciliation_run_repo.dart';

final class CardEvolutionCollectorClaimOutcome {
  const CardEvolutionCollectorClaimOutcome(this.kind, [this.row]);

  final String kind;
  final CardEvolutionCollectorRunRow? row;

  bool get canRun => kind == 'claimed' || kind == 'existing';
}

const collectorReconciliationBatchSize = 3;

typedef CollectorRunSummary = ({
  String id,
  int ordinal,
  String status,
  String reconciliationRunId,
  int reconciliationRunOrdinal,
});

typedef CollectorRunPage = ({List<CollectorRunSummary> rows, int remaining});
typedef CollectorBlockingFailure = ({String id, int ordinal, String? code});

final class CardEvolutionCollectorBatch {
  CardEvolutionCollectorBatch(List<LedgerReconciliationSuccessfulRunRow> runs)
    : assert(runs.length == collectorReconciliationBatchSize),
      runs = List.unmodifiable(runs);

  final List<LedgerReconciliationSuccessfulRunRow> runs;

  LedgerReconciliationSuccessfulRunRow get first => runs.first;
  LedgerReconciliationSuccessfulRunRow get boundary => runs.last;

  String get rangeHash => sha256
      .convert(
        utf8.encode(
          runs.map((run) => '${run.id}\u001f${run.rangeHash}').join('\u001e'),
        ),
      )
      .toString();
}

/// Durable collector lease and completion journal. A valid empty observation
/// response is a completed run, so cadence remains stable across restarts.
class CardEvolutionCollectorRunRepo {
  CardEvolutionCollectorRunRepo(this.db);

  final AppDatabase db;

  /// Read-only audit history for Agent Ops, newest collector first.
  Future<List<CardEvolutionCollectorRunRow>> readSession(String sessionId) =>
      (db.select(db.cardEvolutionCollectorRuns)
            ..where((row) => row.sessionId.equals(sessionId))
            ..orderBy([
              (row) => OrderingTerm.desc(row.collectorOrdinal),
              (row) => OrderingTerm.desc(row.createdAt),
            ]))
          .get();

  /// The session/collector-ordinal unique key also defines the display order.
  /// Keep the count and slice on the same read snapshot.
  Future<CollectorRunPage> readPage(String sessionId, {int? beforeOrdinal}) =>
      db.transaction(() async {
        final table = db.cardEvolutionCollectorRuns;
        final query = db.selectOnly(table)
          ..addColumns([
            table.id,
            table.collectorOrdinal,
            table.status,
            table.reconciliationRunId,
            table.reconciliationRunOrdinal,
          ])
          ..where(
            table.sessionId.equals(sessionId) &
                (beforeOrdinal == null
                    ? const Constant(true)
                    : table.collectorOrdinal.isSmallerThanValue(beforeOrdinal)),
          )
          ..orderBy([OrderingTerm.desc(table.collectorOrdinal)])
          ..limit(10);
        final rows = await query
            .map<CollectorRunSummary>(
              (row) => (
                id: row.read(table.id)!,
                ordinal: row.read(table.collectorOrdinal)!,
                status: row.read(table.status)!,
                reconciliationRunId: row.read(table.reconciliationRunId)!,
                reconciliationRunOrdinal: row.read(
                  table.reconciliationRunOrdinal,
                )!,
              ),
            )
            .get();
        final remaining = rows.isEmpty
            ? 0
            : await _count(sessionId, beforeOrdinal: rows.last.ordinal);
        return (rows: rows, remaining: remaining);
      });

  Future<int> countCompleted(String sessionId) =>
      _count(sessionId, status: 'completed');

  Future<int> _count(String sessionId, {int? beforeOrdinal, String? status}) {
    final table = db.cardEvolutionCollectorRuns;
    final count = countAll();
    final query = db.selectOnly(table)
      ..addColumns([count])
      ..where(
        table.sessionId.equals(sessionId) &
            (beforeOrdinal == null
                ? const Constant(true)
                : table.collectorOrdinal.isSmallerThanValue(beforeOrdinal)) &
            (status == null
                ? const Constant(true)
                : table.status.equals(status)),
      );
    return query.map((row) => row.read(count)!).getSingle();
  }

  /// History pagination must not hide a failed run that blocks later batches.
  Future<CollectorBlockingFailure?> readBlockingFailure(String sessionId) {
    final table = db.cardEvolutionCollectorRuns;
    return (db.selectOnly(table)
          ..addColumns([table.id, table.collectorOrdinal, table.failureCode])
          ..where(
            table.sessionId.equals(sessionId) & table.status.equals('failed'),
          )
          ..orderBy([OrderingTerm.desc(table.collectorOrdinal)])
          ..limit(1))
        .map<CollectorBlockingFailure>(
          (row) => (
            id: row.read(table.id)!,
            ordinal: row.read(table.collectorOrdinal)!,
            code: row.read(table.failureCode),
          ),
        )
        .getSingleOrNull();
  }

  Future<CardEvolutionCollectorRunRow?> getById(String id) => (db.select(
    db.cardEvolutionCollectorRuns,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  Future<CardEvolutionCollectorClaimOutcome> claim({
    required LedgerReconciliationSuccessfulRunRow reconciliationRun,
    required String characterId,
    required String inputHash,
    required String ownerId,
    required int now,
    required int leaseSeconds,
    String? rangeHash,
  }) => db.transaction(() async {
    final existing =
        await (db.select(db.cardEvolutionCollectorRuns)..where(
              (row) =>
                  row.sessionId.equals(reconciliationRun.sessionId) &
                  row.reconciliationRunId.equals(reconciliationRun.id),
            ))
            .getSingleOrNull();
    if (existing != null) {
      if (existing.status == 'completed') {
        return CardEvolutionCollectorClaimOutcome('completed', existing);
      }
      if (existing.status == 'failed') {
        return CardEvolutionCollectorClaimOutcome('failed', existing);
      }
      if (existing.status == 'claimed' &&
          existing.leaseExpiresAt > now &&
          existing.ownerId != ownerId) {
        return const CardEvolutionCollectorClaimOutcome('busy');
      }
      if (existing.inputHash != inputHash && existing.leaseExpiresAt > now) {
        return const CardEvolutionCollectorClaimOutcome('staleInput');
      }
      final changed =
          await (db.update(db.cardEvolutionCollectorRuns)..where(
                (row) =>
                    row.id.equals(existing.id) & row.status.equals('claimed'),
              ))
              .write(
                CardEvolutionCollectorRunsCompanion(
                  ownerId: Value(ownerId),
                  leaseExpiresAt: Value(now + leaseSeconds),
                  status: const Value('claimed'),
                  inputHash: Value(inputHash),
                  failureCode: const Value(null),
                  failureDetail: const Value(null),
                  failedAt: const Value(null),
                ),
              );
      if (changed != 1) {
        return const CardEvolutionCollectorClaimOutcome('busy');
      }
      final row = await (db.select(
        db.cardEvolutionCollectorRuns,
      )..where((row) => row.id.equals(existing.id))).getSingle();
      return CardEvolutionCollectorClaimOutcome('existing', row);
    }

    final nextOrdinalRow = await db
        .customSelect(
          'SELECT COALESCE(MAX(collector_ordinal), 0) + 1 AS ordinal '
          'FROM card_evolution_collector_runs WHERE session_id = ?',
          variables: [Variable.withString(reconciliationRun.sessionId)],
        )
        .getSingle();
    final collectorOrdinal = nextOrdinalRow.read<int>('ordinal');
    final id = 'evolution-collector-${generateId()}';
    try {
      await db
          .into(db.cardEvolutionCollectorRuns)
          .insert(
            CardEvolutionCollectorRunsCompanion.insert(
              id: id,
              sessionId: reconciliationRun.sessionId,
              characterId: characterId,
              collectorOrdinal: collectorOrdinal,
              reconciliationRunId: reconciliationRun.id,
              reconciliationRunOrdinal: reconciliationRun.ordinal,
              reconciliationChainHash: reconciliationRun.chainHash,
              rangeHash: rangeHash ?? reconciliationRun.rangeHash,
              inputHash: inputHash,
              ownerId: ownerId,
              status: 'claimed',
              leaseExpiresAt: now + leaseSeconds,
              createdAt: now,
            ),
          );
    } catch (_) {
      return const CardEvolutionCollectorClaimOutcome('busy');
    }
    final row = await (db.select(
      db.cardEvolutionCollectorRuns,
    )..where((item) => item.id.equals(id))).getSingle();
    return CardEvolutionCollectorClaimOutcome('claimed', row);
  });

  Future<CardEvolutionCollectorClaimOutcome> claimFailed({
    required CardEvolutionCollectorRunRow expected,
    required String ownerId,
    required int now,
    required int leaseSeconds,
    String? rebuiltInputHash,
    String? rebuiltCharacterId,
  }) => db.transaction(() async {
    final id = expected.id;
    final existing = await getById(id);
    if (existing == null) {
      return const CardEvolutionCollectorClaimOutcome('notFound');
    }
    if (existing.status != 'failed') {
      return CardEvolutionCollectorClaimOutcome('notFailed', existing);
    }
    if (existing != expected) {
      // A different recovery may have claimed and failed again while this
      // invocation was preparing its snapshot or reading the old capture.
      return const CardEvolutionCollectorClaimOutcome('busy');
    }
    final changed =
        await (db.update(db.cardEvolutionCollectorRuns)
              ..where((row) => row.id.equals(id) & row.status.equals('failed')))
            .write(
              CardEvolutionCollectorRunsCompanion(
                ownerId: Value(ownerId),
                status: const Value('claimed'),
                leaseExpiresAt: Value(now + leaseSeconds),
                inputHash: rebuiltInputHash == null
                    ? const Value.absent()
                    : Value(rebuiltInputHash),
                characterId: rebuiltCharacterId == null
                    ? const Value.absent()
                    : Value(rebuiltCharacterId),
                failureCode: const Value(null),
                failureDetail: const Value(null),
                failedAt: const Value(null),
              ),
            );
    if (changed != 1) {
      return const CardEvolutionCollectorClaimOutcome('busy');
    }
    return CardEvolutionCollectorClaimOutcome('claimed', await getById(id));
  });

  Future<bool> complete({
    required String id,
    required String ownerId,
    required String modelOutputHash,
    required int now,
  }) async {
    final changed =
        await (db.update(db.cardEvolutionCollectorRuns)..where(
              (row) =>
                  row.id.equals(id) &
                  row.ownerId.equals(ownerId) &
                  row.status.equals('claimed') &
                  row.leaseExpiresAt.isBiggerThanValue(now),
            ))
            .write(
              CardEvolutionCollectorRunsCompanion(
                status: const Value('completed'),
                modelOutputHash: Value(modelOutputHash),
                completedAt: Value(now),
              ),
            );
    return changed == 1;
  }

  /// Commits observation effects and collector completion atomically. If a
  /// chat mutation removed the claimed collector while its model call was in
  /// flight, no effects are applied.
  Future<bool> completeWithEffects({
    required String id,
    required String ownerId,
    required String modelOutputHash,
    required int now,
    required Future<void> Function() applyEffects,
    Future<bool> Function()? validateEvidence,
    String? lastCallId,
  }) => db.transaction(() async {
    final claimed =
        await (db.select(db.cardEvolutionCollectorRuns)..where(
              (row) =>
                  row.id.equals(id) &
                  row.ownerId.equals(ownerId) &
                  row.status.equals('claimed') &
                  row.leaseExpiresAt.isBiggerThanValue(now),
            ))
            .getSingleOrNull();
    if (claimed == null) return false;
    if (validateEvidence != null && !await validateEvidence()) return false;
    await applyEffects();
    final changed =
        await (db.update(db.cardEvolutionCollectorRuns)..where(
              (row) =>
                  row.id.equals(id) &
                  row.ownerId.equals(ownerId) &
                  row.status.equals('claimed') &
                  row.leaseExpiresAt.isBiggerThanValue(now),
            ))
            .write(
              CardEvolutionCollectorRunsCompanion(
                status: const Value('completed'),
                modelOutputHash: Value(modelOutputHash),
                lastCallId: lastCallId == null
                    ? const Value.absent()
                    : Value(lastCallId),
                completedAt: Value(now),
              ),
            );
    if (changed != 1) {
      throw StateError('Collector claim changed in transaction');
    }
    return true;
  });

  Future<void> abandon({required String id, required String ownerId}) =>
      (db.delete(db.cardEvolutionCollectorRuns)..where(
            (row) =>
                row.id.equals(id) &
                row.ownerId.equals(ownerId) &
                row.status.equals('claimed'),
          ))
          .go();

  Future<bool> markFailed({
    required String id,
    required String ownerId,
    required int now,
    required String code,
    String? detail,
    String? callId,
  }) async {
    final changed =
        await (db.update(db.cardEvolutionCollectorRuns)..where(
              (row) =>
                  row.id.equals(id) &
                  row.ownerId.equals(ownerId) &
                  row.status.equals('claimed'),
            ))
            .write(
              CardEvolutionCollectorRunsCompanion(
                status: const Value('failed'),
                leaseExpiresAt: const Value(0),
                lastCallId: Value(callId),
                failureCode: Value(code),
                failureDetail: Value(detail),
                failedAt: Value(now),
              ),
            );
    return changed == 1;
  }

  Future<int> latestCompletedOrdinal(String sessionId) async {
    final row = await db
        .customSelect(
          'SELECT COALESCE(MAX(collector_ordinal), 0) AS ordinal '
          'FROM card_evolution_collector_runs '
          "WHERE session_id = ? AND status = 'completed'",
          variables: [Variable.withString(sessionId)],
        )
        .getSingle();
    return row.read<int>('ordinal');
  }

  Future<int> latestDeliveredWriterBoundary(String sessionId) async {
    final claims =
        await (db.select(db.cardEvolutionClaims)
              ..where((row) => row.sessionId.equals(sessionId))
              ..where((row) => row.status.equals('completed'))
              ..where((row) => row.predecessorRunOrdinal.isBiggerThanValue(0))
              ..orderBy([
                (row) => OrderingTerm.desc(row.predecessorRunOrdinal),
              ]))
            .get();
    for (final claim in claims) {
      final boundary =
          await (db.select(db.cardEvolutionCollectorRuns)
                ..where((row) => row.sessionId.equals(sessionId))
                ..where(
                  (row) =>
                      row.collectorOrdinal.equals(claim.predecessorRunOrdinal),
                )
                ..where((row) => row.status.equals('completed')))
              .getSingleOrNull();
      if (boundary != null &&
          boundary.reconciliationChainHash == claim.predecessorCursorHash) {
        return claim.predecessorRunOrdinal;
      }
    }
    return 0;
  }

  /// Missing non-overlapping batches from the valid logical reconciliation
  /// projection. One collector is anchored to each batch's final run.
  Future<List<CardEvolutionCollectorBatch>> pendingValidPairs(
    String sessionId, {
    LedgerReconciliationSuccessfulRunRow? currentRun,
  }) => db.transaction(() async {
    final runs = await _validOrLegacyRuns(sessionId, currentRun: currentRun);
    // Delayed jobs retain their exact committed source boundary. Validate the
    // journal against the WHOLE logical chain below (so later valid collectors
    // are not mistaken for corruption), but never process later batches here.
    final sourceIndex = currentRun == null
        ? runs.length - 1
        : runs.indexWhere(
            (run) =>
                run.id == currentRun.id &&
                run.chainHash == currentRun.chainHash &&
                run.sessionId == sessionId,
          );
    if (currentRun != null && sourceIndex < 0) return const [];
    final eligibleRunCount = sourceIndex + 1;
    final collectors = await (db.select(
      db.cardEvolutionCollectorRuns,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    final expectedBatches = <String, CardEvolutionCollectorBatch>{};
    for (
      var index = 0;
      index + collectorReconciliationBatchSize <= runs.length;
      index += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        runs.sublist(index, index + collectorReconciliationBatchSize),
      );
      expectedBatches[batch.boundary.id] = batch;
    }
    final incompatibleJournal = collectors.any((collector) {
      final batch = expectedBatches[collector.reconciliationRunId];
      return batch == null || collector.rangeHash != batch.rangeHash;
    });
    if (incompatibleJournal) {
      // Discovery is read-only. Never erase accepted observations/journal rows
      // as a side effect of a delayed or cancelled job. An incompatible journal
      // needs an explicit repair policy, not an automatic session-wide reset.
      throw StateError(
        'Collector journal is incompatible with the logical reconciliation chain; explicit recovery required',
      );
    }
    final completedByBoundary = {
      for (final row in collectors)
        if (row.status == 'completed') row.reconciliationRunId: row,
    };
    final batches = <CardEvolutionCollectorBatch>[];
    for (
      var index = 0;
      index + collectorReconciliationBatchSize <= eligibleRunCount;
      index += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        runs.sublist(index, index + collectorReconciliationBatchSize),
      );
      final boundary = batch.boundary;
      final completed = completedByBoundary[boundary.id];
      if (completed == null || completed.rangeHash != batch.rangeHash) {
        batches.add(batch);
      }
    }
    return batches;
  });

  /// Exact count of batches the Collector can start. Failed and live in-flight
  /// claims use their dedicated recovery paths. The caller must supply the
  /// validated logical chain, never physical counts or ordinal arithmetic.
  Future<int> countUnclaimedValidBatches(
    String sessionId, {
    required List<LedgerReconciliationSuccessfulRunRow> validatedRuns,
  }) async {
    if (validatedRuns.length < collectorReconciliationBatchSize) return 0;
    final table = db.cardEvolutionCollectorRuns;
    final now = currentTimestampSeconds();
    final claims =
        await (db.selectOnly(table)
              ..addColumns([table.reconciliationRunId, table.rangeHash])
              ..where(
                table.sessionId.equals(sessionId) &
                    (table.status.equals('claimed').not() |
                        table.leaseExpiresAt.isBiggerThanValue(now)),
              ))
            .get();
    final rangeByBoundary = {
      for (final claim in claims)
        claim.read(table.reconciliationRunId)!: claim.read(table.rangeHash)!,
    };
    var count = 0;
    for (
      var index = 0;
      index + collectorReconciliationBatchSize <= validatedRuns.length;
      index += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        validatedRuns.sublist(index, index + collectorReconciliationBatchSize),
      );
      if (rangeByBoundary[batch.boundary.id] != batch.rangeHash) count++;
    }
    return count;
  }

  /// Resolves collector boundaries back to their exact logical batches.
  Future<List<LedgerReconciliationSuccessfulRunRow>> runsForCollectors(
    String sessionId,
    List<CardEvolutionCollectorRunRow> collectors,
  ) async {
    if (collectors.isEmpty) return const [];
    final runs = await _validOrLegacyRuns(sessionId);
    final byBoundary = <String, CardEvolutionCollectorBatch>{};
    for (
      var index = 0;
      index + collectorReconciliationBatchSize <= runs.length;
      index += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        runs.sublist(index, index + collectorReconciliationBatchSize),
      );
      byBoundary[batch.boundary.id] = batch;
    }
    final result = <LedgerReconciliationSuccessfulRunRow>[];
    for (final collector in collectors) {
      final batch = byBoundary[collector.reconciliationRunId];
      if (batch == null ||
          batch.boundary.chainHash != collector.reconciliationChainHash ||
          batch.rangeHash != collector.rangeHash) {
        return const [];
      }
      result.addAll(batch.runs);
    }
    return result;
  }

  Future<List<LedgerReconciliationSuccessfulRunRow>> _validOrLegacyRuns(
    String sessionId, {
    LedgerReconciliationSuccessfulRunRow? currentRun,
  }) async {
    final runRepo = LedgerReconciliationRunRepo(db);
    final logical = await runRepo.readSession(sessionId);
    // Batching needs an authoritative predecessor. Never infer one from raw
    // rows when the canonical logical chain cannot be projected.
    return logical;
  }

  /// Exact [count] completed collectors ending at [boundary]. Gaps or claimed
  /// rows fail closed, so a writer never substitutes newer reconciliation data.
  Future<List<CardEvolutionCollectorRunRow>> completedBoundary(
    String sessionId,
    int boundary, {
    required int count,
  }) async {
    if (count <= 0 || boundary < count) return const [];
    final rows =
        await (db.select(db.cardEvolutionCollectorRuns)
              ..where((row) => row.sessionId.equals(sessionId))
              ..where(
                (row) => row.collectorOrdinal.isBetweenValues(
                  boundary - count + 1,
                  boundary,
                ),
              )
              ..where((row) => row.status.equals('completed'))
              ..orderBy([(row) => OrderingTerm.asc(row.collectorOrdinal)]))
            .get();
    if (rows.length != count ||
        rows.indexed.any(
          (entry) =>
              entry.$2.collectorOrdinal != boundary - count + 1 + entry.$1,
        )) {
      return const [];
    }
    return rows;
  }

  /// Transfers the completed collector journal and the delivered writer
  /// boundary it proves into a branch session, so the automated writer does
  /// not reset to zero and re-fire a duplicate card rewrite.
  ///
  /// A source collector is transferable when its boundary run was
  /// transferred and that boundary still ends a complete branch batch: the
  /// collector ordinal is the boundary ordinal divided by the batch size, so
  /// a journal whose cadence no longer aligns is left for re-collection
  /// instead of corrupting the lane. A native branch collector wins its
  /// ordinal; an incompatible native row fails the branch transaction
  /// because the collector lane would be wiped by the next batch read
  /// anyway.
  ///
  /// Completed writer claims follow their boundary collector: the cursor is
  /// re-keyed to the branch collector's chain hash. A branch claim already
  /// holding the same input hash wins. The caller owns the transaction.
  Future<void> copyForSessionBranch({
    required String fromSessionId,
    required String toSessionId,
    required String toCharacterId,
    required LedgerReconciliationBranchTransfer transfer,
  }) async {
    if (transfer.isEmpty) return;
    final branchRuns = await LedgerReconciliationRunRepo(
      db,
    ).readSession(toSessionId);
    final batchByBoundaryOrdinal = <int, CardEvolutionCollectorBatch>{};
    for (
      var index = 0;
      index + collectorReconciliationBatchSize <= branchRuns.length;
      index += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        branchRuns.sublist(index, index + collectorReconciliationBatchSize),
      );
      batchByBoundaryOrdinal[batch.boundary.ordinal] = batch;
    }
    final branchCollectorByOrdinal = {
      for (final row in await (db.select(
        db.cardEvolutionCollectorRuns,
      )..where((row) => row.sessionId.equals(toSessionId))).get())
        row.collectorOrdinal: row,
    };
    final boundaryBySourceOrdinal = <int, CardEvolutionCollectorRunRow>{};
    final sourceCollectors = await (db.select(
      db.cardEvolutionCollectorRuns,
    )..where((row) => row.sessionId.equals(fromSessionId))).get();
    for (final source in sourceCollectors) {
      if (source.status != 'completed') continue;
      final boundaryRun =
          transfer.branchRunBySourceId[source.reconciliationRunId];
      if (boundaryRun == null) continue;
      final batch = batchByBoundaryOrdinal[boundaryRun.ordinal];
      if (batch == null ||
          batch.boundary.id != boundaryRun.id ||
          boundaryRun.ordinal % collectorReconciliationBatchSize != 0) {
        continue;
      }
      final collectorOrdinal =
          boundaryRun.ordinal ~/ collectorReconciliationBatchSize;
      final native = branchCollectorByOrdinal[collectorOrdinal];
      if (native != null) {
        if (native.reconciliationRunId != batch.boundary.id ||
            native.reconciliationRunOrdinal != batch.boundary.ordinal ||
            native.reconciliationChainHash != batch.boundary.chainHash ||
            native.rangeHash != batch.rangeHash) {
          throw StateError(
            'native branch collector $collectorOrdinal is incompatible with '
            'the transferred batch',
          );
        }
        if (native.status == 'completed') {
          boundaryBySourceOrdinal[source.collectorOrdinal] = native;
        }
        continue;
      }
      final id = 'evolution-collector-${generateId()}';
      await db
          .into(db.cardEvolutionCollectorRuns)
          .insert(
            CardEvolutionCollectorRunsCompanion.insert(
              id: id,
              sessionId: toSessionId,
              characterId: toCharacterId,
              collectorOrdinal: collectorOrdinal,
              reconciliationRunId: batch.boundary.id,
              reconciliationRunOrdinal: batch.boundary.ordinal,
              reconciliationChainHash: batch.boundary.chainHash,
              rangeHash: batch.rangeHash,
              inputHash: source.inputHash,
              ownerId: 'cloud-sync',
              status: 'completed',
              leaseExpiresAt: 0,
              modelOutputHash: Value(source.modelOutputHash),
              lastCallId: Value(source.lastCallId),
              createdAt: source.createdAt,
              completedAt: Value(source.completedAt),
            ),
          );
      boundaryBySourceOrdinal[source.collectorOrdinal] = (await getById(id))!;
    }
    final sourceClaims = await (db.select(
      db.cardEvolutionClaims,
    )..where((row) => row.sessionId.equals(fromSessionId))).get();
    for (final source in sourceClaims) {
      if (source.status != 'completed' || source.predecessorRunOrdinal <= 0) {
        continue;
      }
      final boundary = boundaryBySourceOrdinal[source.predecessorRunOrdinal];
      if (boundary == null) continue;
      final existing =
          await (db.select(db.cardEvolutionClaims)..where(
                (row) =>
                    row.sessionId.equals(toSessionId) &
                    row.inputHash.equals(source.inputHash),
              ))
              .getSingleOrNull();
      if (existing != null) continue; // branch-native idempotency record wins
      await db
          .into(db.cardEvolutionClaims)
          .insert(
            CardEvolutionClaimsCompanion.insert(
              id: 'evolution-claim-${generateId()}',
              sessionId: toSessionId,
              characterId: toCharacterId,
              ownerId: source.ownerId,
              status: 'completed',
              leaseExpiresAt: 0,
              chatHistoryHash: source.chatHistoryHash,
              effectiveCanonIdentity: source.effectiveCanonIdentity,
              predecessorCursorHash: boundary.reconciliationChainHash,
              predecessorRunOrdinal: boundary.collectorOrdinal,
              inputHash: source.inputHash,
              selectedInputJson: Value(source.selectedInputJson),
              writerOptionsJson: Value(source.writerOptionsJson),
              rewriteJobId: Value(source.rewriteJobId),
              createdAt: source.createdAt,
              completedAt: Value(source.completedAt),
            ),
          );
    }
  }
}
