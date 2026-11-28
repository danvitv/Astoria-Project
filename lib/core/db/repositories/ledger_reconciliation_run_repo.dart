import 'dart:convert';

import 'package:drift/drift.dart';

import '../../models/chat_message.dart';
import '../../utils/cast_helpers.dart';
import '../app_db.dart';
import 'chat_message_storage_repo.dart';
import 'lorebook_use_manifest_repo.dart';
import 'reconciliation_state_delta_codec.dart';

/// A versioned, exact projection of one message variation.
final class ReconciliationAnchor {
  const ReconciliationAnchor({
    required this.messageId,
    required this.swipeId,
    required this.agentSwipeId,
    required this.role,
    required this.contentHash,
  });
  final String messageId;
  final int swipeId;
  final int agentSwipeId;
  final String role;
  final String contentHash;
  Map<String, dynamic> toJson() => {
    'messageId': messageId,
    'swipeId': swipeId,
    'agentSwipeId': agentSwipeId,
    'role': role,
    'contentHash': contentHash,
  };
}

/// An accepted immutable lorebook manifest, including its exact variation anchor.
final class AcceptedManifestRef {
  const AcceptedManifestRef({
    required this.acceptanceId,
    required this.sessionId,
    required this.messageId,
    required this.swipeId,
    required this.agentSwipeId,
    required this.manifestHash,
    required this.acceptedByUserMessageId,
  });
  final String acceptanceId;
  final String sessionId;
  final String messageId;
  final int swipeId;
  final int agentSwipeId;
  final String manifestHash;
  final String acceptedByUserMessageId;
  Map<String, dynamic> toJson() => {
    'acceptanceId': acceptanceId,
    'sessionId': sessionId,
    'messageId': messageId,
    'swipeId': swipeId,
    'agentSwipeId': agentSwipeId,
    'manifestHash': manifestHash,
    'acceptedByUserMessageId': acceptedByUserMessageId,
  };
}

final class LedgerReconciliationSessionAudit {
  const LedgerReconciliationSessionAudit({
    required this.physical,
    required this.logical,
    required this.invalidations,
    required this.integrity,
  });

  final List<LedgerReconciliationSuccessfulRunRow> physical;
  final List<LedgerReconciliationSuccessfulRunRow> logical;
  final List<LedgerReconciliationRunInvalidationRow> invalidations;
  final ReconciliationRunIntegrity integrity;
}

typedef ReconciliationCommitCursor = ({int createdAt, String id});

typedef ReconciliationCommitSummary = ({
  String id,
  int ordinal,
  int createdAt,
  String anchorsJson,
  String opsAppliedJson,
  String rangeHash,
  String chainHash,
  String? invalidationReason,
});

typedef ReconciliationEffectDetail = ({
  String beforeStateHash,
  String afterStateHash,
  String actualEffectsJson,
});

final class LedgerReconciliationRun {
  const LedgerReconciliationRun({
    required this.id,
    required this.sessionId,
    required this.ordinal,
    required this.anchors,
    required this.acceptedManifestRefs,
    required this.effectiveCanonStamp,
    required this.effectiveCanonRevision,
    required this.effectiveCanonHash,
    required this.canonicalResult,
    required this.predecessorChainHash,
    required this.contractVersion,
    required this.opsApplied,
    required this.createdAt,
  });
  final String id,
      sessionId,
      effectiveCanonStamp,
      effectiveCanonHash,
      predecessorChainHash;
  final int ordinal, effectiveCanonRevision, contractVersion, createdAt;
  final List<ReconciliationAnchor> anchors;
  final List<AcceptedManifestRef> acceptedManifestRefs;
  final Map<String, dynamic> canonicalResult;
  final List<String> opsApplied;
  ReconciliationAnchor get start => anchors.first;
  ReconciliationAnchor get end => anchors.last;
  String get anchorsJson =>
      _canonicalJson(anchors.map((a) => a.toJson()).toList());
  String get rangeHash => computeHash(anchorsJson);
  String get manifestsJson =>
      _canonicalJson(acceptedManifestRefs.map((a) => a.toJson()).toList());
  String get resultJson => _canonicalJson(canonicalResult);
  String get opsJson => _canonicalJson(opsApplied);
  String get contentHash => computeHash(
    _canonicalJson({
      'anchorSchemaVersion': 1,
      'sessionId': sessionId,
      'anchors': anchors.map((a) => a.toJson()).toList(),
      'rangeHash': rangeHash,
      'acceptedManifestRefs': acceptedManifestRefs
          .map((a) => a.toJson())
          .toList(),
      'effectiveCanonStamp': effectiveCanonStamp,
      'effectiveCanonRevision': effectiveCanonRevision,
      'effectiveCanonHash': effectiveCanonHash,
      'canonicalResult': canonicalResult,
      'cleanupOps': opsApplied,
      'contractVersion': contractVersion,
    }),
  );
  String get chainHash => computeHash(
    _canonicalJson({
      'sessionId': sessionId,
      'ordinal': ordinal,
      'predecessorChainHash': predecessorChainHash,
      'contentHash': contentHash,
    }),
  );
}

final class ReconciliationStateSnapshot {
  const ReconciliationStateSnapshot({
    required this.ledgerJson,
    required this.knowledgeJson,
  }) : _canonicalHash = null;

  // Both row lists must have passed canonical validation. Their exact JSON can
  // be framed in the same sorted key order without decoding/encoding it again.
  ReconciliationStateSnapshot._canonical({
    required this.ledgerJson,
    required this.knowledgeJson,
  }) : _canonicalHash = computeHash(
         '{"knowledge":$knowledgeJson,"ledger":$ledgerJson}',
       );

  /// Same trust as [captureState]: both row lists are already canonical text.
  /// Callers must have verified, or later verify, their hashes.
  static ReconciliationStateSnapshot canonicalSnapshot({
    required String ledgerJson,
    required String knowledgeJson,
  }) => ReconciliationStateSnapshot._canonical(
    ledgerJson: ledgerJson,
    knowledgeJson: knowledgeJson,
  );

  final String ledgerJson;
  final String knowledgeJson;
  final String? _canonicalHash;

  String get hash =>
      _canonicalHash ??
      computeHash(
        _canonicalJson({
          'ledger': jsonDecode(ledgerJson),
          'knowledge': jsonDecode(knowledgeJson),
        }),
      );
}

sealed class ReconciliationEffectValidation {
  const ReconciliationEffectValidation();
}

final class ReconciliationEffectValid extends ReconciliationEffectValidation {
  const ReconciliationEffectValid({required this.before, required this.after});

  final ReconciliationStateSnapshot before;
  final ReconciliationStateSnapshot after;
}

final class ReconciliationEffectInvalid extends ReconciliationEffectValidation {
  const ReconciliationEffectInvalid(this.reason);

  final String reason;
}

sealed class ReconciliationRunIntegrity {
  const ReconciliationRunIntegrity();
}

final class ReconciliationRunValid extends ReconciliationRunIntegrity {
  const ReconciliationRunValid();
}

final class ReconciliationRunMalformed extends ReconciliationRunIntegrity {
  const ReconciliationRunMalformed(this.reason);
  final String reason;
}

final class ReconciliationRunChainGap extends ReconciliationRunIntegrity {
  const ReconciliationRunChainGap(this.reason);
  final String reason;
}

final class ReconciliationRunConcurrencyConflict
    extends ReconciliationRunIntegrity {
  const ReconciliationRunConcurrencyConflict(this.reason);
  final String reason;
}

final class ReconciliationRunAppended extends ReconciliationRunIntegrity {
  const ReconciliationRunAppended();
}

final class ReconciliationRunIdempotent extends ReconciliationRunIntegrity {
  const ReconciliationRunIdempotent();
}

final class ReconciliationRunConflict extends ReconciliationRunIntegrity {
  const ReconciliationRunConflict(this.reason);
  final String reason;
}

sealed class ReconciliationHeadInvalidationOutcome {
  const ReconciliationHeadInvalidationOutcome();
}

final class ReconciliationHeadInvalidated
    extends ReconciliationHeadInvalidationOutcome {
  const ReconciliationHeadInvalidated();
}

final class ReconciliationHeadInvalidationConflict
    extends ReconciliationHeadInvalidationOutcome {
  const ReconciliationHeadInvalidationConflict(this.reason);

  final String reason;
}

/// One reconciliation run re-keyed from a source session into a branch.
final class LedgerReconciliationBranchRunCopy {
  const LedgerReconciliationBranchRunCopy({
    required this.source,
    required this.branch,
  });

  /// The source session's immutable row the copy was derived from.
  final LedgerReconciliationSuccessfulRunRow source;

  /// The durable branch row, with session-bound identities and hashes.
  final LedgerReconciliationSuccessfulRunRow branch;
}

/// The reconciliation prefix transferred into a branch session, in branch
/// ordinal order. Derived lanes (collectors, claims, observations) re-key
/// their references through this mapping.
final class LedgerReconciliationBranchTransfer {
  const LedgerReconciliationBranchTransfer(this.copiedRuns);

  final List<LedgerReconciliationBranchRunCopy> copiedRuns;

  bool get isEmpty => copiedRuns.isEmpty;

  /// Source run id -> transferred branch run row.
  Map<String, LedgerReconciliationSuccessfulRunRow> get branchRunBySourceId => {
    for (final copy in copiedRuns) copy.source.id: copy.branch,
  };

  /// Source run ordinal -> branch run ordinal.
  Map<int, int> get branchOrdinalBySourceOrdinal => {
    for (final copy in copiedRuns) copy.source.ordinal: copy.branch.ordinal,
  };
}

class LedgerReconciliationRunRepo {
  LedgerReconciliationRunRepo(this._db) : _syncSessionId = null;
  LedgerReconciliationRunRepo._withSyncEvidence(
    this._db,
    this._syncSessionId,
    this._syncMessages,
  );
  final AppDatabase _db;
  final String? _syncSessionId;
  Map<String, (int, Map<Object?, Object?>)>? _syncMessages;

  /// States reached while replaying published transitions, shared by the
  /// repositories of one connection. It is content-addressed: before use the
  /// remembered text is hashed again and compared with the immutable
  /// transition it claims to complete, so a replaced or cleared chain can only
  /// miss, never supply a state. It carries no transcript evidence.
  static final _replayMemo = Expando<_ReplayMemo>();

  /// Poisoning hook for the test that proves a wrong remembered state is
  /// discarded rather than returned.
  static void debugRememberReplayState(
    AppDatabase db, {
    required String sessionId,
    required int ordinal,
    required String ledgerJson,
    required String knowledgeJson,
  }) => (_replayMemo[db] ??= _ReplayMemo()).put(sessionId, ordinal, (
    ledgerJson: ledgerJson,
    knowledgeJson: knowledgeJson,
  ));

  /// A caller-owned import transaction may reuse only transcript evidence.
  /// Provenance is queried per run so newly merged acceptances are visible and
  /// large manifest payloads are never retained across runs. The scoped repo
  /// becomes unusable after the callback; no cache crosses a transaction.
  Future<T> withSyncEvidence<T>(
    String sessionId,
    Future<T> Function(LedgerReconciliationRunRepo repo) consume,
  ) async {
    final scoped = LedgerReconciliationRunRepo._withSyncEvidence(
      _db,
      sessionId,
      await _ReconciliationEvidence._loadMessages(_db, sessionId),
    );
    try {
      return await consume(scoped);
    } finally {
      scoped._syncMessages = null;
    }
  }

  Future<_ReconciliationEvidence> _evidenceForRun(
    LedgerReconciliationRun run,
  ) async {
    if (_syncSessionId == null) {
      return _ReconciliationEvidence.load(_db, run.sessionId);
    }
    if (_syncSessionId != run.sessionId || _syncMessages == null) {
      throw StateError('Reconciliation evidence escaped its import scope');
    }
    final manifests = <(String, int, int), String>{};
    final acceptances = <String, _ReconciliationAcceptanceEvidence>{};
    final manifestTable = _db.lorebookUseManifests;
    final acceptanceTable = _db.lorebookUseAcceptanceRecords;
    for (final ref in run.acceptedManifestRefs) {
      final manifest =
          await (_db.selectOnly(manifestTable)
                ..addColumns([manifestTable.manifestHash])
                ..where(
                  manifestTable.sessionId.equals(run.sessionId) &
                      manifestTable.messageId.equals(ref.messageId) &
                      manifestTable.swipeId.equals(ref.swipeId) &
                      manifestTable.agentSwipeId.equals(ref.agentSwipeId),
                ))
              .getSingleOrNull();
      if (manifest != null) {
        manifests[(ref.messageId, ref.swipeId, ref.agentSwipeId)] = manifest
            .read(manifestTable.manifestHash)!;
      }
      final acceptance =
          await (_db.selectOnly(acceptanceTable)
                ..addColumns([
                  acceptanceTable.sessionId,
                  acceptanceTable.messageId,
                  acceptanceTable.swipeId,
                  acceptanceTable.agentSwipeId,
                  acceptanceTable.acceptanceKind,
                  acceptanceTable.acceptedByUserMessageId,
                ])
                ..where(
                  acceptanceTable.sessionId.equals(run.sessionId) &
                      acceptanceTable.acceptanceId.equals(ref.acceptanceId),
                ))
              .getSingleOrNull();
      if (acceptance != null) {
        acceptances[ref.acceptanceId] = (
          sessionId: acceptance.read(acceptanceTable.sessionId)!,
          messageId: acceptance.read(acceptanceTable.messageId)!,
          swipeId: acceptance.read(acceptanceTable.swipeId)!,
          agentSwipeId: acceptance.read(acceptanceTable.agentSwipeId)!,
          acceptanceKind: acceptance.read(acceptanceTable.acceptanceKind)!,
          acceptedByUserMessageId: acceptance.read(
            acceptanceTable.acceptedByUserMessageId,
          ),
        );
      }
    }
    return _ReconciliationEvidence(
      messages: _syncMessages!,
      manifests: manifests,
      acceptances: acceptances,
    );
  }

  Future<bool> anchorsMatchSession(LedgerReconciliationRun run) =>
      _anchorsMatchSession(run);

  /// Content hashes bind a run to its session, but legacy branch copies could
  /// move the content-derived global id to another session. Keep the compact
  /// historical id when available and deterministically namespace collisions.
  Future<String> allocateId(String sessionId, String contentHash) async {
    final contentId = 'reconciliation-$contentHash';
    final occupied = await (_db.select(
      _db.ledgerReconciliationSuccessfulRuns,
    )..where((row) => row.id.equals(contentId))).getSingleOrNull();
    if (occupied == null || occupied.sessionId == sessionId) return contentId;
    return 'reconciliation-${computeHash('$sessionId\u001f$contentHash')}';
  }

  /// Caller owns the transaction. This method never opens a nested transaction.
  Future<ReconciliationRunIntegrity> append(LedgerReconciliationRun run) async {
    final valid = await _validate(run);
    if (valid is! ReconciliationRunValid) {
      return valid;
    }
    return _appendValidatedRun(run);
  }

  /// Restores physical history whose evidence was explicitly invalidated.
  /// Caller owns the transaction: the row and its invalidation must become
  /// durable together, so it can never enter the logical evidence projection.
  Future<ReconciliationRunIntegrity> restoreInvalidatedRun(
    LedgerReconciliationRun run,
    LedgerReconciliationRunInvalidationRow invalidation,
  ) async {
    if (invalidation.sessionId != run.sessionId ||
        invalidation.runId != run.id ||
        invalidation.causeMessageId.isEmpty ||
        invalidation.reason.isEmpty) {
      return const ReconciliationRunMalformed('invalid history invalidation');
    }
    final valid = _validateShape(run);
    if (valid is! ReconciliationRunValid) return valid;
    final result = await _appendValidatedRun(run);
    if (result is ReconciliationRunAppended ||
        result is ReconciliationRunIdempotent) {
      await _db
          .into(_db.ledgerReconciliationRunInvalidations)
          .insert(
            LedgerReconciliationRunInvalidationsCompanion.insert(
              sessionId: invalidation.sessionId,
              runId: invalidation.runId,
              causeMessageId: invalidation.causeMessageId,
              reason: invalidation.reason,
              createdAt: invalidation.createdAt,
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }
    return result;
  }

  Future<ReconciliationRunIntegrity> _appendValidatedRun(
    LedgerReconciliationRun run,
  ) async {
    final existing = await getByContentHash(run.sessionId, run.contentHash);
    if (existing != null) {
      return _same(existing, run)
          ? const ReconciliationRunIdempotent()
          : const ReconciliationRunConflict(
              'content hash replay differs from immutable full row',
            );
    }
    // Appending must retain the physical chain even when a prior run has been
    // invalidated; invalidation changes the read projection, never history.
    final head = await _physicalHead(run.sessionId);
    final expectedOrdinal = head == null ? 1 : head.ordinal + 1;
    final expectedPredecessor = head?.chainHash ?? '';
    if (run.ordinal != expectedOrdinal ||
        run.predecessorChainHash != expectedPredecessor) {
      return const ReconciliationRunConcurrencyConflict(
        'head changed or ordinal is not contiguous',
      );
    }
    try {
      await _db
          .into(_db.ledgerReconciliationSuccessfulRuns)
          .insert(
            LedgerReconciliationSuccessfulRunsCompanion.insert(
              id: run.id,
              sessionId: run.sessionId,
              ordinal: run.ordinal,
              startMessageId: run.start.messageId,
              startSwipeId: run.start.swipeId,
              startAgentSwipeId: run.start.agentSwipeId,
              endMessageId: run.end.messageId,
              endSwipeId: run.end.swipeId,
              endAgentSwipeId: run.end.agentSwipeId,
              anchorsJson: run.anchorsJson,
              rangeHash: run.rangeHash,
              acceptedManifestRefsJson: run.manifestsJson,
              effectiveCanonStamp: run.effectiveCanonStamp,
              effectiveCanonRevision: run.effectiveCanonRevision,
              effectiveCanonHash: run.effectiveCanonHash,
              canonicalResultJson: run.resultJson,
              contentHash: run.contentHash,
              predecessorChainHash: run.predecessorChainHash,
              chainHash: run.chainHash,
              contractVersion: run.contractVersion,
              opsAppliedJson: run.opsJson,
              createdAt: run.createdAt,
            ),
          );
      return const ReconciliationRunAppended();
    } catch (_) {
      final raced = await getByContentHash(run.sessionId, run.contentHash);
      return raced != null && _same(raced, run)
          ? const ReconciliationRunIdempotent()
          : const ReconciliationRunConcurrencyConflict(
              'immutable unique run identity conflict',
            );
    }
  }

  /// Caller owns the transaction. Allocates from the physical append head, not
  /// the invalidation-filtered read projection.
  Future<ReconciliationRunIntegrity> appendCandidate(
    LedgerReconciliationRun candidate,
  ) async {
    final existing = await getByContentHash(
      candidate.sessionId,
      candidate.contentHash,
    );
    final head = existing ?? await _physicalHead(candidate.sessionId);
    final replay = existing != null;
    final allocated = LedgerReconciliationRun(
      id: replay
          ? existing.id
          : await allocateId(candidate.sessionId, candidate.contentHash),
      sessionId: candidate.sessionId,
      ordinal: replay ? head!.ordinal : (head == null ? 1 : head.ordinal + 1),
      anchors: candidate.anchors,
      acceptedManifestRefs: candidate.acceptedManifestRefs,
      effectiveCanonStamp: candidate.effectiveCanonStamp,
      effectiveCanonRevision: candidate.effectiveCanonRevision,
      effectiveCanonHash: candidate.effectiveCanonHash,
      canonicalResult: candidate.canonicalResult,
      predecessorChainHash: replay
          ? head!.predecessorChainHash
          : head?.chainHash ?? '',
      contractVersion: candidate.contractVersion,
      opsApplied: candidate.opsApplied,
      createdAt: candidate.createdAt,
    );
    return append(allocated);
  }

  /// Exact variation acceptance only; selection evidence never becomes a ref.
  Future<List<AcceptedManifestRef>> readAcceptedManifestRefs({
    required String sessionId,
    required Iterable<ReconciliationAnchor> anchors,
  }) async {
    final refs = <AcceptedManifestRef>[];
    for (final anchor in anchors.where((item) => item.role == 'assistant')) {
      final acceptance =
          await (_db.select(_db.lorebookUseAcceptanceRecords)
                ..where((row) => row.sessionId.equals(sessionId))
                ..where((row) => row.messageId.equals(anchor.messageId))
                ..where((row) => row.swipeId.equals(anchor.swipeId))
                ..where((row) => row.agentSwipeId.equals(anchor.agentSwipeId))
                ..where((row) => row.acceptanceKind.equals('variation')))
              .getSingleOrNull();
      if (acceptance == null) continue;
      final manifest =
          await (_db.select(_db.lorebookUseManifests)
                ..where((row) => row.sessionId.equals(sessionId))
                ..where((row) => row.messageId.equals(anchor.messageId))
                ..where((row) => row.swipeId.equals(anchor.swipeId))
                ..where((row) => row.agentSwipeId.equals(anchor.agentSwipeId)))
              .getSingleOrNull();
      if (manifest == null || acceptance.acceptedByUserMessageId == null) {
        throw StateError('accepted variation provenance is incomplete');
      }
      if (!await _isAcceptingUser(
        sessionId: sessionId,
        assistantMessageId: anchor.messageId,
        userMessageId: acceptance.acceptedByUserMessageId!,
      )) {
        throw StateError('accepted variation provenance is incomplete');
      }
      refs.add(
        AcceptedManifestRef(
          acceptanceId: acceptance.acceptanceId,
          sessionId: sessionId,
          messageId: anchor.messageId,
          swipeId: anchor.swipeId,
          agentSwipeId: anchor.agentSwipeId,
          manifestHash: manifest.manifestHash,
          acceptedByUserMessageId: acceptance.acceptedByUserMessageId!,
        ),
      );
    }
    return refs;
  }

  Future<LedgerReconciliationSuccessfulRunRow?> getByContentHash(
    String sessionId,
    String contentHash,
  ) =>
      (_db.select(_db.ledgerReconciliationSuccessfulRuns)..where(
            (r) =>
                r.sessionId.equals(sessionId) &
                r.contentHash.equals(contentHash),
          ))
          .getSingleOrNull();
  Future<LedgerReconciliationSuccessfulRunRow?> _physicalHead(
    String sessionId,
  ) =>
      (_db.select(_db.ledgerReconciliationSuccessfulRuns)
            ..where((r) => r.sessionId.equals(sessionId))
            ..orderBy([(r) => OrderingTerm.desc(r.ordinal)])
            ..limit(1))
          .getSingleOrNull();

  /// Invalidates exactly the expected current logical head. The caller owns
  /// the transaction; no suffix inference or derived-state mutation occurs.
  Future<ReconciliationHeadInvalidationOutcome> invalidateLatestForReplacement({
    required String sessionId,
    required String expectedRunId,
    required String expectedChainHash,
    required int createdAt,
  }) async {
    final integrity = await validateChain(sessionId);
    if (integrity is! ReconciliationRunValid) {
      return const ReconciliationHeadInvalidationConflict(
        'reconciliation chain is invalid',
      );
    }
    final head = await getHead(sessionId);
    if (head == null ||
        head.id != expectedRunId ||
        head.chainHash != expectedChainHash) {
      return const ReconciliationHeadInvalidationConflict(
        'logical reconciliation head changed',
      );
    }
    final inserted = await _db
        .into(_db.ledgerReconciliationRunInvalidations)
        .insert(
          LedgerReconciliationRunInvalidationsCompanion.insert(
            sessionId: sessionId,
            runId: expectedRunId,
            causeMessageId: head.endMessageId,
            reason: 'latest_head_replaced',
            createdAt: createdAt,
          ),
          mode: InsertMode.insertOrIgnore,
        );
    if (inserted == 0) {
      return const ReconciliationHeadInvalidationConflict(
        'logical reconciliation head was already invalidated',
      );
    }
    return const ReconciliationHeadInvalidated();
  }

  /// Logically invalidates the first reconciliation whose immutable evidence
  /// references one of [messageIds], plus its already-written causal suffix.
  /// Trigger messages are not anchors, so deleting a trigger does not touch the
  /// completed range it caused.
  ///
  /// Caller owns the surrounding transaction.
  Future<List<String>> invalidateForMessageMutation({
    required String sessionId,
    required Set<String> messageIds,
    required String reason,
    required int createdAt,
  }) async {
    if (messageIds.isEmpty) return const [];
    final rows =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((row) => row.sessionId.equals(sessionId))
              ..orderBy([(row) => OrderingTerm.asc(row.ordinal)]))
            .get();
    final existingInvalidations = await (_db.select(
      _db.ledgerReconciliationRunInvalidations,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    final alreadyInvalidated = existingInvalidations
        .map((row) => row.runId)
        .toSet();
    var firstAffected = -1;
    for (var i = 0; i < rows.length; i++) {
      if (alreadyInvalidated.contains(rows[i].id)) continue;
      try {
        final anchors = _decodeAnchors(rows[i].anchorsJson);
        if (anchors.any((anchor) => messageIds.contains(anchor.messageId))) {
          firstAffected = i;
          break;
        }
      } catch (_) {
        // Malformed immutable history remains an integrity failure; mutation
        // invalidation must not disguise it.
        return const [];
      }
    }
    if (firstAffected < 0) return const [];
    final affected = rows.sublist(firstAffected);
    for (final row in affected) {
      await _db
          .into(_db.ledgerReconciliationRunInvalidations)
          .insert(
            LedgerReconciliationRunInvalidationsCompanion.insert(
              sessionId: sessionId,
              runId: row.id,
              causeMessageId: messageIds.first,
              reason: reason,
              createdAt: createdAt,
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }

    // Observations are aggregates rather than per-collector events, so a
    // suffix-only rollback cannot reliably subtract confirmations or
    // promotions derived from invalid evidence. Reset the derived collector
    // lane and rebuild it from the valid reconciliation backlog.
    final affectedIds = affected.map((row) => row.id).toSet();
    final validRunIds = rows.take(firstAffected).map((row) => row.id).toSet();
    final collectors = await (_db.select(
      _db.cardEvolutionCollectorRuns,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    final hasAffectedCollector = collectors.any(
      (row) => !validRunIds.contains(row.reconciliationRunId),
    );
    if (hasAffectedCollector) {
      await (_db.delete(
        _db.cardEvolutionCollectorRuns,
      )..where((row) => row.sessionId.equals(sessionId))).go();
      await (_db.delete(
        _db.cardEvolutionObservations,
      )..where((row) => row.sessionId.equals(sessionId))).go();
    }
    return affectedIds.toList(growable: false);
  }

  /// Rebuilds the transferable reconciliation prefix for a branched session.
  /// Run identities and hashes bind the session id, so source rows are never
  /// copied directly: accepted refs are re-keyed to branch acceptance ids
  /// and every hash is recomputed for the branch chain.
  ///
  /// The copied chain is a prefix: the first run whose anchors or accepted
  /// refs leave [messageIds] (the branch transcript) stops the transfer. The
  /// lorebook provenance for every copied ref is copied first through
  /// [LorebookUseManifestRepo], because appended runs validate their refs
  /// against the branch's durable provenance. Each copied run's exact effect
  /// is copied with it, re-validated against its own state.
  ///
  /// Returns null when the source has no transferable history, otherwise the
  /// transferred runs paired with their source rows so the caller can re-key
  /// derived collector, claim, and observation lanes. The caller owns the
  /// transaction; internal inconsistencies throw so a branch never commits
  /// half-transferred.
  Future<LedgerReconciliationBranchTransfer?> copyForSessionBranch({
    required String fromSessionId,
    required String toSessionId,
    required Set<String> messageIds,
  }) async {
    if (messageIds.isEmpty) return null;
    final rows = await readSession(fromSessionId);
    if (rows.isEmpty) return null;

    // Plan the copyable prefix first: provenance rows must exist before runs
    // append, because append validates refs against branch evidence.
    final planned = <_PlannedBranchRun>[];
    final refCoordinates = <(String, int, int)>{};
    final acceptanceIdMap = <String, String>{};
    for (final row in rows) {
      final anchors = _decodeAnchors(row.anchorsJson);
      final refs = _decodeRefs(row.acceptedManifestRefsJson);
      final retained =
          anchors.every((anchor) => messageIds.contains(anchor.messageId)) &&
          refs.every(
            (ref) =>
                messageIds.contains(ref.messageId) &&
                messageIds.contains(ref.acceptedByUserMessageId),
          );
      if (!retained) break;
      final newRefs = <AcceptedManifestRef>[];
      for (final ref in refs) {
        final acceptanceId = 'variation:$toSessionId:${ref.messageId}';
        acceptanceIdMap[ref.acceptanceId] = acceptanceId;
        refCoordinates.add((ref.messageId, ref.swipeId, ref.agentSwipeId));
        newRefs.add(
          AcceptedManifestRef(
            acceptanceId: acceptanceId,
            sessionId: toSessionId,
            messageId: ref.messageId,
            swipeId: ref.swipeId,
            agentSwipeId: ref.agentSwipeId,
            manifestHash: ref.manifestHash,
            acceptedByUserMessageId: ref.acceptedByUserMessageId,
          ),
        );
      }
      final result = jsonDecode(row.canonicalResultJson);
      final ops = jsonDecode(row.opsAppliedJson);
      if (result is! Map<Object?, Object?> || ops is! List) {
        throw StateError('source reconciliation run is malformed');
      }
      planned.add(
        _PlannedBranchRun(
          source: row,
          anchors: anchors,
          refs: newRefs,
          result: Map<String, dynamic>.from(result),
          ops: List<String>.from(ops),
        ),
      );
    }
    if (planned.isEmpty) return const LedgerReconciliationBranchTransfer([]);

    await LorebookUseManifestRepo(_db).copyForSessionBranch(
      fromSessionId: fromSessionId,
      toSessionId: toSessionId,
      coordinates: refCoordinates,
      acceptanceIdMap: acceptanceIdMap,
    );

    final head = await _physicalHead(toSessionId);
    var ordinal = head == null ? 1 : head.ordinal + 1;
    var predecessor = head?.chainHash ?? '';
    final copied = <LedgerReconciliationBranchRunCopy>[];
    for (final plan in planned) {
      final run = _withId(
        LedgerReconciliationRun(
          id: '',
          sessionId: toSessionId,
          ordinal: ordinal,
          anchors: plan.anchors,
          acceptedManifestRefs: plan.refs,
          effectiveCanonStamp: plan.source.effectiveCanonStamp,
          effectiveCanonRevision: plan.source.effectiveCanonRevision,
          effectiveCanonHash: plan.source.effectiveCanonHash,
          canonicalResult: plan.result,
          predecessorChainHash: predecessor,
          contractVersion: plan.source.contractVersion,
          opsApplied: plan.ops,
          createdAt: plan.source.createdAt,
        ),
        await allocateId(toSessionId, _contentHashOf(toSessionId, plan)),
      );
      final appended = await append(run);
      if (appended is! ReconciliationRunAppended &&
          appended is! ReconciliationRunIdempotent) {
        throw StateError(
          'branch reconciliation transfer failed: '
          '${_integrityReason(appended)}',
        );
      }
      final branch = await getByContentHash(toSessionId, run.contentHash);
      if (branch == null) {
        throw StateError('branch reconciliation transfer lost its head');
      }
      await _copyEffectForBranch(
        source: plan.source,
        branchRunId: branch.id,
        toSessionId: toSessionId,
      );
      copied.add(
        LedgerReconciliationBranchRunCopy(source: plan.source, branch: branch),
      );
      predecessor = branch.chainHash;
      ordinal = branch.ordinal + 1;
    }
    return LedgerReconciliationBranchTransfer(copied);
  }

  /// The content hash a planned run will carry in the branch session. The id
  /// is allocated from the content hash, which does not depend on the id.
  String _contentHashOf(String toSessionId, _PlannedBranchRun plan) =>
      LedgerReconciliationRun(
        id: '',
        sessionId: toSessionId,
        ordinal: 1,
        anchors: plan.anchors,
        acceptedManifestRefs: plan.refs,
        effectiveCanonStamp: plan.source.effectiveCanonStamp,
        effectiveCanonRevision: plan.source.effectiveCanonRevision,
        effectiveCanonHash: plan.source.effectiveCanonHash,
        canonicalResult: plan.result,
        predecessorChainHash: '',
        contractVersion: plan.source.contractVersion,
        opsApplied: plan.ops,
        createdAt: plan.source.createdAt,
      ).contentHash;

  Future<void> _copyEffectForBranch({
    required LedgerReconciliationSuccessfulRunRow source,
    required String branchRunId,
    required String toSessionId,
  }) async {
    final validation = await validateEffect(source);
    if (validation is! ReconciliationEffectValid) {
      throw StateError(
        'branch transfer requires a valid effect for run ${source.id}',
      );
    }
    final effect = (await readEffect(source.id))!;
    final existing = await readEffect(branchRunId);
    if (existing != null) {
      final same =
          existing.sessionId == toSessionId &&
          existing.beforeLedgerJson == effect.beforeLedgerJson &&
          existing.afterLedgerJson == effect.afterLedgerJson &&
          existing.beforeKnowledgeJson == effect.beforeKnowledgeJson &&
          existing.afterKnowledgeJson == effect.afterKnowledgeJson &&
          existing.actualEffectsJson == effect.actualEffectsJson &&
          existing.beforeStateHash == effect.beforeStateHash &&
          existing.afterStateHash == effect.afterStateHash &&
          existing.effectsHash == effect.effectsHash &&
          existing.createdAt == effect.createdAt;
      if (!same) {
        throw StateError('branch effect replay differs from the source effect');
      }
      return;
    }
    await _insertEffect(
      effect.copyWith(runId: branchRunId, sessionId: toSessionId),
      preferCompact: true,
    );
  }

  static LedgerReconciliationRun _withId(
    LedgerReconciliationRun run,
    String id,
  ) => LedgerReconciliationRun(
    id: id,
    sessionId: run.sessionId,
    ordinal: run.ordinal,
    anchors: run.anchors,
    acceptedManifestRefs: run.acceptedManifestRefs,
    effectiveCanonStamp: run.effectiveCanonStamp,
    effectiveCanonRevision: run.effectiveCanonRevision,
    effectiveCanonHash: run.effectiveCanonHash,
    canonicalResult: run.canonicalResult,
    predecessorChainHash: run.predecessorChainHash,
    contractVersion: run.contractVersion,
    opsApplied: run.opsApplied,
    createdAt: run.createdAt,
  );

  static String _integrityReason(ReconciliationRunIntegrity integrity) =>
      switch (integrity) {
        ReconciliationRunMalformed(reason: final reason) => reason,
        ReconciliationRunChainGap(reason: final reason) => reason,
        ReconciliationRunConcurrencyConflict(reason: final reason) => reason,
        ReconciliationRunConflict(reason: final reason) => reason,
        _ => integrity.runtimeType.toString(),
      };

  /// A head is authoritative only if the whole durable chain is canonical and
  /// the latest run remains valid in the public read projection.
  Future<LedgerReconciliationSuccessfulRunRow?> getHead(
    String sessionId,
  ) async {
    final rows = await readSession(sessionId);
    return rows.isEmpty ? null : rows.last;
  }

  /// Complete immutable history, including logically invalidated runs.
  ///
  /// Unlike [readSession], this audit view does not hide malformed, stale, or
  /// invalidated rows. Callers must pair it with [validateChain] and
  /// [readInvalidations] before presenting a run as current.
  Future<List<LedgerReconciliationSuccessfulRunRow>> readPhysicalSession(
    String sessionId,
  ) =>
      (_db.select(_db.ledgerReconciliationSuccessfulRuns)
            ..where((row) => row.sessionId.equals(sessionId))
            ..orderBy([(row) => OrderingTerm.asc(row.ordinal)]))
          .get();

  Future<List<LedgerReconciliationRunInvalidationRow>> readInvalidations(
    String sessionId,
  ) =>
      (_db.select(_db.ledgerReconciliationRunInvalidations)
            ..where((row) => row.sessionId.equals(sessionId))
            ..orderBy([
              (row) => OrderingTerm.asc(row.createdAt),
              (row) => OrderingTerm.asc(row.id),
            ]))
          .get();

  /// UI summaries, not evidence for authorizing a Ledger action.
  Future<({List<ReconciliationCommitSummary> rows, int remaining})> commitPage(
    String sessionId, {
    ReconciliationCommitCursor? before,
    required int limit,
  }) => _db.transaction(
    () => _commitPage(sessionId, before: before, limit: limit),
  );

  Future<({List<ReconciliationCommitSummary> rows, int remaining})> _commitPage(
    String sessionId, {
    ReconciliationCommitCursor? before,
    required int limit,
  }) async {
    final window =
        'FROM reconciliation_successful_runs AS r '
        'WHERE r.session_id = ? '
        '${before == null ? '' : 'AND (r.created_at, r.id) < (?, ?)'}';
    final variables = [
      Variable.withString(sessionId),
      if (before != null) ...[
        Variable.withInt(before.createdAt),
        Variable.withString(before.id),
      ],
    ];
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    final invalidations = _db.ledgerReconciliationRunInvalidations;
    final rows = await _db
        .customSelect(
          '''
      SELECT r.id, r.ordinal, r.created_at, r.anchors_json, r.ops_applied_json,
        r.range_hash, r.chain_hash, (
          SELECT i.reason FROM reconciliation_run_invalidations AS i
          WHERE i.session_id = r.session_id AND i.run_id = r.id
          ORDER BY i.id DESC LIMIT 1
        ) AS invalidation_reason
      $window ORDER BY r.created_at DESC, r.id DESC LIMIT ?
      ''',
          variables: [...variables, Variable.withInt(limit)],
          readsFrom: {runs, invalidations},
        )
        .map<ReconciliationCommitSummary>(
          (row) => (
            id: row.read<String>('id'),
            ordinal: row.read<int>('ordinal'),
            createdAt: row.read<int>('created_at'),
            anchorsJson: row.read<String>('anchors_json'),
            opsAppliedJson: row.read<String>('ops_applied_json'),
            rangeHash: row.read<String>('range_hash'),
            chainHash: row.read<String>('chain_hash'),
            invalidationReason: row.readNullable<String>('invalidation_reason'),
          ),
        )
        .get();
    final count = await _db
        .customSelect(
          'SELECT count(*) AS n $window',
          variables: variables,
          readsFrom: {runs},
        )
        .getSingle();
    return (rows: rows, remaining: count.read<int>('n') - rows.length);
  }

  Future<ReconciliationEffectDetail?> readEffectDetail(
    String sessionId,
    String runId,
  ) async {
    final table = _db.ledgerReconciliationEffects;
    final row =
        await (_db.selectOnly(table)
              ..addColumns([
                table.beforeStateHash,
                table.afterStateHash,
                table.actualEffectsJson,
              ])
              ..where(
                table.sessionId.equals(sessionId) & table.runId.equals(runId),
              ))
            .getSingleOrNull();
    return row == null
        ? null
        : (
            beforeStateHash: row.read(table.beforeStateHash)!,
            afterStateHash: row.read(table.afterStateHash)!,
            actualEffectsJson: row.read(table.actualEffectsJson)!,
          );
  }

  Future<bool> hasEffect(String sessionId, String runId) async {
    final table = _db.ledgerReconciliationEffects;
    return await (_db.selectOnly(table)
              ..addColumns([table.runId])
              ..where(
                table.sessionId.equals(sessionId) & table.runId.equals(runId),
              ))
            .getSingleOrNull() !=
        null;
  }

  Future<
    (
      ReconciliationRunIntegrity,
      ({List<ReconciliationCommitSummary> rows, int remaining}),
    )
  >
  openCommitHistory(String sessionId, {required int limit}) => _db.transaction(
    () async => (
      await _auditPhysicalHistory(sessionId),
      await _commitPage(sessionId, limit: limit),
    ),
  );

  /// The opening view audits the entire physical chain but doesn't hydrate
  /// the transcript. Keep the canonical validator and orphan-invalidation
  /// precedence identical to [readSessionAudit], reading runs in batches.
  Future<ReconciliationRunIntegrity> _auditPhysicalHistory(
    String sessionId,
  ) async {
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    final invalidations = _db.ledgerReconciliationRunInvalidations;
    final orphan = await _db
        .customSelect(
          '''
          SELECT 1 AS orphan FROM reconciliation_run_invalidations AS i
          WHERE i.session_id = ? AND NOT EXISTS (
            SELECT 1 FROM reconciliation_successful_runs AS r
            WHERE r.session_id = i.session_id AND r.id = i.run_id
          ) LIMIT 1
          ''',
          variables: [Variable.withString(sessionId)],
          readsFrom: {runs, invalidations},
        )
        .getSingleOrNull();
    if (orphan != null) return _unknownInvalidation;
    int? ordinal;
    var predecessor = '';
    const batchSize = 20;
    while (true) {
      final rows =
          await (_db.select(runs)
                ..where((r) => r.sessionId.equals(sessionId))
                ..where(
                  (r) => ordinal == null
                      ? const Constant(true)
                      : r.ordinal.isBiggerThanValue(ordinal),
                )
                ..orderBy([(r) => OrderingTerm.asc(r.ordinal)])
                ..limit(batchSize))
              .get();
      for (final row in rows) {
        if (!await _physicalRowFollows(row, (ordinal ?? 0) + 1, predecessor)) {
          return _nonCanonicalChain;
        }
        ordinal = row.ordinal;
        predecessor = row.chainHash;
      }
      if (rows.length < batchSize) return const ReconciliationRunValid();
    }
  }

  static const reconciliationCheckpointInterval = 16;

  Future<({bool isPublished, int stagedRuns, int totalRuns, bool hasEffects})>
  readReconciliationMigrationProgress(String sessionId) async {
    final row = await _db.customSelect('''
      SELECT coalesce(m.is_published, 0) AS published,
        coalesce(m.migrated_run_count, 0) AS staged,
        coalesce((SELECT ordinal FROM reconciliation_successful_runs
          WHERE session_id = ? ORDER BY ordinal DESC LIMIT 1), 0) AS total,
        EXISTS (SELECT 1 FROM ledger_reconciliation_effects
          WHERE session_id = ?) AS has_effects
      FROM (SELECT 1) LEFT JOIN reconciliation_state_storage_rows m
        ON m.session_id = ?
    ''', variables: List.generate(3, (_) => Variable(sessionId))).getSingle();
    return (
      isPublished: row.read<int>('published') != 0,
      stagedRuns: row.read<int>('staged'),
      totalRuns: row.read<int>('total'),
      hasEffects: row.read<int>('has_effects') != 0,
    );
  }

  /// Verifies without holding a transaction across the scan. The publication
  /// ticket is cancelled by any committed change to the verification inputs.
  /// [onVerified] runs outside the transaction, before the final fenced write.
  Future<bool> publishStagedReconciliation(
    String sessionId, {
    bool Function()? shouldPause,
    Future<void> Function()? onVerified,
  }) async {
    if (shouldPause?.call() == true) return false;
    final ticket = await _db.transaction(() async {
      await _db.customStatement('''
        INSERT OR REPLACE INTO reconciliation_publication_ticket
        VALUES (1, lower(hex(randomblob(16))))
      ''');
      return (await _db.customSelect('''
        SELECT token FROM reconciliation_publication_ticket WHERE singleton = 1
      ''').getSingle()).read<String>('token');
    });
    var published = false;
    try {
      final int? verified;
      try {
        verified = await _verifyStagedReconciliation(sessionId, shouldPause);
      } catch (_) {
        // A concurrent mutation may have produced mixed reads during the scan.
        if (await (_db.customSelect(
              '''
          SELECT token FROM reconciliation_publication_ticket
          WHERE singleton = 1 AND token = ?
        ''',
              variables: [Variable(ticket)],
            )).getSingleOrNull() ==
            null) {
          return false;
        }
        rethrow;
      }
      if (verified == null) return false;
      await onVerified?.call();
      if (shouldPause?.call() == true) return false;
      published = await _retireVerifiedReconciliation(
        sessionId,
        ticket,
        verified,
        shouldPause,
      );
      return published;
    } finally {
      if (!published) {
        await _db.customStatement(
          '''
        DELETE FROM reconciliation_publication_ticket
        WHERE singleton = 1 AND token = ?
      ''',
          [ticket],
        );
      }
    }
  }

  Future<int?> _verifyStagedReconciliation(
    String sessionId,
    bool Function()? shouldPause,
  ) async {
    final markers = _db.reconciliationStateStorageRows;
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    final marker = await (_db.select(
      markers,
    )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();
    if (marker == null || marker.isPublished) return null;
    if (marker.formatVersion != ReconciliationStateDeltaCodec.version ||
        marker.migratedRunCount == 0) {
      throw StateError('Invalid reconciliation staging marker');
    }
    final newest =
        await (_db.select(runs)
              ..where((t) => t.sessionId.equals(sessionId))
              ..orderBy([(t) => OrderingTerm.desc(t.ordinal)])
              ..limit(1))
            .getSingleOrNull();
    if (newest?.ordinal != marker.migratedRunCount) return null;
    var exactEffects = 0;
    ReconciliationStateSnapshot? previous;
    final transitions = _db.reconciliationStateTransitionRows;
    final checkpoints = _db.reconciliationStateCheckpointRows;
    for (var ordinal = 1; ordinal <= marker.migratedRunCount; ordinal++) {
      if (shouldPause?.call() == true) return null;
      final run =
          await (_db.select(runs)..where(
                (t) =>
                    t.sessionId.equals(sessionId) & t.ordinal.equals(ordinal),
              ))
              .getSingleOrNull();
      if (run == null) throw StateError('Missing staged reconciliation run');
      final original = await _readLegacyEffect(run.id);
      final transition =
          await (_db.select(transitions)..where(
                (t) =>
                    t.sessionId.equals(sessionId) &
                    t.runOrdinal.equals(ordinal),
              ))
              .getSingleOrNull();
      if (original == null && transition == null) {
        previous = null;
        continue;
      }
      final validation = validateEffectRow(run, original);
      if (validation is! ReconciliationEffectValid ||
          transition == null ||
          transition.runId != run.id ||
          transition.beforeStateHash != original!.beforeStateHash ||
          transition.afterStateHash != original.afterStateHash ||
          transition.effectsHash != original.effectsHash) {
        throw StateError('Reconciliation reconstruction differs from source');
      }
      final base = previous ?? validation.before;
      final checkpoint =
          await (_db.select(checkpoints)..where(
                (t) =>
                    t.sessionId.equals(sessionId) &
                    t.runOrdinal.equals(ordinal - 1),
              ))
              .getSingleOrNull();
      final needsCheckpoint =
          previous == null ||
          (ordinal - 1) % reconciliationCheckpointInterval == 0;
      if (needsCheckpoint != (checkpoint != null) ||
          checkpoint != null &&
              (checkpoint.ledgerJson != base.ledgerJson ||
                  checkpoint.knowledgeJson != base.knowledgeJson ||
                  checkpoint.stateHash != base.hash)) {
        throw StateError(
          'Staged reconciliation checkpoint differs from source',
        );
      }
      final before = ReconciliationStateDeltaCodec.apply(
        ledgerJson: base.ledgerJson,
        knowledgeJson: base.knowledgeJson,
        deltaJson: transition.bridgeDeltaJson,
      );
      final after = ReconciliationStateDeltaCodec.apply(
        ledgerJson: before.ledgerJson,
        knowledgeJson: before.knowledgeJson,
        deltaJson: transition.effectDeltaJson,
      );
      if (before.ledgerJson != validation.before.ledgerJson ||
          before.knowledgeJson != validation.before.knowledgeJson ||
          after.ledgerJson != validation.after.ledgerJson ||
          after.knowledgeJson != validation.after.knowledgeJson) {
        throw StateError('Reconciliation reconstruction differs from source');
      }
      previous = validation.after;
      exactEffects++;
    }
    return exactEffects == 0 ? null : exactEffects;
  }

  Future<bool> _retireVerifiedReconciliation(
    String sessionId,
    String ticket,
    int exactEffects,
    bool Function()? shouldPause,
  ) => _db.transaction(() async {
    if (shouldPause?.call() == true) return false;
    final markers = _db.reconciliationStateStorageRows;
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    // Check and consume the ticket in the first write. A separate read then
    // write would risk upgrading a stale SQLite snapshot on another handle.
    final flipped = await _db.customUpdate(
      '''
        UPDATE reconciliation_state_storage_rows SET is_published = 1
        WHERE session_id = ? AND is_published = 0 AND EXISTS (
          SELECT 1 FROM reconciliation_publication_ticket
          WHERE singleton = 1 AND token = ?
        )
      ''',
      variables: [Variable(sessionId), Variable(ticket)],
      updates: {markers},
      updateKind: UpdateKind.update,
    );
    if (flipped != 1) return false;
    final effects = _db.ledgerReconciliationEffects;
    final changed =
        await (_db.update(effects)..where(
              (t) =>
                  t.sessionId.equals(sessionId) &
                  t.runId.isInQuery(
                    _db.selectOnly(runs)
                      ..addColumns([runs.id])
                      ..where(runs.sessionId.equals(sessionId)),
                  ),
            ))
            .write(
              const LedgerReconciliationEffectsCompanion(
                beforeLedgerJson: Value('[]'),
                afterLedgerJson: Value('[]'),
                beforeKnowledgeJson: Value('[]'),
                afterKnowledgeJson: Value('[]'),
              ),
            );
    if (changed != exactEffects) {
      throw StateError('Reconciliation publication count changed');
    }
    return true;
  });

  /// Stages at most one effect for this session. The caller may pause between
  /// steps. This never publishes or modifies the legacy evidence.
  Future<bool> stageNextReconciliationEffect(String sessionId) async {
    final markers = _db.reconciliationStateStorageRows;
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    final transitions = _db.reconciliationStateTransitionRows;
    Future<ReconciliationStateStorageRow?> marker() => (_db.select(
      markers,
    )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();
    Future<LedgerReconciliationSuccessfulRunRow?> atOrdinal(int ordinal) =>
        (_db.select(runs)..where(
              (t) => t.sessionId.equals(sessionId) & t.ordinal.equals(ordinal),
            ))
            .getSingleOrNull();

    final observed = await marker();
    if (observed?.isPublished == true) return false;
    if (observed != null &&
        observed.formatVersion != ReconciliationStateDeltaCodec.version) {
      throw StateError('Unsupported reconciliation staging format');
    }
    final cursor = observed?.migratedRunCount ?? 0;
    final run = await atOrdinal(cursor + 1);
    if (run == null) return false;
    final effect = await _readLegacyEffect(run.id);
    final verified = validateEffectRow(run, effect);
    if (effect != null && verified is! ReconciliationEffectValid) {
      throw StateError('Cannot stage a run without an exact effect');
    }
    final previousRun = cursor == 0 ? null : await atOrdinal(cursor);
    final previous = previousRun == null
        ? null
        : await _readLegacyEffect(previousRun.id);
    if (previous != null && previous.sessionId != sessionId) {
      throw StateError('Reconciliation staging predecessor is missing');
    }
    final base = previous == null
        ? (verified is ReconciliationEffectValid ? verified.before : null)
        : ReconciliationStateSnapshot._canonical(
            ledgerJson: previous.afterLedgerJson,
            knowledgeJson: previous.afterKnowledgeJson,
          );

    String exactDelta(
      ReconciliationStateSnapshot from,
      ReconciliationStateSnapshot to,
    ) {
      final delta = ReconciliationStateDeltaCodec.encode(
        beforeLedgerJson: from.ledgerJson,
        afterLedgerJson: to.ledgerJson,
        beforeKnowledgeJson: from.knowledgeJson,
        afterKnowledgeJson: to.knowledgeJson,
      );
      final restored = ReconciliationStateDeltaCodec.apply(
        ledgerJson: from.ledgerJson,
        knowledgeJson: from.knowledgeJson,
        deltaJson: delta,
      );
      if (restored.ledgerJson != to.ledgerJson ||
          restored.knowledgeJson != to.knowledgeJson) {
        throw StateError('Reconciliation delta does not round-trip exactly');
      }
      return delta;
    }

    final bridge = verified is ReconciliationEffectValid
        ? exactDelta(base!, verified.before)
        : null;
    final delta = verified is ReconciliationEffectValid
        ? exactDelta(verified.before, verified.after)
        : null;
    return _db.transaction(() async {
      final sessions = _db.chatSessions;
      final session =
          await (_db.selectOnly(sessions)
                ..addColumns([sessions.sessionId])
                ..where(sessions.sessionId.equals(sessionId)))
              .getSingleOrNull();
      if (session == null ||
          await marker() != observed ||
          await atOrdinal(run.ordinal) != run ||
          await _readLegacyEffect(run.id) != effect) {
        throw StateError('Reconciliation staging source changed');
      }
      if (effect != null && previous != null) {
        final predecessor =
            await (_db.select(transitions)..where(
                  (t) =>
                      t.sessionId.equals(sessionId) &
                      t.runOrdinal.equals(cursor),
                ))
                .getSingleOrNull();
        if (predecessor?.runId != previous.runId ||
            predecessor?.afterStateHash != base!.hash ||
            previous.afterStateHash != base.hash) {
          throw StateError('Reconciliation staging predecessor changed');
        }
      }
      await _db
          .into(markers)
          .insertOnConflictUpdate(
            ReconciliationStateStorageRowsCompanion.insert(
              sessionId: sessionId,
              formatVersion: ReconciliationStateDeltaCodec.version,
              migratedRunCount: Value(run.ordinal),
              updatedAt: Value(run.createdAt),
            ),
          );
      if (effect == null) return true;
      final checkpointState = base!;
      if (previous == null || cursor % reconciliationCheckpointInterval == 0) {
        await _db
            .into(_db.reconciliationStateCheckpointRows)
            .insert(
              ReconciliationStateCheckpointRowsCompanion.insert(
                id: '$sessionId:$cursor',
                sessionId: sessionId,
                runOrdinal: cursor,
                ledgerJson: checkpointState.ledgerJson,
                knowledgeJson: checkpointState.knowledgeJson,
                stateHash: checkpointState.hash,
                createdAt: effect.createdAt,
              ),
            );
      }
      await _db
          .into(transitions)
          .insert(
            ReconciliationStateTransitionRowsCompanion.insert(
              runId: run.id,
              sessionId: sessionId,
              runOrdinal: run.ordinal,
              bridgeDeltaJson: bridge!,
              effectDeltaJson: delta!,
              beforeStateHash: effect.beforeStateHash,
              afterStateHash: effect.afterStateHash,
              effectsHash: effect.effectsHash,
              createdAt: effect.createdAt,
            ),
          );
      return true;
    });
  }

  Future<LedgerReconciliationEffectRow?> readEffect(String runId) =>
      _db.transaction(() => readEffectInSnapshot(runId));

  /// The caller must already hold a transaction covering the entire read.
  Future<LedgerReconciliationEffectRow?> readEffectInSnapshot(
    String runId, {
    int? replayByteLimit,
  }) async {
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    final storage = _db.reconciliationStateStorageRows;
    final published =
        await (_db.select(runs).join([
              innerJoin(storage, storage.sessionId.equalsExp(runs.sessionId)),
            ])..where(
              runs.id.equals(runId) &
                  storage.isPublished.equals(true) &
                  runs.ordinal.isSmallerOrEqual(storage.migratedRunCount),
            ))
            .getSingleOrNull();
    if (published == null) return _readLegacyEffect(runId);
    if (published.readTable(storage).formatVersion !=
        ReconciliationStateDeltaCodec.version) {
      throw StateError('Unsupported reconciliation storage format');
    }
    final run = published.readTable(runs);
    final physical = await _readLegacyEffect(runId);
    if (physical == null) return null;
    final transitions = _db.reconciliationStateTransitionRows;
    final transition =
        await (_db.selectOnly(transitions)
              ..addColumns([transitions.runId])
              ..where(transitions.runId.equals(runId)))
            .getSingleOrNull();
    // A late sync may supply the full effect of a historical gap.
    if (transition == null &&
        validateEffectRow(run, physical) is ReconciliationEffectValid) {
      return physical;
    }
    return _readCompactedEffect(
      run,
      physical: physical,
      replayByteLimit: replayByteLimit,
    );
  }

  Future<LedgerReconciliationEffectRow?> _readLegacyEffect(String runId) =>
      (_db.select(
        _db.ledgerReconciliationEffects,
      )..where((row) => row.runId.equals(runId))).getSingleOrNull();

  Future<LedgerReconciliationEffectRow?> _readCompactedEffect(
    LedgerReconciliationSuccessfulRunRow run, {
    LedgerReconciliationEffectRow? physical,
    int? replayByteLimit,
  }) async {
    if (replayByteLimit != null) {
      final args = [Variable(run.sessionId), Variable(run.ordinal)];
      final row = await _db
          .customSelect(
            '''
        WITH checkpoint AS (
          SELECT run_ordinal, octet_length(ledger_json) +
            octet_length(knowledge_json) AS bytes
          FROM reconciliation_state_checkpoint_rows
          WHERE session_id = ? AND run_ordinal < ? ORDER BY run_ordinal DESC LIMIT 1
        )
        SELECT checkpoint.bytes AS checkpoint_bytes, coalesce((SELECT max(
          max(octet_length(bridge_delta_json), octet_length(effect_delta_json)))
          FROM reconciliation_state_transition_rows WHERE session_id = ?
            AND run_ordinal > checkpoint.run_ordinal AND run_ordinal <= ?), 0)
          AS delta_bytes FROM checkpoint WHERE ? - checkpoint.run_ordinal <= ?
      ''',
            variables: [
              ...args,
              ...args,
              Variable(run.ordinal),
              Variable(reconciliationCheckpointInterval),
            ],
          )
          .getSingleOrNull();
      // A delta can contain both complete boundaries plus its envelope.
      if (row != null &&
          (row.read<int>('checkpoint_bytes') > replayByteLimit ||
              row.read<int>('delta_bytes') > 2 * replayByteLimit + 4096)) {
        throw const FormatException(
          'Reconciliation replay exceeds byte budget',
        );
      }
    }
    void admit(({String ledgerJson, String knowledgeJson}) state) {
      if (replayByteLimit != null &&
          utf8.encode(state.ledgerJson).length +
                  utf8.encode(state.knowledgeJson).length >
              replayByteLimit) {
        throw const FormatException('Reconciliation state exceeds byte budget');
      }
    }

    final table = _db.reconciliationStateCheckpointRows;
    final checkpoint =
        await (_db.select(table)
              ..where((row) => row.sessionId.equals(run.sessionId))
              ..where((row) => row.runOrdinal.isSmallerThanValue(run.ordinal))
              ..orderBy([(row) => OrderingTerm.desc(row.runOrdinal)])
              ..limit(1))
            .getSingleOrNull();
    if (checkpoint == null ||
        run.ordinal - checkpoint.runOrdinal >
            reconciliationCheckpointInterval) {
      throw StateError('Reconciliation checkpoint is missing or out of range');
    }
    var ledgerJson = checkpoint.ledgerJson;
    var knowledgeJson = checkpoint.knowledgeJson;
    if (_stateHash(ledgerJson, knowledgeJson) != checkpoint.stateHash) {
      throw StateError('Reconciliation checkpoint hash mismatch');
    }
    var baseOrdinal = checkpoint.runOrdinal;
    // Budgeted repair reads keep their exact checkpoint-to-effect byte bound.
    final memo = replayByteLimit == null
        ? (_replayMemo[_db] ??= _ReplayMemo())
        : null;
    final remembered = memo?.latestBefore(run.sessionId, run.ordinal);
    if (memo != null && remembered != null && remembered > baseOrdinal) {
      final anchor =
          await (_db.select(_db.reconciliationStateTransitionRows)..where(
                (t) =>
                    t.sessionId.equals(run.sessionId) &
                    t.runOrdinal.equals(remembered),
              ))
              .getSingleOrNull();
      final state = memo.state(run.sessionId, remembered)!;
      if (anchor != null &&
          _stateHash(state.ledgerJson, state.knowledgeJson) ==
              anchor.afterStateHash) {
        baseOrdinal = remembered;
        ledgerJson = state.ledgerJson;
        knowledgeJson = state.knowledgeJson;
      } else {
        memo.dropFrom(run.sessionId, remembered);
      }
    }
    final transitionTable = _db.reconciliationStateTransitionRows;
    Stream<ReconciliationStateTransitionRow> readTransitions() async* {
      if (replayByteLimit != null) {
        for (
          var ordinal = checkpoint.runOrdinal + 1;
          ordinal <= run.ordinal;
          ordinal++
        ) {
          final row =
              await (_db.select(transitionTable)..where(
                    (t) =>
                        t.sessionId.equals(run.sessionId) &
                        t.runOrdinal.equals(ordinal),
                  ))
                  .getSingleOrNull();
          if (row == null) {
            throw StateError('Reconciliation transition chain has a gap');
          }
          yield row;
        }
        return;
      }
      yield* Stream.fromIterable(
        await (_db.select(transitionTable)
              ..where(
                (row) =>
                    row.sessionId.equals(run.sessionId) &
                    row.runOrdinal.isBiggerThanValue(baseOrdinal) &
                    row.runOrdinal.isSmallerOrEqualValue(run.ordinal),
              )
              ..orderBy([(row) => OrderingTerm.asc(row.runOrdinal)]))
            .get(),
      );
    }

    var expectedOrdinal = baseOrdinal + 1;
    await for (final transition in readTransitions()) {
      if (transition.runOrdinal != expectedOrdinal++) {
        throw StateError('Reconciliation transition chain has a gap');
      }
      final bridged = ReconciliationStateDeltaCodec.apply(
        ledgerJson: ledgerJson,
        knowledgeJson: knowledgeJson,
        deltaJson: transition.bridgeDeltaJson,
      );
      admit(bridged);
      if (_stateHash(bridged.ledgerJson, bridged.knowledgeJson) !=
          transition.beforeStateHash) {
        throw StateError('Reconciliation bridge hash mismatch');
      }
      final after = ReconciliationStateDeltaCodec.apply(
        ledgerJson: bridged.ledgerJson,
        knowledgeJson: bridged.knowledgeJson,
        deltaJson: transition.effectDeltaJson,
      );
      admit(after);
      final afterHash = _stateHash(after.ledgerJson, after.knowledgeJson);
      if (afterHash != transition.afterStateHash) {
        throw StateError('Reconciliation effect hash mismatch');
      }
      ledgerJson = after.ledgerJson;
      knowledgeJson = after.knowledgeJson;
      memo?.put(run.sessionId, transition.runOrdinal, after);
      if (transition.runOrdinal == run.ordinal) {
        if (transition.runId != run.id) {
          throw StateError('Reconciliation transition belongs to another run');
        }
        final legacy = physical ?? await _readLegacyEffect(run.id);
        if (legacy == null ||
            legacy.sessionId != run.sessionId ||
            legacy.beforeStateHash != transition.beforeStateHash ||
            legacy.afterStateHash != transition.afterStateHash ||
            legacy.effectsHash != transition.effectsHash) {
          throw StateError('Compacted effect is not bound to its legacy proof');
        }
        final effect = LedgerReconciliationEffectRow(
          runId: legacy.runId,
          sessionId: legacy.sessionId,
          beforeLedgerJson: bridged.ledgerJson,
          afterLedgerJson: after.ledgerJson,
          beforeKnowledgeJson: bridged.knowledgeJson,
          afterKnowledgeJson: after.knowledgeJson,
          actualEffectsJson: legacy.actualEffectsJson,
          beforeStateHash: transition.beforeStateHash,
          afterStateHash: transition.afterStateHash,
          effectsHash: transition.effectsHash,
          createdAt: legacy.createdAt,
        );
        if (validateEffectRow(run, effect) is! ReconciliationEffectValid) {
          throw StateError('Reconstructed reconciliation effect is invalid');
        }
        return effect;
      }
    }
    throw StateError('Published reconciliation transition is missing');
  }

  String _stateHash(String ledgerJson, String knowledgeJson) => computeHash(
    _canonicalJson({
      'knowledge': jsonDecode(knowledgeJson),
      'ledger': jsonDecode(ledgerJson),
    }),
  );

  Future<List<LedgerReconciliationEffectRow>> readEffects(String sessionId) =>
      (_db.select(_db.ledgerReconciliationEffects)
            ..where((row) => row.sessionId.equals(sessionId))
            ..orderBy([
              (row) => OrderingTerm.asc(row.createdAt),
              (row) => OrderingTerm.asc(row.runId),
            ]))
          .get();

  Future<ReconciliationEffectValidation> validateEffect(
    LedgerReconciliationSuccessfulRunRow run,
  ) async => validateEffectRow(run, await readEffect(run.id));

  /// Validates an already-read effect without another database query. Callers
  /// reading for export must keep the run and effect in the same snapshot and
  /// enforce the record budget before decoding the stored states here.
  ReconciliationEffectValidation validateEffectRow(
    LedgerReconciliationSuccessfulRunRow run,
    LedgerReconciliationEffectRow? effect,
  ) {
    if (effect == null) {
      return const ReconciliationEffectInvalid('exact effect is unavailable');
    }
    if (effect.sessionId != run.sessionId || effect.runId != run.id) {
      return const ReconciliationEffectInvalid(
        'effect does not belong to the reconciliation run',
      );
    }
    try {
      final beforeLedger = _decodeCanonicalRowList(effect.beforeLedgerJson);
      final beforeKnowledge = _decodeCanonicalRowList(
        effect.beforeKnowledgeJson,
      );
      // Equal canonical text represents the same validated state. Reuse its
      // decoded rows, but still verify all stored hashes and the exact diff.
      final afterLedger = effect.afterLedgerJson == effect.beforeLedgerJson
          ? beforeLedger
          : _decodeCanonicalRowList(effect.afterLedgerJson);
      final afterKnowledge =
          effect.afterKnowledgeJson == effect.beforeKnowledgeJson
          ? beforeKnowledge
          : _decodeCanonicalRowList(effect.afterKnowledgeJson);
      final before = ReconciliationStateSnapshot._canonical(
        ledgerJson: effect.beforeLedgerJson,
        knowledgeJson: effect.beforeKnowledgeJson,
      );
      final after = ReconciliationStateSnapshot._canonical(
        ledgerJson: effect.afterLedgerJson,
        knowledgeJson: effect.afterKnowledgeJson,
      );
      final expectedEffects = _canonicalJson({
        'ledger': _diffRows(beforeLedger, afterLedger, identityKey: 'name'),
        'knowledge': _diffRows(
          beforeKnowledge,
          afterKnowledge,
          identityKey: 'id',
        ),
      });
      if (before.hash != effect.beforeStateHash ||
          after.hash != effect.afterStateHash ||
          effect.actualEffectsJson != expectedEffects ||
          effect.effectsHash != computeHash(expectedEffects)) {
        return const ReconciliationEffectInvalid(
          'effect integrity hashes do not match its state',
        );
      }
      return ReconciliationEffectValid(before: before, after: after);
    } catch (_) {
      return const ReconciliationEffectInvalid(
        'effect contains malformed state',
      );
    }
  }

  Future<bool> currentStateMatches(
    String sessionId,
    ReconciliationStateSnapshot expected,
  ) async => (await captureState(sessionId)).hash == expected.hash;

  /// Reconstructs the exact active message variations bound by [run].
  /// Returns null if the transcript, ordering, or selected variation changed.
  Future<List<ChatMessage>?> reconstructSelectedMessages(
    LedgerReconciliationSuccessfulRunRow run,
  ) async {
    try {
      final anchors = _decodeAnchors(run.anchorsJson);
      final session = await (_db.select(
        _db.chatSessions,
      )..where((row) => row.sessionId.equals(run.sessionId))).getSingleOrNull();
      if (session == null) return null;
      final messages = await ChatMessageStorageRepo(
        _db,
      ).loadMessagesBySessionId(run.sessionId);
      if (messages == null) return null;
      final selected = <ChatMessage>[];
      var previousIndex = -1;
      for (final anchor in anchors) {
        final index = messages.indexWhere(
          (message) => message.id == anchor.messageId,
        );
        if (index <= previousIndex) return null;
        previousIndex = index;
        final message = messages[index];
        if (message.role != anchor.role ||
            message.swipeId != anchor.swipeId ||
            message.agentSwipeId != anchor.agentSwipeId ||
            computeHash(message.content) != anchor.contentHash ||
            message.isHidden ||
            message.isError ||
            message.isTyping ||
            message.content.trim().isEmpty) {
          return null;
        }
        selected.add(message);
      }
      return List.unmodifiable(selected);
    } catch (_) {
      return null;
    }
  }

  /// Captures the complete reconciliation-owned state in canonical order.
  /// Caller may invoke this inside the reconciliation transaction.
  Future<ReconciliationStateSnapshot> captureState(String sessionId) async {
    final ledger =
        await (_db.select(_db.trackerRows)
              ..where((row) => row.sessionId.equals(sessionId))
              ..where((row) => row.scope.equals('ledger'))
              ..orderBy([(row) => OrderingTerm.asc(row.name)]))
            .get();
    final knowledge =
        await (_db.select(_db.characterKnowledgeFactRows)
              ..where((row) => row.chatSessionId.equals(sessionId))
              ..orderBy([(row) => OrderingTerm.asc(row.id)]))
            .get();
    return ReconciliationStateSnapshot(
      ledgerJson: _canonicalJson(ledger.map((row) => row.toJson()).toList()),
      knowledgeJson: _canonicalJson(
        knowledge.map((row) => row.toJson()).toList(),
      ),
    );
  }

  /// Persists exact effects once. Caller owns the surrounding transaction.
  Future<void> recordEffect({
    required String runId,
    required String sessionId,
    required ReconciliationStateSnapshot before,
    required ReconciliationStateSnapshot after,
    required int createdAt,
    bool preferCompact = false,
  }) async {
    final effectsJson = _canonicalJson({
      'ledger': _diffRows(
        jsonDecode(before.ledgerJson) as List,
        jsonDecode(after.ledgerJson) as List,
        identityKey: 'name',
      ),
      'knowledge': _diffRows(
        jsonDecode(before.knowledgeJson) as List,
        jsonDecode(after.knowledgeJson) as List,
        identityKey: 'id',
      ),
    });
    await _insertEffect(
      LedgerReconciliationEffectRow(
        runId: runId,
        sessionId: sessionId,
        beforeLedgerJson: before.ledgerJson,
        afterLedgerJson: after.ledgerJson,
        beforeKnowledgeJson: before.knowledgeJson,
        afterKnowledgeJson: after.knowledgeJson,
        actualEffectsJson: effectsJson,
        beforeStateHash: before.hash,
        afterStateHash: after.hash,
        effectsHash: computeHash(effectsJson),
        createdAt: createdAt,
      ),
      preferCompact: preferCompact,
    );
  }

  Future<void> _insertEffect(
    LedgerReconciliationEffectRow effect, {
    required bool preferCompact,
  }) async {
    if (!preferCompact) {
      await _db.into(_db.ledgerReconciliationEffects).insert(effect);
      return;
    }
    await _db.transaction(() async {
      if (!await _tryInsertCompactEffect(effect)) {
        await _db.into(_db.ledgerReconciliationEffects).insert(effect);
      }
    });
  }

  Future<bool> _tryInsertCompactEffect(
    LedgerReconciliationEffectRow effect,
  ) async {
    final sessionId = effect.sessionId;
    final markers = _db.reconciliationStateStorageRows;
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    final run =
        await (_db.select(runs)..where(
              (t) => t.id.equals(effect.runId) & t.sessionId.equals(sessionId),
            ))
            .getSingleOrNull();
    if (run == null) return false;
    final marker = await (_db.select(
      markers,
    )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();
    final cursor = run.ordinal - 1;
    if (marker == null
        ? cursor != 0
        : !marker.isPublished ||
              marker.formatVersion != ReconciliationStateDeltaCodec.version ||
              cursor < marker.migratedRunCount) {
      return false;
    }
    final validation = validateEffectRow(run, effect);
    if (validation is! ReconciliationEffectValid) return false;
    var base = validation.before;
    var checkpoint = true;
    if (marker != null &&
        cursor == marker.migratedRunCount &&
        cursor % reconciliationCheckpointInterval != 0) {
      // Only extend a contiguous compact chain. A gap (including a late full
      // effect or a legacy/cloud suffix) starts a fresh checkpoint instead.
      final transitions = _db.reconciliationStateTransitionRows;
      final previousTransition =
          await (_db.selectOnly(transitions)
                ..addColumns([transitions.runId])
                ..where(
                  transitions.sessionId.equals(sessionId) &
                      transitions.runOrdinal.equals(cursor),
                ))
              .getSingleOrNull();
      if (previousTransition != null) {
        final previous = await readEffectInSnapshot(
          previousTransition.read(transitions.runId)!,
        );
        if (previous != null) {
          base = ReconciliationStateSnapshot._canonical(
            ledgerJson: previous.afterLedgerJson,
            knowledgeJson: previous.afterKnowledgeJson,
          );
          checkpoint = false;
        }
      }
    }
    String? encode(
      ReconciliationStateSnapshot from,
      ReconciliationStateSnapshot to,
    ) {
      final encoded = ReconciliationStateDeltaCodec.encode(
        beforeLedgerJson: from.ledgerJson,
        afterLedgerJson: to.ledgerJson,
        beforeKnowledgeJson: from.knowledgeJson,
        afterKnowledgeJson: to.knowledgeJson,
      );
      final restored = ReconciliationStateDeltaCodec.apply(
        ledgerJson: from.ledgerJson,
        knowledgeJson: from.knowledgeJson,
        deltaJson: encoded,
      );
      return restored.ledgerJson == to.ledgerJson &&
              restored.knowledgeJson == to.knowledgeJson
          ? encoded
          : null;
    }

    final String? bridge;
    final String? delta;
    try {
      bridge = encode(base, validation.before);
      delta = encode(validation.before, validation.after);
    } on FormatException {
      return false;
    }
    if (bridge == null || delta == null) return false;
    // Do not emit compact data when it would store at least as much JSON as
    // the original. The next eligible run can restart from its own checkpoint.
    if (marker != null &&
        bridge.length +
                delta.length +
                (checkpoint
                    ? base.ledgerJson.length + base.knowledgeJson.length
                    : 0) >=
            effect.beforeLedgerJson.length +
                effect.afterLedgerJson.length +
                effect.beforeKnowledgeJson.length +
                effect.afterKnowledgeJson.length) {
      return false;
    }
    if (checkpoint) {
      await _db
          .into(_db.reconciliationStateCheckpointRows)
          .insert(
            ReconciliationStateCheckpointRowsCompanion.insert(
              id: '$sessionId:$cursor',
              sessionId: sessionId,
              runOrdinal: cursor,
              ledgerJson: base.ledgerJson,
              knowledgeJson: base.knowledgeJson,
              stateHash: base.hash,
              createdAt: effect.createdAt,
            ),
          );
    }
    await _db
        .into(_db.reconciliationStateTransitionRows)
        .insert(
          ReconciliationStateTransitionRowsCompanion.insert(
            runId: effect.runId,
            sessionId: sessionId,
            runOrdinal: run.ordinal,
            bridgeDeltaJson: bridge,
            effectDeltaJson: delta,
            beforeStateHash: effect.beforeStateHash,
            afterStateHash: effect.afterStateHash,
            effectsHash: effect.effectsHash,
            createdAt: effect.createdAt,
          ),
        );
    await _db
        .into(_db.ledgerReconciliationEffects)
        .insert(
          effect.copyWith(
            beforeLedgerJson: '[]',
            afterLedgerJson: '[]',
            beforeKnowledgeJson: '[]',
            afterKnowledgeJson: '[]',
          ),
        );
    await _db
        .into(markers)
        .insertOnConflictUpdate(
          ReconciliationStateStorageRowsCompanion.insert(
            sessionId: sessionId,
            formatVersion: ReconciliationStateDeltaCodec.version,
            isPublished: const Value(true),
            migratedRunCount: Value(run.ordinal),
            updatedAt: Value(effect.createdAt),
          ),
        );
    if (await readEffectInSnapshot(effect.runId) != effect) {
      throw StateError('New compact reconciliation effect differs from source');
    }
    return true;
  }

  Future<List<LedgerReconciliationSuccessfulRunRow>> readSession(
    String sessionId,
  ) async => (await readSessionAudit(sessionId)).logical;

  /// Stores cloud-verified compact evidence in a session that has no compact
  /// storage yet, mirroring exactly what a new local effect writes. Returns
  /// false before writing anything when the local session cannot carry it; the
  /// caller then keeps the full logical row. Caller owns the transaction.
  Future<bool> importCompactEffect({
    required LedgerReconciliationSuccessfulRunRow run,
    required LedgerReconciliationEffectRow effect,
    required String bridgeDeltaJson,
    required String effectDeltaJson,
    ({int ordinal, String ledgerJson, String knowledgeJson, String hash})?
    checkpoint,
  }) async {
    final sessionId = run.sessionId;
    if (run.id != effect.runId || sessionId != effect.sessionId) return false;
    if (validateEffectRow(run, effect) is! ReconciliationEffectValid) {
      throw StateError('Invalid reconciliation effect payload');
    }
    final markers = _db.reconciliationStateStorageRows;
    final transitions = _db.reconciliationStateTransitionRows;
    final checkpoints = _db.reconciliationStateCheckpointRows;
    final cursor = run.ordinal - 1;
    final marker = await (_db.select(
      markers,
    )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();
    // Only a fresh session or the exact continuation of its published chain.
    if (marker != null &&
        (!marker.isPublished ||
            marker.formatVersion != ReconciliationStateDeltaCodec.version ||
            marker.migratedRunCount != cursor)) {
      return false;
    }
    if (await (_db.select(transitions)..where(
                  (t) =>
                      t.runId.equals(run.id) |
                      (t.sessionId.equals(sessionId) &
                          t.runOrdinal.equals(run.ordinal)),
                ))
                .getSingleOrNull() !=
            null ||
        checkpoint != null &&
            (checkpoint.ordinal != cursor ||
                await (_db.select(checkpoints)..where(
                          (t) =>
                              t.sessionId.equals(sessionId) &
                              t.runOrdinal.equals(cursor),
                        ))
                        .getSingleOrNull() !=
                    null)) {
      return false;
    }
    if (checkpoint != null) {
      await _db
          .into(checkpoints)
          .insert(
            ReconciliationStateCheckpointRowsCompanion.insert(
              id: '$sessionId:$cursor',
              sessionId: sessionId,
              runOrdinal: cursor,
              ledgerJson: checkpoint.ledgerJson,
              knowledgeJson: checkpoint.knowledgeJson,
              stateHash: checkpoint.hash,
              createdAt: effect.createdAt,
            ),
          );
    }
    await _db
        .into(transitions)
        .insert(
          ReconciliationStateTransitionRowsCompanion.insert(
            runId: run.id,
            sessionId: sessionId,
            runOrdinal: run.ordinal,
            bridgeDeltaJson: bridgeDeltaJson,
            effectDeltaJson: effectDeltaJson,
            beforeStateHash: effect.beforeStateHash,
            afterStateHash: effect.afterStateHash,
            effectsHash: effect.effectsHash,
            createdAt: effect.createdAt,
          ),
        );
    await _db
        .into(_db.ledgerReconciliationEffects)
        .insert(
          effect.copyWith(
            beforeLedgerJson: '[]',
            afterLedgerJson: '[]',
            beforeKnowledgeJson: '[]',
            afterKnowledgeJson: '[]',
          ),
        );
    await _db
        .into(markers)
        .insertOnConflictUpdate(
          ReconciliationStateStorageRowsCompanion.insert(
            sessionId: sessionId,
            formatVersion: ReconciliationStateDeltaCodec.version,
            isPublished: const Value(true),
            migratedRunCount: Value(run.ordinal),
            updatedAt: Value(effect.createdAt),
          ),
        );
    if (await readEffectInSnapshot(run.id) != effect) {
      throw StateError('Imported compact reconciliation effect differs');
    }
    return true;
  }

  Future<LedgerReconciliationSessionAudit> readSessionAudit(String sessionId) =>
      _readSessionAudit(sessionId);

  /// Reads the exact audit and its transcript from one SQLite snapshot. Agent
  /// Ops also needs the transcript's ordinals and Ledger cadence; it must not
  /// fetch a second copy or show a target based on a different revision.
  Future<({LedgerReconciliationSessionAudit audit, List<Object?> messages})>
  readSessionAuditWithTranscript(String sessionId) => _db.transaction(() async {
    final messages =
        await ChatMessageStorageRepo(
          _db,
        ).loadRawMessagesBySessionId(sessionId) ??
        const <Object?>[];
    final audit = await _readSessionAudit(sessionId, messages: messages);
    return (audit: audit, messages: messages);
  });

  Future<LedgerReconciliationSessionAudit> _readSessionAudit(
    String sessionId, {
    List<Object?>? messages,
  }) async {
    final rows =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((r) => r.sessionId.equals(sessionId))
              ..orderBy([(r) => OrderingTerm.asc(r.ordinal)]))
            .get();
    final integrity = await _validateRows(rows);
    final invalidated = await (_db.select(
      _db.ledgerReconciliationRunInvalidations,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    final runIds = rows.map((row) => row.id).toSet();
    final validInvalidations = invalidated.every(
      (row) => runIds.contains(row.runId),
    );
    if (integrity is! ReconciliationRunValid || !validInvalidations) {
      return LedgerReconciliationSessionAudit(
        physical: rows,
        logical: const [],
        invalidations: invalidated,
        integrity: validInvalidations ? integrity : _unknownInvalidation,
      );
    }
    if (rows.isEmpty) {
      return LedgerReconciliationSessionAudit(
        physical: rows,
        logical: const [],
        invalidations: invalidated,
        integrity: integrity,
      );
    }
    final invalidatedIds = invalidated.map((row) => row.runId).toSet();
    final evidence = _syncSessionId == null
        ? await _ReconciliationEvidence.load(_db, sessionId, messages: messages)
        : null;
    final visible = <LedgerReconciliationSuccessfulRunRow>[];
    for (final row in rows) {
      if (invalidatedIds.contains(row.id)) continue;
      // Legacy databases may contain mutations made before production began
      // recording invalidations. Treat the first such stale row and its
      // physical suffix as logically unavailable without corrupting physical
      // hash-chain integrity. A later mutation records explicit suffix
      // invalidations, allowing newly appended valid rows to be visible again.
      if (!await _storedRowMatchesCurrentEvidence(row, evidence: evidence)) {
        break;
      }
      visible.add(row);
    }
    return LedgerReconciliationSessionAudit(
      physical: rows,
      logical: visible,
      invalidations: invalidated,
      integrity: integrity,
    );
  }

  Future<List<LedgerReconciliationCursorRow>> readCursors(
    String sessionId,
  ) async {
    final rows =
        await (_db.select(_db.ledgerReconciliationCursors)
              ..where((r) => r.sessionId.equals(sessionId))
              ..orderBy([(r) => OrderingTerm.asc(r.sequence)]))
            .get();
    if (rows.isEmpty) return rows;
    var predecessor = '';
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (row.sequence != i + 1 ||
          row.predecessorHash != predecessor ||
          !await _cursorEndpointMatches(row) ||
          row.cursorHash !=
              computeHash(
                _canonicalJson({
                  'sessionId': row.sessionId,
                  'sequence': row.sequence,
                  'predecessorHash': row.predecessorHash,
                  'throughRunId': row.throughRunId,
                  'throughRunOrdinal': row.throughRunOrdinal,
                  'throughRunChainHash': row.throughRunChainHash,
                }),
              )) {
        return <LedgerReconciliationCursorRow>[];
      }
      predecessor = row.cursorHash;
    }
    return rows;
  }

  Future<bool> _cursorEndpointMatches(
    LedgerReconciliationCursorRow cursor,
  ) async {
    final run =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((row) => row.id.equals(cursor.throughRunId))
              ..where((row) => row.sessionId.equals(cursor.sessionId)))
            .getSingleOrNull();
    if (run == null ||
        run.ordinal != cursor.throughRunOrdinal ||
        run.chainHash != cursor.throughRunChainHash) {
      return false;
    }
    final invalidation =
        await (_db.select(_db.ledgerReconciliationRunInvalidations)
              ..where((row) => row.sessionId.equals(cursor.sessionId))
              ..where((row) => row.runId.equals(cursor.throughRunId))
              ..limit(1))
            .getSingleOrNull();
    return invalidation == null;
  }

  Future<ReconciliationRunIntegrity> validateChain(String sessionId) async {
    final rows =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((r) => r.sessionId.equals(sessionId))
              ..orderBy([(r) => OrderingTerm.asc(r.ordinal)]))
            .get();
    return _validateRows(rows);
  }

  Future<ReconciliationRunIntegrity> _validateRows(
    List<LedgerReconciliationSuccessfulRunRow> rows,
  ) async {
    var predecessor = '';
    for (var i = 0; i < rows.length; i++) {
      final row = rows[i];
      if (!await _physicalRowFollows(row, i + 1, predecessor)) {
        return _nonCanonicalChain;
      }
      predecessor = row.chainHash;
    }
    return const ReconciliationRunValid();
  }

  static const _unknownInvalidation = ReconciliationRunChainGap(
    'invalidation references an unknown reconciliation run',
  );
  static const _nonCanonicalChain = ReconciliationRunChainGap(
    'non-canonical reconciliation chain',
  );

  Future<bool> _physicalRowFollows(
    LedgerReconciliationSuccessfulRunRow row,
    int expectedOrdinal,
    String predecessor,
  ) async =>
      row.ordinal == expectedOrdinal &&
      row.predecessorChainHash == predecessor &&
      await _isCanonicalRunRow(row);

  Future<ReconciliationRunIntegrity> _validate(
    LedgerReconciliationRun run,
  ) async {
    final shape = _validateShape(run);
    if (shape is! ReconciliationRunValid) return shape;
    final evidence = await _evidenceForRun(run);
    if (!_anchorsMatchEvidence(run, evidence)) {
      return const ReconciliationRunMalformed(
        'message anchors do not match the current transcript',
      );
    }
    if (!_refsMatchEvidence(run, evidence)) {
      return const ReconciliationRunMalformed(
        'accepted manifests do not match durable provenance',
      );
    }
    return const ReconciliationRunValid();
  }

  ReconciliationRunIntegrity _validateShape(LedgerReconciliationRun run) {
    final malformedReason = switch (run) {
      LedgerReconciliationRun(id: '') => 'run ID is empty',
      LedgerReconciliationRun(sessionId: '') => 'session ID is empty',
      LedgerReconciliationRun(ordinal: <= 0) => 'ordinal is not positive',
      LedgerReconciliationRun(contractVersion: <= 0) =>
        'contract version is not positive',
      LedgerReconciliationRun(effectiveCanonStamp: '') =>
        'effective canon stamp is empty',
      LedgerReconciliationRun(effectiveCanonHash: '') =>
        'effective canon hash is empty',
      LedgerReconciliationRun(anchors: []) => 'message anchors are empty',
      _ when !_validAnchors(run.anchors) => 'message anchors are malformed',
      _ when !_validRefs(run.sessionId, run.acceptedManifestRefs) =>
        'accepted manifest references are malformed',
      _ when !_isJsonValue(run.canonicalResult) =>
        'canonical result is not JSON-safe',
      _ when run.opsApplied.any((value) => value.isEmpty) =>
        'applied operation metadata contains an empty value',
      _ => null,
    };
    if (malformedReason != null) {
      return ReconciliationRunMalformed(malformedReason);
    }
    return const ReconciliationRunValid();
  }

  Future<bool> _isCanonicalRunRow(
    LedgerReconciliationSuccessfulRunRow row,
  ) async {
    try {
      final anchors = _decodeAnchors(row.anchorsJson);
      final refs = _decodeRefs(row.acceptedManifestRefsJson);
      final result = jsonDecode(row.canonicalResultJson);
      final ops = jsonDecode(row.opsAppliedJson);
      if (result is! Map<Object?, Object?> ||
          ops is! List ||
          !_isJsonValue(result) ||
          !_isJsonValue(ops) ||
          !_validAnchors(anchors) ||
          !_validRefs(row.sessionId, refs) ||
          row.anchorsJson !=
              _canonicalJson(anchors.map((a) => a.toJson()).toList()) ||
          row.acceptedManifestRefsJson !=
              _canonicalJson(refs.map((r) => r.toJson()).toList()) ||
          row.canonicalResultJson != _canonicalJson(result) ||
          row.opsAppliedJson != _canonicalJson(ops) ||
          row.rangeHash != computeHash(row.anchorsJson)) {
        return false;
      }
      final run = LedgerReconciliationRun(
        id: row.id,
        sessionId: row.sessionId,
        ordinal: row.ordinal,
        anchors: anchors,
        acceptedManifestRefs: refs,
        effectiveCanonStamp: row.effectiveCanonStamp,
        effectiveCanonRevision: row.effectiveCanonRevision,
        effectiveCanonHash: row.effectiveCanonHash,
        canonicalResult: Map<String, dynamic>.from(result),
        predecessorChainHash: row.predecessorChainHash,
        contractVersion: row.contractVersion,
        opsApplied: List<String>.from(ops),
        createdAt: row.createdAt,
      );
      return row.startMessageId == run.start.messageId &&
          row.startSwipeId == run.start.swipeId &&
          row.startAgentSwipeId == run.start.agentSwipeId &&
          row.endMessageId == run.end.messageId &&
          row.endSwipeId == run.end.swipeId &&
          row.endAgentSwipeId == run.end.agentSwipeId &&
          row.contentHash == run.contentHash &&
          row.chainHash == run.chainHash;
    } catch (_) {
      return false;
    }
  }

  Future<bool> _storedRowMatchesCurrentEvidence(
    LedgerReconciliationSuccessfulRunRow row, {
    required _ReconciliationEvidence? evidence,
  }) async {
    try {
      final anchors = _decodeAnchors(row.anchorsJson);
      final refs = _decodeRefs(row.acceptedManifestRefsJson);
      final result = jsonDecode(row.canonicalResultJson);
      final ops = jsonDecode(row.opsAppliedJson);
      if (result is! Map<Object?, Object?> || ops is! List) return false;
      final run = LedgerReconciliationRun(
        id: row.id,
        sessionId: row.sessionId,
        ordinal: row.ordinal,
        anchors: anchors,
        acceptedManifestRefs: refs,
        effectiveCanonStamp: row.effectiveCanonStamp,
        effectiveCanonRevision: row.effectiveCanonRevision,
        effectiveCanonHash: row.effectiveCanonHash,
        canonicalResult: Map<String, dynamic>.from(result),
        predecessorChainHash: row.predecessorChainHash,
        contractVersion: row.contractVersion,
        opsApplied: List<String>.from(ops),
        createdAt: row.createdAt,
      );
      final current = evidence ?? await _evidenceForRun(run);
      return _anchorsMatchEvidence(run, current) &&
          _refsMatchEvidence(run, current, allowRetiredAcceptance: true);
    } catch (_) {
      return false;
    }
  }

  Future<bool> _anchorsMatchSession(LedgerReconciliationRun run) async {
    try {
      if (_syncSessionId != null) {
        if (_syncSessionId != run.sessionId || _syncMessages == null) {
          throw StateError('Reconciliation evidence escaped its import scope');
        }
        return _anchorsMatchEvidence(
          run,
          _ReconciliationEvidence(
            messages: _syncMessages!,
            manifests: const {},
            acceptances: const {},
          ),
        );
      }
      return _anchorsMatchEvidence(
        run,
        await _ReconciliationEvidence.messagesOnly(_db, run.sessionId),
      );
    } catch (_) {
      return false;
    }
  }

  bool _anchorsMatchEvidence(
    LedgerReconciliationRun run,
    _ReconciliationEvidence evidence,
  ) {
    var previousIndex = -1;
    for (final anchor in run.anchors) {
      final indexed = evidence.messages[anchor.messageId];
      if (indexed == null || indexed.$1 <= previousIndex) return false;
      previousIndex = indexed.$1;
      final message = indexed.$2;
      if (message['role'] != anchor.role ||
          (anchor.role != 'user' && anchor.role != 'assistant')) {
        return false;
      }
      final content = _anchoredContent(
        message,
        anchor.swipeId,
        anchor.agentSwipeId,
      );
      if (content == null || computeHash(content) != anchor.contentHash) {
        return false;
      }
    }
    return true;
  }

  String? _anchoredContent(
    Map<Object?, Object?> message,
    int swipeId,
    int agentSwipeId,
  ) {
    final swipes = message['swipes'];
    final String content;
    if (swipes is List && swipes.isNotEmpty) {
      if (swipeId < 0 ||
          swipeId >= swipes.length ||
          swipes[swipeId] is! String) {
        return null;
      }
      content = swipes[swipeId] as String;
    } else {
      if (swipeId != 0 || message['content'] is! String) return null;
      content = message['content'] as String;
    }
    // The top-level agent swipes belong only to the selected green swipe.
    // A historical anchor must read the variants saved with its own swipe.
    final activeSwipe = message['swipeId'] ?? 0;
    final meta = message['swipesMeta'];
    final agentSwipes = swipeId == activeSwipe
        ? message['agentSwipes']
        : meta is List &&
              swipeId >= 0 &&
              swipeId < meta.length &&
              meta[swipeId] is Map
        ? (meta[swipeId] as Map)['agentSwipes']
        : null;
    if (agentSwipes is List && agentSwipes.isNotEmpty) {
      if (agentSwipeId < 0 || agentSwipeId >= agentSwipes.length) return null;
      final agent = agentSwipes[agentSwipeId];
      return agent is Map && agent['content'] is String
          ? agent['content'] as String
          : null;
    }
    return agentSwipeId == 0 ? content : null;
  }

  bool _refsMatchEvidence(
    LedgerReconciliationRun run,
    _ReconciliationEvidence evidence, {
    bool allowRetiredAcceptance = false,
  }) {
    for (final ref in run.acceptedManifestRefs) {
      final manifest =
          evidence.manifests[(ref.messageId, ref.swipeId, ref.agentSwipeId)];
      if (manifest == null || manifest != ref.manifestHash) {
        return false;
      }
      final accepted = evidence.acceptances[ref.acceptanceId];
      // A successful run already verified this acceptance when it was
      // appended. Deleting only the later user/trigger tail retires that
      // mutable acceptance row, but must not erase the completed anchored
      // range. The immutable variation anchor and manifest hash remain the
      // authoritative evidence. New runs still require live acceptance.
      if (accepted == null &&
          allowRetiredAcceptance &&
          !evidence.messages.containsKey(ref.acceptedByUserMessageId)) {
        continue;
      }
      if (accepted == null ||
          accepted.acceptanceKind != 'variation' ||
          accepted.sessionId != ref.sessionId ||
          accepted.messageId != ref.messageId ||
          accepted.swipeId != ref.swipeId ||
          accepted.agentSwipeId != ref.agentSwipeId ||
          accepted.acceptedByUserMessageId != ref.acceptedByUserMessageId ||
          !evidence.isAcceptingUser(
            ref.messageId,
            ref.acceptedByUserMessageId,
          )) {
        return false;
      }
    }
    return true;
  }

  /// A variation is accepted only by the immediately following user message.
  /// Merely finding a user message elsewhere in the transcript is not proof.
  Future<bool> _isAcceptingUser({
    required String sessionId,
    required String assistantMessageId,
    required String userMessageId,
  }) async {
    final session = await (_db.select(
      _db.chatSessions,
    )..where((row) => row.sessionId.equals(sessionId))).getSingleOrNull();
    if (session == null) return false;
    final messages = await ChatMessageStorageRepo(
      _db,
    ).loadMessagesBySessionId(sessionId);
    if (messages == null) return false;
    final assistantIndex = messages.indexWhere(
      (message) => message.id == assistantMessageId,
    );
    if (assistantIndex < 0 || assistantIndex + 1 >= messages.length) {
      return false;
    }
    final accepting = messages[assistantIndex + 1];
    return accepting.id == userMessageId && accepting.role == 'user';
  }

  bool _same(
    LedgerReconciliationSuccessfulRunRow row,
    LedgerReconciliationRun run,
  ) =>
      row.id == run.id &&
      row.ordinal == run.ordinal &&
      row.startMessageId == run.start.messageId &&
      row.startSwipeId == run.start.swipeId &&
      row.startAgentSwipeId == run.start.agentSwipeId &&
      row.endMessageId == run.end.messageId &&
      row.endSwipeId == run.end.swipeId &&
      row.endAgentSwipeId == run.end.agentSwipeId &&
      row.anchorsJson == run.anchorsJson &&
      row.rangeHash == run.rangeHash &&
      row.acceptedManifestRefsJson == run.manifestsJson &&
      row.effectiveCanonStamp == run.effectiveCanonStamp &&
      row.effectiveCanonRevision == run.effectiveCanonRevision &&
      row.effectiveCanonHash == run.effectiveCanonHash &&
      row.canonicalResultJson == run.resultJson &&
      row.contentHash == run.contentHash &&
      row.predecessorChainHash == run.predecessorChainHash &&
      row.chainHash == run.chainHash &&
      row.contractVersion == run.contractVersion &&
      row.opsAppliedJson == run.opsJson &&
      row.createdAt == run.createdAt;
}

typedef _ReconciliationAcceptanceEvidence = ({
  String sessionId,
  String messageId,
  int swipeId,
  int agentSwipeId,
  String acceptanceKind,
  String? acceptedByUserMessageId,
});

final class _ReconciliationEvidence {
  const _ReconciliationEvidence({
    required this.messages,
    required this.manifests,
    required this.acceptances,
  });

  final Map<String, (int, Map<Object?, Object?>)> messages;
  final Map<(String, int, int), String> manifests;
  final Map<String, _ReconciliationAcceptanceEvidence> acceptances;

  static Future<_ReconciliationEvidence> load(
    AppDatabase db,
    String sessionId, {
    List<Object?>? messages,
  }) async {
    final manifestTable = db.lorebookUseManifests;
    final values = await Future.wait<Object?>([
      messages == null
          ? _loadMessages(db, sessionId)
          : Future.value(_indexMessages(messages)),
      (db.selectOnly(manifestTable)
            ..addColumns([
              manifestTable.messageId,
              manifestTable.swipeId,
              manifestTable.agentSwipeId,
              manifestTable.manifestHash,
            ])
            ..where(manifestTable.sessionId.equals(sessionId)))
          .get(),
      (db.select(
        db.lorebookUseAcceptanceRecords,
      )..where((row) => row.sessionId.equals(sessionId))).get(),
    ]);
    final indexedMessages =
        values[0] as Map<String, (int, Map<Object?, Object?>)>;
    final manifests = values[1] as List<TypedResult>;
    final acceptances = values[2] as List<LorebookUseAcceptanceRecordRow>;
    return _ReconciliationEvidence(
      messages: indexedMessages,
      manifests: {
        for (final row in manifests)
          (
            row.read(manifestTable.messageId)!,
            row.read(manifestTable.swipeId)!,
            row.read(manifestTable.agentSwipeId)!,
          ): row.read(
            manifestTable.manifestHash,
          )!,
      },
      acceptances: {
        for (final row in acceptances)
          row.acceptanceId: (
            sessionId: row.sessionId,
            messageId: row.messageId,
            swipeId: row.swipeId,
            agentSwipeId: row.agentSwipeId,
            acceptanceKind: row.acceptanceKind,
            acceptedByUserMessageId: row.acceptedByUserMessageId,
          ),
      },
    );
  }

  static Future<_ReconciliationEvidence> messagesOnly(
    AppDatabase db,
    String sessionId,
  ) async => _ReconciliationEvidence(
    messages: await _loadMessages(db, sessionId),
    manifests: const {},
    acceptances: const {},
  );

  static Future<Map<String, (int, Map<Object?, Object?>)>> _loadMessages(
    AppDatabase db,
    String sessionId,
  ) async {
    try {
      final messages = await ChatMessageStorageRepo(
        db,
      ).loadRawMessagesBySessionId(sessionId);
      return messages == null ? const {} : _indexMessages(messages);
    } catch (_) {
      return const {};
    }
  }

  static Map<String, (int, Map<Object?, Object?>)> _indexMessages(
    List<Object?> messages,
  ) {
    final indexed = <String, (int, Map<Object?, Object?>)>{};
    for (final (index, message) in messages.indexed) {
      if (message is Map && message['id'] is String) {
        indexed.putIfAbsent(message['id'] as String, () => (index, message));
      }
    }
    return indexed;
  }

  bool isAcceptingUser(String assistantMessageId, String userMessageId) {
    final assistant = messages[assistantMessageId];
    final user = messages[userMessageId];
    return assistant != null &&
        user != null &&
        user.$1 == assistant.$1 + 1 &&
        user.$2['role'] == 'user';
  }
}

/// A source run selected for branch transfer, fully decoded and re-keyed.
final class _PlannedBranchRun {
  const _PlannedBranchRun({
    required this.source,
    required this.anchors,
    required this.refs,
    required this.result,
    required this.ops,
  });

  final LedgerReconciliationSuccessfulRunRow source;
  final List<ReconciliationAnchor> anchors;
  final List<AcceptedManifestRef> refs;
  final Map<String, dynamic> result;
  final List<String> ops;
}

bool _validAnchors(List<ReconciliationAnchor> anchors) =>
    anchors.isNotEmpty &&
    anchors.every(
      (a) =>
          a.messageId.isNotEmpty &&
          a.role.isNotEmpty &&
          a.contentHash.isNotEmpty &&
          a.swipeId >= 0 &&
          a.agentSwipeId >= 0,
    );
bool _validRefs(String sessionId, List<AcceptedManifestRef> refs) => refs.every(
  (r) =>
      r.sessionId == sessionId &&
      r.acceptanceId.isNotEmpty &&
      r.messageId.isNotEmpty &&
      r.manifestHash.isNotEmpty &&
      r.acceptedByUserMessageId.isNotEmpty &&
      r.swipeId >= 0 &&
      r.agentSwipeId >= 0,
);
List<ReconciliationAnchor> _decodeAnchors(String text) {
  final value = jsonDecode(text);
  if (value is! List || value.isEmpty) throw const FormatException();
  return value.map((v) {
    if (v is! Map<Object?, Object?> ||
        v.length != 5 ||
        !_keys(v, const {
          'messageId',
          'swipeId',
          'agentSwipeId',
          'role',
          'contentHash',
        })) {
      throw const FormatException();
    }
    return ReconciliationAnchor(
      messageId: _string(v['messageId']),
      swipeId: _int(v['swipeId']),
      agentSwipeId: _int(v['agentSwipeId']),
      role: _string(v['role']),
      contentHash: _string(v['contentHash']),
    );
  }).toList();
}

List<AcceptedManifestRef> _decodeRefs(String text) {
  final value = jsonDecode(text);
  if (value is! List) throw const FormatException();
  return value.map((v) {
    if (v is! Map<Object?, Object?> ||
        v.length != 7 ||
        !_keys(v, const {
          'acceptanceId',
          'sessionId',
          'messageId',
          'swipeId',
          'agentSwipeId',
          'manifestHash',
          'acceptedByUserMessageId',
        })) {
      throw const FormatException();
    }
    return AcceptedManifestRef(
      acceptanceId: _string(v['acceptanceId']),
      sessionId: _string(v['sessionId']),
      messageId: _string(v['messageId']),
      swipeId: _int(v['swipeId']),
      agentSwipeId: _int(v['agentSwipeId']),
      manifestHash: _string(v['manifestHash']),
      acceptedByUserMessageId: _string(v['acceptedByUserMessageId']),
    );
  }).toList();
}

bool _keys(Map<Object?, Object?> value, Set<String> keys) =>
    value.keys.every((k) => k is String && keys.contains(k));
String _string(Object? v) {
  if (v is! String) throw const FormatException();
  return v;
}

int _int(Object? v) {
  if (v is! int) throw const FormatException();
  return v;
}

bool _isJsonValue(Object? value) =>
    value == null ||
    value is String ||
    value is num ||
    value is bool ||
    value is List && value.every(_isJsonValue) ||
    value is Map &&
        value.keys.every((k) => k is String) &&
        value.values.every(_isJsonValue);

Map<String, dynamic> _diffRows(
  List<dynamic> before,
  List<dynamic> after, {
  required String identityKey,
}) {
  if (identical(before, after)) {
    return {'added': <Object>[], 'removed': <Object>[], 'changed': <Object>[]};
  }
  Map<String, Map<String, dynamic>> index(List<dynamic> rows) => {
    for (final row in rows.whereType<Map<Object?, Object?>>())
      if (row[identityKey] is String)
        row[identityKey] as String: Map<String, dynamic>.from(row),
  };

  final beforeById = index(before);
  final afterById = index(after);
  final ids = {...beforeById.keys, ...afterById.keys}.toList()..sort();
  final added = <Map<String, dynamic>>[];
  final removed = <Map<String, dynamic>>[];
  final changed = <Map<String, dynamic>>[];
  for (final id in ids) {
    final oldValue = beforeById[id];
    final newValue = afterById[id];
    if (oldValue == null) {
      added.add(newValue!);
    } else if (newValue == null) {
      removed.add(oldValue);
    } else if (_canonicalJson(oldValue) != _canonicalJson(newValue)) {
      changed.add({'before': oldValue, 'after': newValue});
    }
  }
  return {'added': added, 'removed': removed, 'changed': changed};
}

List<dynamic> _decodeCanonicalRowList(String text) {
  final decoded = jsonDecode(text);
  if (decoded is! List ||
      decoded.any((row) => row is! Map<Object?, Object?>) ||
      !_isJsonValue(decoded)) {
    throw const FormatException('Expected a JSON row list');
  }
  final canonical = _canonicalJson(decoded);
  if (canonical != text) {
    throw const FormatException('State snapshot is not canonical');
  }
  return decoded;
}

String _canonicalJson(Object? value) => jsonEncode(_canonical(value));
Object? _canonical(Object? value) {
  if (value is Map<Object?, Object?>) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  if (!_isJsonValue(value)) throw const FormatException('non-JSON value');
  return value;
}

/// Least recently used replay states of one connection, oldest first. The
/// budget counts UTF-16 code units, so two-byte text stays near 32 MB.
final class _ReplayMemo {
  static const _budget = 16 * 1024 * 1024;

  final _states =
      <(String, int), ({String ledgerJson, String knowledgeJson})>{};

  var _units = 0;

  static int _size(({String ledgerJson, String knowledgeJson}) state) =>
      state.ledgerJson.length + state.knowledgeJson.length;

  void put(
    String sessionId,
    int ordinal,
    ({String ledgerJson, String knowledgeJson}) state,
  ) {
    final key = (sessionId, ordinal);
    final size = _size(state);
    final previous = _states.remove(key);
    if (previous != null) _units -= _size(previous);
    if (size > _budget) return;
    while (_units + size > _budget) {
      _units -= _size(_states.remove(_states.keys.first)!);
    }
    _states[key] = state;
    _units += size;
  }

  /// The newest remembered ordinal of [sessionId] strictly below [ordinal].
  int? latestBefore(String sessionId, int ordinal) {
    int? newest;
    for (final key in _states.keys) {
      if (key.$1 == sessionId &&
          key.$2 < ordinal &&
          (newest == null || key.$2 > newest)) {
        newest = key.$2;
      }
    }
    return newest;
  }

  ({String ledgerJson, String knowledgeJson})? state(
    String sessionId,
    int ordinal,
  ) => _states[(sessionId, ordinal)];

  /// Forgets [ordinal] and everything newer remembered for the session.
  void dropFrom(String sessionId, int ordinal) {
    for (final key in _states.keys.toList()) {
      if (key.$1 == sessionId && key.$2 >= ordinal) {
        _units -= _size(_states.remove(key)!);
      }
    }
  }
}
