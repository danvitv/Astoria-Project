import 'dart:async';

import 'package:dio/dio.dart';

import '../../db/repositories/character_knowledge_fact_repo.dart';
import '../../db/repositories/tracker_repo.dart';
import '../../db/repositories/tracker_snapshot_repo.dart';
import '../../models/character_knowledge_fact.dart';
import '../../models/knowledge_cleanup.dart';
import '../../models/studio_ledger_export.dart';
import '../../models/tracker.dart';
import '../../models/tracker_snapshot.dart';
import '../canon_evidence_text.dart';
import 'ledger_canon_authority.dart';
import 'ledger_attribution_guard.dart';
import 'ledger_op_applier.dart';
import 'ledger_provenance.dart';
import 'ledger_scene_focus.dart';

class LedgerTurnCommitRequest {
  LedgerTurnCommitRequest({
    required this.sessionId,
    required this.messageId,
    required this.swipeId,
    required this.agentSwipeId,
    required this.finalAssistantText,
    required this.canon,
    required this.promptTrackers,
    required StudioLedgerExport export,
    required this.cleanupOps,
    required this.facts,
    required this.token,
    required this.isStillCurrent,
    required this.commitSnapshot,
    this.currentUserText = '',
    this.persistenceBase,
    this.recoverEndpoint = false,
  }) : export = projectSceneFocus(
         export,
         persistenceBase ?? promptTrackers,
         finalAssistantText,
       );

  final String sessionId;
  final String messageId;
  final int swipeId;
  final int agentSwipeId;
  final String finalAssistantText;
  final String currentUserText;
  final LedgerCanonContext canon;
  final List<Tracker> promptTrackers;
  final List<Tracker>? persistenceBase;
  final StudioLedgerExport export;
  final List<KnowledgeCleanupOp> cleanupOps;
  final List<CharacterKnowledgeFact> facts;
  final CancelToken token;
  final FutureOr<bool> Function()? isStillCurrent;
  final bool commitSnapshot;
  final bool recoverEndpoint;
}

class LedgerTurnCommitter {
  factory LedgerTurnCommitter({
    required TrackerRepo trackerRepo,
    required TrackerSnapshotRepo snapshotRepo,
    required CharacterKnowledgeFactRepo knowledgeFactRepo,
    required LedgerCanonAuthority canonAuthority,
    LedgerOpApplier opApplier = const LedgerOpApplier(),
  }) => LedgerTurnCommitter._(
    trackerRepo,
    snapshotRepo,
    knowledgeFactRepo,
    canonAuthority,
    opApplier,
  );

  const LedgerTurnCommitter._(
    this._trackerRepo,
    this._snapshotRepo,
    this._knowledgeFactRepo,
    this._canonAuthority,
    this._opApplier,
  );

  final TrackerRepo _trackerRepo;
  final TrackerSnapshotRepo _snapshotRepo;
  final CharacterKnowledgeFactRepo _knowledgeFactRepo;
  final LedgerCanonAuthority _canonAuthority;
  final LedgerOpApplier _opApplier;

  Future<int> commit(LedgerTurnCommitRequest request) async {
    LedgerAttributionGuard.validate(
      ops: request.export.ops,
      priorTrackers: request.promptTrackers,
      sourceText:
          '${request.currentUserText}\n'
          '${CanonEvidenceText.assistantNarrative(request.finalAssistantText)}',
    );
    var opsApplied = 0;
    final target = LedgerTarget(
      messageId: request.messageId,
      swipeId: request.swipeId,
      agentSwipeId: request.agentSwipeId,
      content: request.finalAssistantText,
    );
    await _trackerRepo.db.transaction(() async {
      await _canonAuthority.throwIfCommitStale(
        sessionId: request.sessionId,
        canon: request.canon,
        token: request.token,
        isStillCurrent: request.isStillCurrent,
        target: target,
      );
      if (request.recoverEndpoint) {
        opsApplied = await _saveRecoveredEndpoint(request);
        return;
      }
      if (request.canon.excludeSnapshotMessageId != null &&
          await _snapshotRepo.getByAnchor(
                sessionId: request.sessionId,
                messageId: request.messageId,
                swipeId: request.swipeId,
                agentSwipeId: request.agentSwipeId,
              ) !=
              null) {
        throw const LedgerCommitStale();
      }
      final keepLiveState =
          request.canon.excludeSnapshotMessageId != null &&
          await _snapshotRepo.hasCommittedForMessage(
            request.sessionId,
            request.messageId,
          );
      if (keepLiveState) {
        // A new variation must not replace the already accepted live state.
        // Its own snapshot and tentative facts are still available on selection.
        final (trackers, count) = await _projectSnapshot(request);
        await _knowledgeFactRepo.replaceTentativeAnchor(
          sessionId: request.sessionId,
          messageId: request.messageId,
          swipeId: request.swipeId,
          agentSwipeId: request.agentSwipeId,
          facts: request.facts,
        );
        await _snapshotRepo.upsertTrackers(
          sessionId: request.sessionId,
          messageId: request.messageId,
          swipeId: request.swipeId,
          agentSwipeId: request.agentSwipeId,
          trackers: trackers,
        );
        await _canonAuthority.throwIfCommitStale(
          sessionId: request.sessionId,
          canon: request.canon,
          token: request.token,
          isStillCurrent: request.isStillCurrent,
          target: target,
          checkCanon: false,
        );
        opsApplied = count;
        return;
      }
      // Rebuild model-owned state from committed canon before this patch.
      await _trackerRepo.replaceLedgerState(
        request.sessionId,
        _canonAuthority.stampTrackers(
          request.canon,
          request.persistenceBase ?? request.promptTrackers,
        ),
      );
      for (final op in request.export.ops) {
        await _canonAuthority.throwIfCommitStale(
          sessionId: request.sessionId,
          canon: request.canon,
          token: request.token,
          isStillCurrent: request.isStillCurrent,
          target: target,
          checkCanon: false,
        );
        await _opApplier.applyOp(
          op: op,
          sessionId: request.sessionId,
          messageId: request.messageId,
          swipeId: request.swipeId,
          agentSwipeId: request.agentSwipeId,
          trackerRepo: _trackerRepo,
          basisRevisionNumber: request.canon.context.effectiveRevision.number,
          basisRevisionHash: request.canon.context.effectiveRevision.hash,
        );
        opsApplied++;
      }
      await _canonAuthority.throwIfCommitStale(
        sessionId: request.sessionId,
        canon: request.canon,
        token: request.token,
        isStillCurrent: request.isStillCurrent,
        target: target,
        checkCanon: false,
      );
      await _knowledgeFactRepo.replaceTentativeAnchor(
        sessionId: request.sessionId,
        messageId: request.messageId,
        swipeId: request.swipeId,
        agentSwipeId: request.agentSwipeId,
        facts: request.facts,
      );
      if (request.cleanupOps.isNotEmpty) {
        await _canonAuthority.throwIfCommitStale(
          sessionId: request.sessionId,
          canon: request.canon,
          token: request.token,
          isStillCurrent: request.isStillCurrent,
          target: target,
          checkCanon: false,
        );
        opsApplied += await _knowledgeFactRepo.applyReconciliationCleanup(
          sessionId: request.sessionId,
          ops: request.cleanupOps,
          endpointMessageId: null,
        );
      }
      await _canonAuthority.throwIfCommitStale(
        sessionId: request.sessionId,
        canon: request.canon,
        token: request.token,
        isStillCurrent: request.isStillCurrent,
        target: target,
        checkCanon: false,
      );
      final updatedTrackers = await _trackerRepo.getBySessionId(
        request.sessionId,
      );
      await _snapshotRepo.upsertTrackers(
        sessionId: request.sessionId,
        messageId: request.messageId,
        swipeId: request.swipeId,
        agentSwipeId: request.agentSwipeId,
        trackers: updatedTrackers,
        committed: request.commitSnapshot,
      );
      await _canonAuthority.throwIfCommitStale(
        sessionId: request.sessionId,
        canon: request.canon,
        token: request.token,
        isStillCurrent: request.isStillCurrent,
        target: target,
        checkCanon: false,
      );
    });
    return opsApplied;
  }

  // A historical replay publishes only the missing snapshot. Never run the
  // normal applier against the live tracker or knowledge repositories here.
  Future<int> _saveRecoveredEndpoint(LedgerTurnCommitRequest request) async {
    final current = await _snapshotRepo.getLatestCommitted(request.sessionId);
    // The ordinary canon reader orders by insertion timestamp. Keep the
    // recovered anchor behind the existing current snapshot on all devices.
    if (current == null ||
        current.createdAt <= 1 ||
        request.canon.excludeSnapshotMessageId != request.messageId) {
      throw const LedgerCommitStale();
    }
    final chat = await _canonAuthority.chatRepo.getById(request.sessionId);
    final messages = chat?.messages;
    final index = messages?.indexWhere((m) => m.id == request.messageId) ?? -1;
    if (messages == null ||
        index < 0 ||
        index == messages.length - 1 ||
        await _snapshotRepo.getByAnchor(
              sessionId: request.sessionId,
              messageId: request.messageId,
              swipeId: request.swipeId,
              agentSwipeId: request.agentSwipeId,
            ) !=
            null) {
      throw const LedgerCommitStale();
    }
    final laterIds = messages.skip(index + 1).map((m) => m.id).toSet();
    var timestampCeiling = current.createdAt;
    for (final snapshot in await _snapshotRepo.getBySessionId(
      request.sessionId,
    )) {
      if (laterIds.contains(snapshot.messageId) &&
          snapshot.createdAt < timestampCeiling) {
        timestampCeiling = snapshot.createdAt;
      }
    }
    if (timestampCeiling <= 1 || request.token.isCancelled) {
      throw const LedgerCommitStale();
    }
    final (trackers, opsApplied) = await _projectSnapshot(request);
    await _snapshotRepo.upsert(
      TrackerSnapshot(
        sessionId: request.sessionId,
        messageId: request.messageId,
        swipeId: request.swipeId,
        agentSwipeId: request.agentSwipeId,
        trackers: trackers,
        committed: true,
        createdAt: timestampCeiling - 1,
      ),
    );
    return opsApplied;
  }

  Future<(List<Tracker>, int)> _projectSnapshot(
    LedgerTurnCommitRequest request,
  ) async {
    final byName = {
      for (final tracker in request.persistenceBase ?? request.promptTrackers)
        if (!_isCanonControl(tracker.name)) tracker.name: tracker,
    };
    var opsApplied = 0;
    for (final op in request.export.ops) {
      if (_isCanonControl(op.key)) continue;
      if (!request.recoverEndpoint) {
        final lock = await _trackerRepo.get(
          request.sessionId,
          'canon_lock:${op.key}',
        );
        if (lock?.value.trim().toLowerCase() == 'true') continue;
      }
      switch (op.op) {
        case 'set':
          byName[op.key] = Tracker(
            sessionId: request.sessionId,
            name: op.key,
            value: op.value,
            scope: 'ledger',
            provenance: buildLedgerProvenance(
              messageId: request.messageId,
              swipeId: request.swipeId,
              agentSwipeId: request.agentSwipeId,
              evidence: op.evidence,
            ),
          );
        case 'delete':
          byName.remove(op.key);
      }
      opsApplied++;
    }
    return (
      _canonAuthority.stampTrackers(request.canon, byName.values.toList()),
      opsApplied,
    );
  }

  static bool _isCanonControl(String key) =>
      key.startsWith('canon_override:') || key.startsWith('canon_lock:');
}
