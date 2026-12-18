import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/chat_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart'
    show ReconciliationRunValid;
import '../../../core/models/chat_message.dart';
import '../../../core/state/active_studio_preset_provider.dart';
import '../../../core/state/db_provider.dart';
import '../../../shared/theme/app_colors.dart';
import '../../../shared/widgets/glass_surface.dart';
import '../../../shared/widgets/glaze_action_button.dart';
import '../../../shared/widgets/glaze_bottom_sheet.dart';
import '../../../shared/widgets/glaze_expansion_tile.dart';
import '../../../shared/widgets/glaze_spinner.dart';
import '../../../shared/widgets/glaze_toast.dart';
import '../services/current_ledger_injection_preview_service.dart';
import '../services/manual_studio_ledger_service.dart';
import '../state/agent_ops_jobs_provider.dart';
import '../services/reconciler_view_service.dart';
import 'current_ledger_injection_preview.dart';

class AgenticReconcilerTab extends ConsumerStatefulWidget {
  const AgenticReconcilerTab({
    super.key,
    required this.sessionId,
    this.characterId,
    this.onShowSnapshot,
  });

  final String sessionId;
  final String? characterId;
  final ValueChanged<ChatMessage>? onShowSnapshot;

  @override
  ConsumerState<AgenticReconcilerTab> createState() =>
      _AgenticReconcilerTabState();
}

class _AgenticReconcilerTabState extends ConsumerState<AgenticReconcilerTab> {
  AgentOpsJobsNotifier get _jobs => ref.read(agentOpsJobsProvider.notifier);

  String get _ledgerKey => AgentOpsJobKeys.ledgerRerun(widget.sessionId);
  String get _reconciliationKey =>
      AgentOpsJobKeys.reconciliation(widget.sessionId);
  String _regenKey(String runId) =>
      AgentOpsJobKeys.reconciliationRegen(widget.sessionId, runId);

  /// Held in a provider, not in this State: a Ledger rerun or a reconciliation
  /// keeps going when the sheet is closed, so reopening it has to find the
  /// same spinner and the same guard against starting it twice. Read rather
  /// than watched — `build` subscribes only to this session's relevant flags.
  bool get _runningLedger => _jobs.isRunning(_ledgerKey);
  bool get _runningReconciliation => _jobs.isRunning(_reconciliationKey);
  bool get _regenerating => _jobs.isAnyRunning(
    AgentOpsJobKeys.reconciliationRegenScope(widget.sessionId),
  );
  // Used only while building a run row; individual spinners must also update
  // when the active run changes without changing the aggregate busy flag.
  bool _isRegenerating(String runId) => ref.watch(
    agentOpsJobsProvider.select((jobs) => jobs.contains(_regenKey(runId))),
  );

  Future<void> _refresh() async {
    final sessionId = widget.sessionId;
    final previewKey = (sessionId: sessionId, characterId: widget.characterId);
    ref.invalidate(reconcilerViewProvider(sessionId));
    ref.invalidate(currentLedgerInjectionPreviewProvider(previewKey));
    try {
      await ref.read(reconcilerEvidenceProvider(sessionId).future);
    } catch (_) {
      // The providers render the refresh error separately from the action.
    }
  }

  Future<ChatMessage?> _latestAssistant(ChatRepo repo, String sessionId) async {
    final session = await repo.getById(sessionId);
    for (final message
        in (session?.messages ?? const <ChatMessage>[]).reversed) {
      if (message.role == 'assistant' &&
          !message.isError &&
          !message.isTyping &&
          !message.isHidden &&
          message.content.trim().isNotEmpty) {
        return message;
      }
    }
    return null;
  }

  /// False when this job already runs. A foreground hold that fails is
  /// reported: the press used to end silently, with nothing started and no
  /// message, which looks exactly like a button that does not work.
  Future<bool> _startJob(String key, {required String failureKey}) async {
    final sessionId = widget.sessionId;
    try {
      return await _jobs.startWithForeground(key);
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          failureKey.tr(namedArgs: {'error': '$error'}),
          isError: true,
          position: ToastPosition.top,
        );
      }
      return false;
    }
  }

  Future<void> _runReconciliation() async {
    if (_runningReconciliation) return;
    // Captured before the await: `ref` is unusable once the widget is gone,
    // and the job still has to be cleared when it finishes.
    final jobs = _jobs;
    final sessionId = widget.sessionId;
    final key = _reconciliationKey;
    final service = ref.read(manualStudioLedgerServiceProvider);
    if (!await _startJob(key, failureKey: 'agent_ops_reconciliation_failed')) {
      return;
    }
    try {
      final outcome = await service.reconcile(sessionId);
      if (!mounted || widget.sessionId != sessionId) return;
      final result = outcome.result;
      GlazeToast.show(
        context,
        result.status == 'ok'
            ? 'agent_ops_reconciliation_completed'.tr(
                namedArgs: {'count': '${result.opsApplied}'},
              )
            : 'agent_ops_reconciliation_failed'.tr(
                namedArgs: {'error': result.error ?? result.status},
              ),
        isError: result.status != 'ok',
        position: ToastPosition.top,
      );
      await _refresh();
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          error is StateError &&
                  error.message ==
                      'The reconciliation endpoint is not committed'
              ? 'agent_ops_missing_ledger_blocks_reconciliation'.tr()
              : 'agent_ops_reconciliation_failed'.tr(
                  namedArgs: {'error': '$error'},
                ),
          isError: true,
          position: ToastPosition.top,
        );
      }
    } finally {
      await jobs.finishWithForeground(key);
    }
  }

  Future<void> _rerunLedger({
    ChatMessage? missingTarget,
    List<ChatMessage>? missingChain,
    Map<String, int>? messageOrdinals,
  }) async {
    if (_runningLedger || _runningReconciliation || _regenerating) return;
    final jobs = _jobs;
    final sessionId = widget.sessionId;
    final key = _ledgerKey;
    final service = ref.read(manualStudioLedgerServiceProvider);
    final chatRepo = ref.read(chatRepoProvider);
    if (!await _startJob(key, failureKey: 'agent_ops_ledger_rerun_failed')) {
      return;
    }
    try {
      final ManualStudioLedgerResult outcome;
      if (missingTarget != null) {
        outcome = await service.rerunMissingForReconciliation(
          sessionId,
          expectedEndpoint: missingTarget,
          expectedChain: missingChain,
        );
      } else {
        final target = await _latestAssistant(chatRepo, sessionId);
        if (target == null) return;
        outcome = await service.rerun(sessionId: sessionId, target: target);
      }
      if (!mounted || widget.sessionId != sessionId) return;
      final result = outcome.result;
      final success = missingTarget == null
          ? 'agent_ops_ledger_rerun_completed'.tr(
              namedArgs: {'count': '${result.opsApplied}'},
            )
          : 'agent_ops_missing_ledger_recovery_completed'.tr();
      GlazeToast.show(
        context,
        result.status == 'ok'
            ? success
            : missingTarget != null
            ? 'agent_ops_missing_ledger_recovery_failed'.tr(
                namedArgs: {
                  'message': '${messageOrdinals?[outcome.target.id] ?? '?'}',
                  'error': result.error ?? result.status,
                },
              )
            : 'agent_ops_ledger_rerun_failed'.tr(
                namedArgs: {'error': result.error ?? result.status},
              ),
        isError: result.status != 'ok',
        position: ToastPosition.top,
      );
      await _refresh();
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          'agent_ops_ledger_rerun_failed'.tr(namedArgs: {'error': '$error'}),
          isError: true,
          position: ToastPosition.top,
        );
        if (missingTarget != null) await _refresh();
      }
    } finally {
      await jobs.finishWithForeground(key);
    }
  }

  Future<void> _regenerate(ReconciliationRunView run) async {
    if (_regenerating) return;
    final sessionId = widget.sessionId;
    final confirmed = await GlazeBottomSheet.show<bool>(
      context,
      title: 'agent_ops_regenerate_title'.tr(),
      bigInfo: BottomSheetBigInfo(
        icon: Icons.refresh_outlined,
        description: 'agent_ops_regenerate_body'.tr(
          namedArgs: {'commit': _runLabel(run)},
        ),
      ),
      items: [
        BottomSheetItem(
          label: 'agent_ops_regenerate'.tr(),
          centered: true,
          onTap: () => Navigator.of(context, rootNavigator: true).pop(true),
        ),
        BottomSheetItem(
          label: 'btn_cancel'.tr(),
          centered: true,
          onTap: () => Navigator.of(context, rootNavigator: true).pop(false),
        ),
      ],
    );
    if (confirmed != true ||
        !mounted ||
        widget.sessionId != sessionId ||
        _runningReconciliation ||
        _runningLedger ||
        _regenerating) {
      return;
    }
    final jobs = _jobs;
    final key = _regenKey(run.row.id);
    final service = ref.read(manualStudioLedgerServiceProvider);
    if (!await _startJob(key, failureKey: 'agent_ops_regeneration_failed')) {
      return;
    }
    try {
      final outcome = await service.regenerateLatest(
        sessionId: sessionId,
        expectedRunId: run.row.id,
      );
      if (!mounted || widget.sessionId != sessionId) return;
      final result = outcome.result;
      GlazeToast.show(
        context,
        result.status == 'ok'
            ? result.opsApplied == 0
                  ? 'agent_ops_regeneration_unchanged'.tr()
                  : 'agent_ops_regeneration_completed'.tr(
                      namedArgs: {'count': '${result.opsApplied}'},
                    )
            : 'agent_ops_regeneration_failed'.tr(
                namedArgs: {
                  'error': _localizedRegenerationError(
                    result.error ?? result.status,
                  ),
                },
              ),
        isError: result.status != 'ok',
        position: ToastPosition.top,
      );
      await _refresh();
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          'agent_ops_regeneration_failed'.tr(namedArgs: {'error': '$error'}),
          isError: true,
          position: ToastPosition.top,
        );
      }
    } finally {
      await jobs.finishWithForeground(key);
    }
  }

  String _localizedRegenerationError(String error) => switch (error) {
    'Another reconciliation is already running for this session' =>
      'agent_ops_reconciliation_busy'.tr(),
    'An applied Card Rewriter proposal depends on this reconciliation' =>
      'agent_ops_regeneration_applied_dependency'.tr(),
    _ => error,
  };

  @override
  Widget build(BuildContext context) {
    ref.watch(
      agentOpsJobsProvider.select(
        (jobs) => (
          jobs.contains(_ledgerKey),
          jobs.contains(_reconciliationKey),
          jobs.any(
            (key) => key.startsWith(
              AgentOpsJobKeys.reconciliationRegenScope(widget.sessionId),
            ),
          ),
        ),
      ),
    );
    final ledgerEnabled =
        ref.watch(studioPresetProvider).value?.agentEnabled['ledger'] != false;
    // Any Ledger work in flight — including a regeneration started from a
    // commit row — locks every run action: they all write the same chain.
    final busy =
        !ledgerEnabled ||
        _runningLedger ||
        _runningReconciliation ||
        _regenerating;
    final snapshot = ref.watch(reconcilerViewProvider(widget.sessionId));
    final evidenceState = ref.watch(
      reconcilerEvidenceProvider(widget.sessionId),
    );
    // Never classify newly loaded rows using the previous page's evidence.
    final evidence = snapshot.isLoading || evidenceState.isLoading
        ? null
        : evidenceState.asData?.value;
    final missingTarget = evidence?.missingLedgerTarget;
    final missingChain = evidence?.missingLedgerChain ?? const <ChatMessage>[];
    final evidenceIsValid = evidence?.integrity is ReconciliationRunValid;
    final checking = snapshot.isLoading || evidenceState.isLoading;
    final service = ref.watch(reconcilerViewServiceProvider);
    final sessionId = widget.sessionId;
    return snapshot.when(
      loading: () => const Center(child: GlazeSpinner()),
      error: (error, _) => _ErrorState(error: error, onRetry: _refresh),
      data: (data) => RefreshIndicator(
        onRefresh: _refresh,
        child: CustomScrollView(
          key: PageStorageKey(('reconciler', sessionId)),
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
              sliver: SliverMainAxisGroup(
                slivers: [
                  SliverToBoxAdapter(
                    child: Column(
                      children: [
                        GlassSurface(
                          borderRadius: BorderRadius.circular(14),
                          child: Padding(
                            padding: const EdgeInsets.all(12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  !data.chainIsValid ||
                                          (evidence != null &&
                                              evidence.integrity
                                                  is! ReconciliationRunValid)
                                      ? 'agent_ops_chain_integrity_failure'.tr()
                                      : evidence == null
                                      ? 'agent_ops_commits'.tr()
                                      : 'agent_ops_current_commits'.tr(
                                          namedArgs: {
                                            'count':
                                                '${evidence.logicalIds.length}',
                                          },
                                        ),
                                  style: Theme.of(context).textTheme.titleSmall,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  data.checkpoint == null
                                      ? 'agent_ops_no_checkpoint'.tr()
                                      : evidence?.messageOrdinals[data
                                                .checkpoint!
                                                .endMessageId] ==
                                            null
                                      ? 'agent_ops_checkpoint_count'.tr(
                                          namedArgs: {
                                            'count':
                                                '${data.checkpoint!.messageIds.length}',
                                          },
                                        )
                                      : 'agent_ops_checkpoint'.tr(
                                          namedArgs: {
                                            'count':
                                                '${data.checkpoint!.messageIds.length}',
                                            'messageNumber':
                                                '${evidence?.messageOrdinals[data.checkpoint!.endMessageId] ?? '?'}',
                                          },
                                        ),
                                  style: TextStyle(
                                    color: context.cs.onSurfaceVariant,
                                    fontSize: 12,
                                  ),
                                ),
                                if (checking ||
                                    evidence != null &&
                                        !evidence.reconciliationDue)
                                  Text(
                                    (checking
                                            ? 'agent_ops_checking_reconciliation'
                                            : 'agent_ops_no_reconciliation_due')
                                        .tr(),
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: [
                                    if (_runningReconciliation ||
                                        (evidence?.reconciliationDue == true &&
                                            missingTarget == null &&
                                            evidenceIsValid))
                                      GlazeActionButton(
                                        icon: Icons.rule_folder_outlined,
                                        label: 'agent_ops_run_reconciliation'
                                            .tr(),
                                        tone: GlazeActionTone.primary,
                                        busy: _runningReconciliation,
                                        onTap: busy ? null : _runReconciliation,
                                      ),
                                    if (missingTarget != null)
                                      Text(
                                        'agent_ops_historical_ledger_gap'.tr(
                                          namedArgs: {
                                            'message':
                                                '${evidence?.messageOrdinals[missingTarget.id] ?? '?'}',
                                          },
                                        ),
                                      ),
                                    if (evidenceIsValid &&
                                        evidence?.readyLedgerEndpoint != null &&
                                        widget.onShowSnapshot != null)
                                      GlazeActionButton(
                                        icon: Icons.history_edu_outlined,
                                        label: 'agent_ops_show_ledger_snapshots'
                                            .tr(),
                                        onTap: busy
                                            ? null
                                            : () => widget.onShowSnapshot!(
                                                evidence!.readyLedgerEndpoint!,
                                              ),
                                      ),
                                    if (missingTarget != null &&
                                        missingChain.isEmpty)
                                      Text(
                                        'agent_ops_missing_ledger_no_basis'
                                            .tr(),
                                      ),
                                    if (evidence != null)
                                      GlazeActionButton(
                                        icon: Icons.replay_outlined,
                                        maxLabelLines: missingChain.length > 1
                                            ? null
                                            : 1,
                                        label:
                                            (missingTarget == null
                                                    ? 'agent_ops_rerun_ledger'
                                                    : missingChain.length > 1
                                                    ? 'agent_ops_run_missing_ledger_chain'
                                                    : 'agent_ops_run_missing_ledger')
                                                .tr(),
                                        busy: _runningLedger,
                                        onTap:
                                            busy ||
                                                (missingTarget != null &&
                                                    (!data.chainIsValid ||
                                                        !evidenceIsValid ||
                                                        missingChain.isEmpty))
                                            ? null
                                            : () => _rerunLedger(
                                                missingTarget: missingTarget,
                                                missingChain: missingChain,
                                                messageOrdinals:
                                                    evidence.messageOrdinals,
                                              ),
                                      ),
                                    if (evidence?.regenerationTarget
                                        case final target?)
                                      GlazeActionButton(
                                        icon: Icons.refresh_outlined,
                                        label: 'agent_ops_regenerate'.tr(),
                                        busy: _isRegenerating(target.id),
                                        onTap: busy || !data.chainIsValid
                                            ? null
                                            : () => _regenerate(
                                                ReconciliationRunView(
                                                  target,
                                                  integrity:
                                                      evidence!.integrity,
                                                  evidence: evidence,
                                                ),
                                              ),
                                      ),
                                  ],
                                ),
                                if (evidenceState.error case final error?)
                                  _ErrorState(error: error, onRetry: _refresh),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 14),
                        CurrentLedgerInjectionPreviewCard(
                          sessionId: widget.sessionId,
                          characterId: widget.characterId,
                        ),
                      ],
                    ),
                  ),
                  _ReconcilerList<ReconciliationCommitSummary>(
                    key: ObjectKey(data.commits.rows),
                    initial: data.commits,
                    title: 'agent_ops_commits'.tr(),
                    empty: 'agent_ops_no_commits'.tr(),
                    cursorOf: (row) => (createdAt: row.createdAt, id: row.id),
                    loadMore: (cursor) =>
                        service.loadMoreCommits(sessionId, cursor),
                    buildRow: (row) => _RunTile(
                      key: ValueKey(row.id),
                      sessionId: sessionId,
                      run: ReconciliationRunView(
                        row,
                        integrity: evidence?.integrity ?? data.integrity,
                        evidence: evidence,
                      ),
                    ),
                  ),
                  _ReconcilerList<LedgerDebugSummary>(
                    key: ObjectKey(data.debugRuns.rows),
                    initial: data.debugRuns,
                    title: 'agent_ops_parsing_attempts'.tr(),
                    empty: 'agent_ops_no_responses'.tr(),
                    cursorOf: (row) => (createdAt: row.createdAt, id: row.id),
                    loadMore: (cursor) =>
                        service.loadMoreDebugRuns(sessionId, cursor),
                    buildRow: (row) => _DebugTile(
                      key: ValueKey(row.id),
                      sessionId: sessionId,
                      row: row,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReconcilerList<T> extends StatefulWidget {
  const _ReconcilerList({
    super.key,
    required this.initial,
    required this.title,
    required this.empty,
    required this.cursorOf,
    required this.loadMore,
    required this.buildRow,
  });
  final ReconcilerPage<T> initial;
  final String title;
  final String empty;
  final ReconcilerCursor Function(T) cursorOf;
  final Future<ReconcilerPage<T>> Function(ReconcilerCursor) loadMore;
  final Widget Function(T) buildRow;

  @override
  State<_ReconcilerList<T>> createState() => _ReconcilerListState<T>();
}

class _ReconcilerListState<T> extends State<_ReconcilerList<T>> {
  late List<T> _rows = widget.initial.rows;
  late int _remaining = widget.initial.remaining;
  bool _loading = false;
  Object? _error;

  Future<void> _loadMore() async {
    if (_loading || _remaining == 0 || _rows.isEmpty) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.loadMore(widget.cursorOf(_rows.last));
      if (!mounted) return;
      setState(() {
        _rows = [..._rows, ...page.rows];
        _remaining = page.remaining;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) => SliverMainAxisGroup(
    slivers: [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.only(top: 14, bottom: 6),
          child: Text(
            widget.title,
            style: Theme.of(context).textTheme.titleSmall,
          ),
        ),
      ),
      if (_rows.isEmpty)
        SliverToBoxAdapter(child: _EmptyState(text: widget.empty))
      else
        SliverList.builder(
          itemCount: _rows.length,
          itemBuilder: (_, index) => widget.buildRow(_rows[index]),
        ),
      if (_remaining > 0)
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_error case final error?)
                Text(
                  'agent_ops_reconciler_load_failed'.tr(
                    namedArgs: {'error': '$error'},
                  ),
                ),
              GlazeActionButton(
                icon: Icons.expand_more,
                label: 'agent_ops_snapshot_load_more'.tr(
                  namedArgs: {'count': '$_remaining'},
                ),
                busy: _loading,
                onTap: _loading ? null : _loadMore,
              ),
            ],
          ),
        ),
    ],
  );
}

class _RunTile extends StatelessWidget {
  const _RunTile({super.key, required this.sessionId, required this.run});

  final String sessionId;
  final ReconciliationRunView run;

  @override
  Widget build(BuildContext context) {
    final (icon, color, status) = switch (run.status) {
      ReconciliationRunViewStatus.unchecked => (
        Icons.fact_check_outlined,
        context.cs.onSurfaceVariant,
        'agent_ops_reconciliation_evidence_unchecked'.tr(),
      ),
      ReconciliationRunViewStatus.current => (
        Icons.check_circle_outline,
        context.cs.primary,
        'agent_ops_status_current'.tr(),
      ),
      ReconciliationRunViewStatus.invalidated => (
        Icons.block_outlined,
        context.cs.error,
        'agent_ops_status_invalidated'.tr(),
      ),
      ReconciliationRunViewStatus.stale => (
        Icons.history_toggle_off,
        context.cs.tertiary,
        'agent_ops_status_stale'.tr(),
      ),
      ReconciliationRunViewStatus.chainCorrupt => (
        Icons.warning_amber_rounded,
        context.cs.error,
        'agent_ops_status_chain_corrupt'.tr(),
      ),
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: GlazeExpansionTile(
        surface: true,
        leading: Icon(icon, size: 20, color: color),
        title: Text(_runLabel(run)),
        subtitle: Text(
          'agent_ops_commit_summary'.tr(
            namedArgs: {
              'status': status,
              'count': '${run.approximateOperations.length}',
            },
          ),
        ),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        childrenBuilder: (context) => [
          _MonoDetail(label: 'agent_ops_run_id'.tr(), value: run.row.id),
          _MonoDetail(
            label: 'agent_ops_range_hash'.tr(),
            value: run.row.rangeHash,
          ),
          _MonoDetail(
            label: 'agent_ops_chain_hash'.tr(),
            value: run.row.chainHash,
          ),
          if (run.row.invalidationReason case final reason?)
            _MonoDetail(label: 'agent_ops_invalidation'.tr(), value: reason),
          const SizedBox(height: 6),
          _RunEffectBody(sessionId: sessionId, run: run),
        ],
      ),
    );
  }
}

class _RunEffectBody extends ConsumerWidget {
  const _RunEffectBody({required this.sessionId, required this.run});
  final String sessionId;
  final ReconciliationRunView run;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = reconcilerEffectDetailProvider((
      sessionId: sessionId,
      id: run.row.id,
    ));
    return ref
        .watch(provider)
        .when(
          loading: () => const Center(child: GlazeSpinner()),
          error: (error, _) => _ErrorState(
            error: error,
            onRetry: () async => ref.invalidate(provider),
          ),
          data: (effect) => effect != null
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _MonoDetail(
                      label: 'agent_ops_before_state'.tr(),
                      value: effect.beforeStateHash,
                    ),
                    _MonoDetail(
                      label: 'agent_ops_after_state'.tr(),
                      value: effect.afterStateHash,
                    ),
                    const SizedBox(height: 6),
                    SelectableText(
                      effect.actualEffectsJson,
                      style: TextStyle(
                        color: context.cs.onSurfaceVariant,
                        fontFamily: 'monospace',
                        fontSize: 11,
                      ),
                    ),
                  ],
                )
              : Text(
                  run.approximateOperations.isEmpty
                      ? 'agent_ops_exact_diff_unavailable'.tr()
                      : 'agent_ops_approximate_operations'.tr(
                          namedArgs: {
                            'operations': run.approximateOperations.join('\n'),
                          },
                        ),
                  style: TextStyle(
                    color: context.cs.onSurfaceVariant,
                    fontFamily: 'monospace',
                    fontSize: 11,
                  ),
                ),
        );
  }
}

class _DebugTile extends StatelessWidget {
  const _DebugTile({super.key, required this.sessionId, required this.row});

  final String sessionId;
  final LedgerDebugSummary row;

  @override
  Widget build(BuildContext context) {
    final failed = row.status != 'ok' || row.parseFailure != 'none';
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: GlazeExpansionTile(
        surface: true,
        leading: Icon(
          failed ? Icons.error_outline : Icons.data_object,
          size: 20,
          color: failed ? context.cs.error : context.cs.primary,
        ),
        title: Text('${row.status} · ${row.model}'),
        subtitle: Text(
          failed
              ? row.failurePreview ?? row.parseFailure
              : 'agent_ops_parsed'.tr(),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        childrenBuilder: (context) => [
          _MonoDetail(label: 'agent_ops_endpoint'.tr(), value: row.messageId),
          _MonoDetail(label: 'agent_ops_parse'.tr(), value: row.parseFailure),
          const SizedBox(height: 6),
          _DebugBody(sessionId: sessionId, id: row.id),
        ],
      ),
    );
  }
}

class _DebugBody extends ConsumerWidget {
  const _DebugBody({required this.sessionId, required this.id});
  final String sessionId;
  final String id;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final provider = reconcilerDebugDetailProvider((
      sessionId: sessionId,
      id: id,
    ));
    return ref
        .watch(provider)
        .when(
          loading: () => const Center(child: GlazeSpinner()),
          error: (error, _) => _ErrorState(
            error: error,
            onRetry: () async => ref.invalidate(provider),
          ),
          data: (row) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                row?.responseText ?? 'agent_ops_raw_response_unavailable'.tr(),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
              if (row?.repairResponseText case final repair?) ...[
                const SizedBox(height: 10),
                Text('agent_ops_repair_response'.tr()),
                SelectableText(
                  repair,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
                ),
              ],
            ],
          ),
        );
  }
}

class _MonoDetail extends StatelessWidget {
  const _MonoDetail({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 3),
    child: SelectableText(
      '$label: $value',
      style: TextStyle(
        color: context.cs.onSurfaceVariant,
        fontFamily: 'monospace',
        fontSize: 11,
      ),
    ),
  );
}

class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 20),
    child: Center(
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: TextStyle(color: context.cs.onSurfaceVariant, fontSize: 12),
      ),
    ),
  );
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'agent_ops_reconciler_load_failed'.tr(
              namedArgs: {'error': '$error'},
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          GlazeActionButton(
            icon: Icons.refresh,
            label: 'btn_retry'.tr(),
            onTap: onRetry,
          ),
        ],
      ),
    ),
  );
}

String _runLabel(ReconciliationRunView run) {
  final first = run.firstMessageOrdinal;
  final last = run.lastMessageOrdinal;
  if (first == null || last == null) {
    return 'agent_ops_commit_messages'.tr(
      namedArgs: {
        'ordinal': '${run.row.ordinal}',
        'count': '${run.messageIds.length}',
      },
    );
  }
  return 'agent_ops_commit_range'.tr(
    namedArgs: {
      'ordinal': '${run.row.ordinal}',
      'start': '$first',
      'end': '$last',
    },
  );
}
