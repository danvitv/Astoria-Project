import 'dart:async';

import '../../../core/llm/canon_evidence_text.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/character_repo.dart';
import '../../../core/db/repositories/chat_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_checkpoint_repo.dart';
import '../../../core/db/repositories/studio_preset_repo.dart';
import '../../../core/db/repositories/tracker_repo.dart';
import '../../../core/db/repositories/tracker_snapshot_repo.dart';
import '../../../core/llm/aux_llm_client.dart';
import '../../../core/llm/game_time.dart';
import '../../../core/llm/macro_engine.dart';
import '../../../core/llm/studio_ledger_reconciliation.dart';
import '../../../core/llm/studio_ledger_service.dart';
import '../../../core/llm/studio_turn_config_snapshot.dart';
import '../../../core/models/api_config.dart';
import '../../../core/models/chat_message.dart';
import '../../../core/models/pipeline_settings.dart';
import '../../../core/models/studio_config.dart';
import '../../../core/services/generation_notification_service.dart';
import '../../../core/state/active_studio_preset_provider.dart';
import '../../../core/state/db_provider.dart';
import '../../../core/state/memory_agent_providers.dart';
import '../../../core/state/session_mutation_gate.dart';
import '../../../core/utils/time_helpers.dart';
import '../../settings/api_list_provider.dart';
import '../chat_session_service.dart';
import 'game_time_message_stamp.dart';
import 'ledger_recovery_chain.dart';

final manualStudioLedgerServiceProvider = Provider<ManualStudioLedgerService>((
  ref,
) {
  return ManualStudioLedgerService(
    chatRepo: ref.watch(chatRepoProvider),
    snapshotRepo: ref.watch(trackerSnapshotRepoProvider),
    trackerRepo: ref.watch(trackerRepoProvider),
    presetRepo: ref.watch(studioPresetRepoProvider),
    characterRepo: ref.watch(characterRepoProvider),
    reconciliationRunRepo: ref.watch(ledgerReconciliationRunRepoProvider),
    reconciliationCheckpointRepo: ref.watch(
      ledgerReconciliationCheckpointRepoProvider,
    ),
    ledger: DefaultStudioLedgerExecutor(ref.watch(studioLedgerServiceProvider)),
    sessionMutationGate: ref.watch(sessionMutationGateProvider),
    loadApiConfigs: () async {
      await ref.read(apiListProvider.future);
      return ref.read(apiListProvider).value ?? const <ApiConfig>[];
    },
    readActiveApiConfig: () => ref.read(activeApiConfigProvider),
    readPipelineSettings: () => ref.read(pipelineSettingsProvider),
    loadActivePresetId: () => ref.read(activeStudioPresetProvider.future),
    acquireForegroundLease:
        GenerationNotificationService.instance.acquirePostGenerationLease,
  );
});

class ManualStudioLedgerResult {
  const ManualStudioLedgerResult({
    required this.target,
    required this.result,
    required this.startedAtMs,
  });

  final ChatMessage target;
  final LedgerRunResult result;
  final int startedAtMs;
}

class ManualStudioLedgerConfigException implements Exception {
  const ManualStudioLedgerConfigException(this.cause);

  final Object cause;

  @override
  String toString() => '$cause';
}

abstract interface class StudioLedgerExecutor {
  Future<LedgerRunResult> run({
    required String sessionId,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required String finalAssistantText,
    required String recentHistoryText,
    required ChatMessage target,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
    required StudioLedgerEngine engine,
    FutureOr<bool> Function()? historicalRecoveryGuard,
  });

  Future<LedgerRunResult> reconcile({
    required String sessionId,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required LedgerReconciliationPlan plan,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
  });

  Future<LedgerRunResult> replaceLatestReconciliation({
    required String sessionId,
    required String expectedRunId,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
  });
}

class DefaultStudioLedgerExecutor implements StudioLedgerExecutor {
  const DefaultStudioLedgerExecutor(this._service);

  final StudioLedgerService _service;

  @override
  Future<LedgerRunResult> run({
    required String sessionId,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required String finalAssistantText,
    required String recentHistoryText,
    required ChatMessage target,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
    required StudioLedgerEngine engine,
    FutureOr<bool> Function()? historicalRecoveryGuard,
  }) {
    return _service.run(
      sessionId: sessionId,
      settings: turnConfig.pipelineSettings,
      config: config,
      finalAssistantText: finalAssistantText,
      recentHistoryText: recentHistoryText,
      messageId: target.id,
      swipeId: target.swipeId,
      agentSwipeId: target.agentSwipeId,
      forceEnabled: true,
      ledgerBlocks: turnConfig.preset?.blocks ?? const [],
      macroCtx: macroCtx,
      isStillCurrent: isStillCurrent,
      commitSnapshot: true,
      isManualRerun: true,
      engine: engine,
      historicalRecoveryGuard: historicalRecoveryGuard,
      operationIdentity:
          'manual:${target.id}:${target.swipeId}:${target.agentSwipeId}',
    );
  }

  @override
  Future<LedgerRunResult> reconcile({
    required String sessionId,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required LedgerReconciliationPlan plan,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
  }) {
    return _service.reconcile(
      sessionId: sessionId,
      settings: turnConfig.pipelineSettings,
      config: config,
      plan: plan,
      ledgerBlocks: turnConfig.preset?.blocks ?? const [],
      macroCtx: macroCtx,
      isStillCurrent: isStillCurrent,
      operationIdentity:
          'manual:${plan.rangeHash}:${plan.endMessage.id}:'
          '${plan.endMessage.swipeId}:${plan.endMessage.agentSwipeId}',
    );
  }

  @override
  Future<LedgerRunResult> replaceLatestReconciliation({
    required String sessionId,
    required String expectedRunId,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
  }) {
    return _service.replaceLatestReconciliation(
      sessionId: sessionId,
      expectedRunId: expectedRunId,
      settings: turnConfig.pipelineSettings,
      config: config,
      ledgerBlocks: turnConfig.preset?.blocks ?? const [],
      macroCtx: macroCtx,
      isStillCurrent: isStillCurrent,
      operationIdentity: 'manual-replacement:$expectedRunId',
    );
  }
}

class ManualStudioLedgerService {
  const ManualStudioLedgerService({
    required this.chatRepo,
    required this.snapshotRepo,
    required this.trackerRepo,
    required this.presetRepo,
    required this.characterRepo,
    required this.reconciliationRunRepo,
    required this.reconciliationCheckpointRepo,
    required this.ledger,
    required this.loadApiConfigs,
    required this.readActiveApiConfig,
    required this.readPipelineSettings,
    required this.loadActivePresetId,
    required this.acquireForegroundLease,
    this.sessionMutationGate,
  });

  final ChatRepo chatRepo;
  final TrackerSnapshotRepo snapshotRepo;
  final TrackerRepo trackerRepo;
  final StudioPresetRepo presetRepo;
  final CharacterRepo characterRepo;
  final LedgerReconciliationRunRepo reconciliationRunRepo;
  final LedgerReconciliationCheckpointRepo reconciliationCheckpointRepo;
  final StudioLedgerExecutor ledger;
  final Future<List<ApiConfig>> Function() loadApiConfigs;
  final ApiConfig? Function() readActiveApiConfig;
  final PipelineSettings Function() readPipelineSettings;
  final Future<String> Function() loadActivePresetId;
  final Future<PostGenerationForegroundLease> Function() acquireForegroundLease;
  final SessionMutationGate? sessionMutationGate;

  Future<ManualStudioLedgerResult> rerun({
    required String sessionId,
    required ChatMessage target,
  }) => _withSessionMutation(sessionId, () async {
    final pipeline = readPipelineSettings();
    final activeApiConfig = readActiveApiConfig();
    final session = await chatRepo.getById(sessionId);
    if (session == null) throw StateError('Session not found');
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    if (session.messages.isNotEmpty &&
        session.messages.last.id != target.id &&
        session.messages.any((message) => message.id == target.id)) {
      return ManualStudioLedgerResult(
        target: target,
        result: LedgerRunResult.historicalTurnUnavailable,
        startedAtMs: startedAt,
      );
    }
    final isTargetCurrent = _targetOwnershipGuard(sessionId, target);
    final turnConfig = await _loadTurnConfig(
      sessionId,
      pipeline: pipeline,
      activeApiConfig: activeApiConfig,
    );
    _requireLedgerEnabled(turnConfig);
    final AuxApiConfig ledgerConfig;
    try {
      ledgerConfig = turnConfig.resolveLedgerConfig(errorLabel: 'ledger-rerun');
    } catch (e) {
      throw ManualStudioLedgerConfigException(e);
    }
    final macroCtx = await _macroContext(
      sessionId,
      session.characterId,
      _personaName(session.messages),
    );
    if (!await isTargetCurrent()) {
      await _writeAbortedDiagnostic(sessionId, target, 'before the run');
      return _abortedManualResult(target, startedAt);
    }
    final result = await _runTarget(
      sessionId: sessionId,
      messages: session.messages,
      target: target,
      turnConfig: turnConfig,
      config: ledgerConfig,
      macroCtx: macroCtx,
      isStillCurrent: isTargetCurrent,
    );
    if (result == LedgerRunResult.historicalTurnUnavailable) {
      return ManualStudioLedgerResult(
        target: target,
        result: result,
        startedAtMs: startedAt,
      );
    }
    if (!await isTargetCurrent()) {
      await _writeAbortedDiagnostic(sessionId, target, 'during the run');
      return _abortedManualResult(target, startedAt);
    }
    if (result.status == 'ok') {
      try {
        await _syncGameTimeToMessage(sessionId, target);
      } catch (error) {
        debugPrint('[StudioLedger] rerun timestamp sync skipped: $error');
      }
    }
    await trackerRepo.upsertValue(
      sessionId,
      '_ledger_diag:studio_ledger',
      'turn=${target.id} \u2022 manual rerun, ${result.status} '
          '(ops=${result.opsApplied})'
          '${result.error == null ? '' : ': ${result.error}'}',
      scope: 'ledger_diagnostic',
      provenance:
          'message=${target.id}|swipe=${target.swipeId}|'
          'agentSwipe=${target.agentSwipeId}|manual=1',
    );
    return ManualStudioLedgerResult(
      target: target,
      result: result,
      startedAtMs: startedAt,
    );
  });

  Future<void> _syncGameTimeToMessage(
    String sessionId,
    ChatMessage target,
  ) async {
    final snapshot = await snapshotRepo.getByAnchor(
      sessionId: sessionId,
      messageId: target.id,
      swipeId: target.swipeId,
      agentSwipeId: target.agentSwipeId,
    );
    final stamp = snapshot == null
        ? null
        : GameTimeState.fromTrackers(snapshot.trackers).format();
    final durable = await chatRepo.mutateMessagesWithBeforeWrite(
      sessionId: sessionId,
      updatedAt: currentTimestampSeconds(),
      mutate: (messages) {
        final index = messages.indexWhere((message) => message.id == target.id);
        if (index < 0) {
          throw StateError('Ledger rerun timestamp target changed');
        }
        final message = messages[index];
        if (message.swipeId != target.swipeId ||
            message.agentSwipeId != target.agentSwipeId ||
            message.content != target.content) {
          throw StateError('Ledger rerun timestamp target changed');
        }
        messages[index] = stampGameTimeForVariation(
          message,
          swipeId: target.swipeId,
          agentSwipeId: target.agentSwipeId,
          time: stamp,
        );
        return messages;
      },
      beforeWrite: (_, _) async {
        final current = await snapshotRepo.getByAnchor(
          sessionId: sessionId,
          messageId: target.id,
          swipeId: target.swipeId,
          agentSwipeId: target.agentSwipeId,
        );
        if (current == null ||
            GameTimeState.fromTrackers(current.trackers).format() != stamp) {
          throw StateError('Ledger rerun timestamp snapshot changed');
        }
      },
    );
    if (durable == null) {
      throw StateError('Ledger rerun timestamp target changed');
    }
    ChatSessionService.updateCache(durable);
  }

  Future<ManualStudioLedgerResult> rerunMissingForReconciliation(
    String sessionId, {
    ChatMessage? expectedEndpoint,
    List<ChatMessage>? expectedChain,
  }) => _withSessionMutation(sessionId, () async {
    final pipeline = readPipelineSettings();
    final activeApiConfig = readActiveApiConfig();
    final session = await chatRepo.getById(sessionId);
    if (session == null) throw StateError('Session not found');
    final (plan, priorHeadId) = await _readRecoveryPlan(sessionId);
    if (plan == null) {
      throw StateError('No batch of five committed Ledger ranges is due');
    }
    final endpoint = plan.endMessage;
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    if (expectedEndpoint != null &&
        !_sameSelection(endpoint, expectedEndpoint)) {
      return _abortedManualResult(endpoint, startedAt);
    }
    final snapshot = await snapshotRepo.getByAnchor(
      sessionId: sessionId,
      messageId: endpoint.id,
      swipeId: endpoint.swipeId,
      agentSwipeId: endpoint.agentSwipeId,
    );
    if (snapshot?.committed == true) {
      throw StateError('The reconciliation endpoint is already committed');
    }
    final chain = await readLedgerRecoveryChain(
      snapshots: snapshotRepo,
      sessionId: sessionId,
      transcript: session.messages,
      endpoint: endpoint,
    );
    if (expectedChain != null && !_sameChain(chain, expectedChain)) {
      return _abortedManualResult(endpoint, startedAt);
    }
    if (chain.isEmpty) {
      return ManualStudioLedgerResult(
        target: endpoint,
        result: LedgerRunResult.historicalTurnUnavailable,
        startedAtMs: startedAt,
      );
    }
    String? prefixHash(List<ChatMessage> messages) {
      final end = messages.indexWhere((message) => message.id == endpoint.id);
      return end < 0
          ? null
          : computeLedgerReconciliationRangeHash(messages.take(end + 1));
    }

    final expectedPrefixHash = prefixHash(session.messages);
    if (expectedPrefixHash == null) {
      return _abortedManualResult(endpoint, startedAt);
    }

    Future<bool> isRecoveryCurrent(int index) async {
      final (current, headId) = await _readRecoveryPlan(sessionId);
      if (current == null ||
          headId != priorHeadId ||
          current.rangeHash != plan.rangeHash ||
          !_sameSelection(current.endMessage, endpoint)) {
        return false;
      }
      final latest = await chatRepo.getById(sessionId);
      if (latest == null ||
          prefixHash(latest.messages) != expectedPrefixHash ||
          (latest.messages.lastOrNull?.id == endpoint.id) !=
              (session.messages.lastOrNull?.id == endpoint.id)) {
        return false;
      }
      final remaining = await readLedgerRecoveryChain(
        snapshots: snapshotRepo,
        sessionId: sessionId,
        transcript: latest.messages,
        endpoint: endpoint,
      );
      return _sameChain(remaining, chain.sublist(index));
    }

    final turnConfig = await _loadTurnConfig(
      sessionId,
      pipeline: pipeline,
      activeApiConfig: activeApiConfig,
    );
    _requireLedgerEnabled(turnConfig);
    final config = turnConfig.resolveLedgerConfig(
      errorLabel: 'ledger-reconciliation-endpoint-recovery',
    );
    for (final (index, target) in chain.indexed) {
      final historical = session.messages.lastOrNull?.id != target.id;
      final prefix = session.messages.takeWhile((item) => item.id != target.id);
      final messages = [...prefix, target];
      final macroCtx = await _macroContext(
        sessionId,
        session.characterId,
        _personaName(messages),
      );
      if (!await isRecoveryCurrent(index)) {
        return _abortedManualResult(target, startedAt);
      }
      final ownsTarget = _targetOwnershipGuard(sessionId, target);
      final result = await _runTarget(
        sessionId: sessionId,
        messages: messages,
        target: target,
        turnConfig: turnConfig,
        config: config,
        macroCtx: macroCtx,
        isStillCurrent: historical
            ? ownsTarget
            : () async => await ownsTarget() && await isRecoveryCurrent(index),
        historicalRecoveryGuard: historical
            ? () => isRecoveryCurrent(index)
            : null,
      );
      // Leave successfully recovered snapshots in place if a later call fails.
      // Reconciliation remains a separate action after the endpoint is ready.
      if (result.status != 'ok' || index == chain.length - 1) {
        return ManualStudioLedgerResult(
          target: target,
          result: result,
          startedAtMs: startedAt,
        );
      }
    }
    throw StateError('Missing Ledger recovery chain ended unexpectedly');
  });

  bool _sameChain(List<ChatMessage> current, List<ChatMessage> expected) =>
      current.length == expected.length &&
      current.indexed.every(
        (item) => _sameSelection(item.$2, expected[item.$1]),
      );

  Future<(LedgerReconciliationPlan?, String?)> _readRecoveryPlan(
    String sessionId,
  ) async {
    final (:audit, :messages) = await reconciliationRunRepo
        .readSessionAuditWithTranscript(sessionId);
    if (audit.integrity is! ReconciliationRunValid) return (null, null);
    final head = audit.logical.lastOrNull;
    final checkpoint = await reconciliationCheckpointRepo.get(sessionId);
    final plan = _planDue(
      [
        for (final message in messages)
          ChatMessage.fromJson(message as Map<String, dynamic>),
      ],
      checkpoint: checkpoint,
      previousEndMessageId: head?.endMessageId,
    );
    return (plan, head?.id);
  }

  Future<ManualStudioLedgerResult> reconcile(String sessionId) =>
      _withSessionMutation(sessionId, () async {
        final turnConfigFuture = _resolveTurnConfig(sessionId);
        final session = await chatRepo.getById(sessionId);
        if (session == null) throw StateError('Session not found');
        final turnConfig = await turnConfigFuture;
        _requireLedgerEnabled(turnConfig);
        final plan = await _reconciliationPlan(session);
        if (plan == null) {
          throw StateError('No batch of five committed Ledger ranges is due');
        }
        final endpoint = plan.endMessage;
        final endpointSnapshot = await snapshotRepo.getByAnchor(
          sessionId: sessionId,
          messageId: endpoint.id,
          swipeId: endpoint.swipeId,
          agentSwipeId: endpoint.agentSwipeId,
        );
        if (endpointSnapshot?.committed != true) {
          throw StateError('The reconciliation endpoint is not committed');
        }

        final ledgerConfig = turnConfig.resolveLedgerConfig(
          errorLabel: 'ledger-reconciliation-manual',
        );
        final macroCtx = await _macroContext(
          sessionId,
          session.characterId,
          _personaName(session.messages),
        );
        final startedAt = DateTime.now().millisecondsSinceEpoch;
        final isTargetCurrent = _targetOwnershipGuard(sessionId, endpoint);
        if (!await isTargetCurrent()) {
          return _abortedManualResult(endpoint, startedAt);
        }
        final result = await _runForeground(
          () => ledger.reconcile(
            sessionId: sessionId,
            turnConfig: turnConfig,
            config: ledgerConfig,
            plan: plan,
            macroCtx: macroCtx,
            isStillCurrent: isTargetCurrent,
          ),
        );
        if (!await isTargetCurrent()) {
          return _abortedManualResult(endpoint, startedAt);
        }
        await _writeReconciliationDiagnostic(
          sessionId: sessionId,
          trigger: endpoint,
          plan: plan,
          result: result,
        );
        return ManualStudioLedgerResult(
          target: endpoint,
          result: result,
          startedAtMs: startedAt,
        );
      });

  Future<LedgerReconciliationPlan?> _reconciliationPlan(
    ChatSession session,
  ) async {
    final checkpoint = await reconciliationCheckpointRepo.get(session.id);
    final previousHead = await reconciliationRunRepo.getHead(session.id);
    return _planDue(
      session.messages,
      checkpoint: checkpoint,
      previousEndMessageId: previousHead?.endMessageId,
    );
  }

  LedgerReconciliationPlan? _planDue(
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
    return const LedgerReconciliationPlanner().plan(
      messages: messages,
      currentAssistantMessageId: trigger.id,
      checkpoint: checkpoint,
      previousEndMessageId: previousEndMessageId,
    );
  }

  Future<ManualStudioLedgerResult> regenerateLatest({
    required String sessionId,
    required String expectedRunId,
  }) => _withSessionMutation(sessionId, () async {
    final turnConfigFuture = _resolveTurnConfig(sessionId);
    final session = await chatRepo.getById(sessionId);
    if (session == null) throw StateError('Session not found');
    final head = await reconciliationRunRepo.getHead(sessionId);
    if (head == null || head.id != expectedRunId) {
      throw StateError('The selected reconciliation is no longer latest');
    }
    final messages = await reconciliationRunRepo.reconstructSelectedMessages(
      head,
    );
    if (messages == null || messages.isEmpty) {
      throw StateError('The committed message range no longer matches');
    }
    final plan = LedgerReconciliationPlan(
      messages: messages,
      endMessage: messages.last,
      rangeHash: computeLedgerReconciliationRangeHash(messages),
    );
    final turnConfig = await turnConfigFuture;
    _requireLedgerEnabled(turnConfig);
    final ledgerConfig = turnConfig.resolveLedgerConfig(
      errorLabel: 'ledger-reconciliation-regeneration',
    );
    final macroCtx = await _macroContext(
      sessionId,
      session.characterId,
      _personaName(session.messages),
    );
    final startedAt = DateTime.now().millisecondsSinceEpoch;
    final isTargetCurrent = _targetOwnershipGuard(sessionId, plan.endMessage);
    if (!await isTargetCurrent()) {
      return _abortedManualResult(plan.endMessage, startedAt);
    }
    final result = await _runForeground(
      () => ledger.replaceLatestReconciliation(
        sessionId: sessionId,
        expectedRunId: expectedRunId,
        turnConfig: turnConfig,
        config: ledgerConfig,
        macroCtx: macroCtx,
        isStillCurrent: isTargetCurrent,
      ),
    );
    if (!await isTargetCurrent()) {
      return _abortedManualResult(plan.endMessage, startedAt);
    }
    await _writeReconciliationDiagnostic(
      sessionId: sessionId,
      trigger: plan.endMessage,
      plan: plan,
      result: result,
      action: 'regenerate',
    );
    return ManualStudioLedgerResult(
      target: plan.endMessage,
      result: result,
      startedAtMs: startedAt,
    );
  });

  Future<T> _withSessionMutation<T>(
    String sessionId,
    Future<T> Function() action,
  ) async {
    // Claim before preparation, and retain ownership through executor cleanup
    // and final diagnostics.
    final gate = sessionMutationGate;
    final lease = gate?.tryForeground(sessionId);
    if (gate != null && lease == null) {
      throw StateError('Session Apply is in progress; manual Ledger is busy');
    }
    try {
      return await action();
    } finally {
      lease?.release();
    }
  }

  Future<StudioTurnConfigSnapshot> _resolveTurnConfig(String sessionId) async =>
      _loadTurnConfig(
        sessionId,
        pipeline: readPipelineSettings(),
        activeApiConfig: readActiveApiConfig(),
      );

  Future<StudioTurnConfigSnapshot> _loadTurnConfig(
    String sessionId, {
    required PipelineSettings pipeline,
    required ApiConfig? activeApiConfig,
  }) async {
    final apiConfigs = List<ApiConfig>.unmodifiable(await loadApiConfigs());
    final preset = await presetRepo.getById(await loadActivePresetId());
    return StudioTurnConfigSnapshot(
      config: preset == null
          ? null
          : StudioConfig(sessionId: sessionId, enabled: true),
      preset: preset,
      pipelineSettings: pipeline,
      apiConfigs: apiConfigs,
      activeApiConfig: activeApiConfig,
    );
  }

  void _requireLedgerEnabled(StudioTurnConfigSnapshot turnConfig) {
    if (!turnConfig.ledgerEnabled) {
      throw const ManualStudioLedgerConfigException(
        'Studio Ledger is disabled in the active preset',
      );
    }
  }

  Future<MacroContext> _macroContext(
    String sessionId,
    String characterId,
    String userName,
  ) async {
    final character = await characterRepo.getById(characterId);
    return MacroContext(
      charName: character?.name ?? '',
      charDescription: character?.description,
      charScenario: character?.scenario,
      charPersonality: character?.personality,
      charMesExample: character?.mesExample,
      userName: userName,
      macroName: character?.macroName,
      charId: characterId,
      sessionId: sessionId,
    );
  }

  String _personaName(Iterable<ChatMessage> messages) {
    for (final message in messages.toList().reversed) {
      final name = message.personaName?.trim();
      if (name != null && name.isNotEmpty) return name;
    }
    return 'User';
  }

  Future<LedgerRunResult> _runForeground(
    Future<LedgerRunResult> Function() action,
  ) async {
    final lease = await acquireForegroundLease();
    try {
      return await action();
    } finally {
      await lease.release();
    }
  }

  Future<LedgerRunResult> _runTarget({
    required String sessionId,
    required List<ChatMessage> messages,
    required ChatMessage target,
    required StudioTurnConfigSnapshot turnConfig,
    required AuxApiConfig config,
    required MacroContext macroCtx,
    required FutureOr<bool> Function() isStillCurrent,
    FutureOr<bool> Function()? historicalRecoveryGuard,
  }) => _runForeground(
    () => ledger.run(
      sessionId: sessionId,
      turnConfig: turnConfig,
      config: config,
      finalAssistantText: target.content,
      recentHistoryText: _recentHistoryText(
        messages,
        upToMessageId: target.id,
        excludeMessageId: target.id,
      ),
      target: target,
      macroCtx: macroCtx,
      isStillCurrent: isStillCurrent,
      engine: StudioLedgerEngine.currentReconciled,
      historicalRecoveryGuard: historicalRecoveryGuard,
    ),
  );

  FutureOr<bool> Function() _targetOwnershipGuard(
    String sessionId,
    ChatMessage target,
  ) => () async {
    final current = await chatRepo.getById(sessionId);
    final message = current?.messages
        .where((item) => item.id == target.id)
        .firstOrNull;
    return message != null && _sameSelection(message, target);
  };

  bool _sameSelection(ChatMessage message, ChatMessage target) =>
      message.id == target.id &&
      message.swipeId == target.swipeId &&
      message.agentSwipeId == target.agentSwipeId &&
      message.content == target.content;

  ManualStudioLedgerResult _abortedManualResult(
    ChatMessage target,
    int startedAt,
  ) => ManualStudioLedgerResult(
    target: target,
    result: LedgerRunResult.aborted,
    startedAtMs: startedAt,
  );

  /// A rerun that never reaches the executor leaves no trace otherwise: the
  /// diagnostic row is what later tells an aborted attempt from a lost press.
  Future<void> _writeAbortedDiagnostic(
    String sessionId,
    ChatMessage target,
    String when,
  ) async {
    try {
      await trackerRepo.upsertValue(
        sessionId,
        '_ledger_diag:studio_ledger',
        'turn=${target.id} • manual rerun, aborted ($when: '
            'the message is no longer the one the run was prepared for)',
        scope: 'ledger_diagnostic',
        provenance:
            'message=${target.id}|swipe=${target.swipeId}|'
            'agentSwipe=${target.agentSwipeId}|manual-rerun-aborted=1',
      );
    } catch (error) {
      debugPrint(
        '[StudioLedger] aborted rerun diagnostic write failed: $error',
      );
    }
  }

  Future<void> _writeReconciliationDiagnostic({
    required String sessionId,
    required ChatMessage trigger,
    required LedgerReconciliationPlan plan,
    required LedgerRunResult result,
    String action = 'run',
  }) async {
    final attempts = result.attempts.isEmpty
        ? 'none'
        : result.attempts
              .map(
                (attempt) =>
                    '${attempt.attempt}:${attempt.status}'
                    '/http=${attempt.statusCode}/ms=${attempt.elapsedMs}'
                    '${attempt.error == null ? '' : '/error=${attempt.error}'}',
              )
              .join(',');
    try {
      await trackerRepo.upsertValue(
        sessionId,
        '_ledger_diag:studio_ledger_reconciliation',
        'trigger=${trigger.id} \u2022 range=${plan.startMessageId}..${plan.endMessage.id} '
            '\u2022 status=${result.status} \u2022 ops=${result.opsApplied} '
            '\u2022 elapsedMs=${result.elapsedMs} \u2022 model=${result.model ?? 'unknown'} '
            '\u2022 attempts=$attempts \u2022 action=$action \u2022 manual=1'
            '${result.error == null ? '' : ' \u2022 error=${result.error}'}',
        scope: 'ledger_diagnostic',
        provenance:
            'message=${trigger.id}|swipe=${trigger.swipeId}|'
            'agentSwipe=${trigger.agentSwipeId}|range=${plan.startMessageId}..'
            '${plan.endMessage.id}|action=$action|manual=1',
      );
    } catch (error) {
      debugPrint('[StudioLedger] manual diagnostic write failed: $error');
    }
  }
}

String _recentHistoryText(
  List<ChatMessage> messages, {
  int maxMessages = 10,
  String? upToMessageId,
  String? excludeMessageId,
}) {
  var source = messages;
  if (upToMessageId != null) {
    final idx = messages.indexWhere((m) => m.id == upToMessageId);
    if (idx >= 0) source = messages.sublist(0, idx + 1);
  }
  final eligible = source.where((message) {
    if (message.id == excludeMessageId) return false;
    if (message.role != 'user' && message.role != 'assistant') return false;
    if (message.isHidden || message.isError || message.isTyping) return false;
    return message.content.trim().isNotEmpty;
  }).toList();
  final start = eligible.length > maxMessages
      ? eligible.length - maxMessages
      : 0;
  final lines = <String>[];
  for (final msg in eligible.sublist(start)) {
    final content = CanonEvidenceText.forMessage(msg.role, msg.content).trim();
    if (content.isEmpty) continue;
    final role = msg.role == 'assistant' ? 'Assistant' : 'User';
    lines.add('$role: $content');
  }
  return lines.join('\n\n');
}
