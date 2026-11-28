import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/card_evolution_collector_run_repo.dart';
import '../../../core/db/repositories/card_evolution_observation_repo.dart';
import '../../../core/state/card_rewriter_providers.dart';
import '../../../shared/theme/app_colors.dart';
import '../../../shared/widgets/glass_surface.dart';
import '../../../shared/widgets/glaze_action_button.dart';
import '../../../shared/widgets/glaze_bottom_sheet.dart';
import '../../../shared/widgets/glaze_expansion_tile.dart';
import '../../../shared/widgets/glaze_spinner.dart';
import '../../../shared/widgets/glaze_text_field.dart';
import '../../../shared/widgets/glaze_toast.dart';
import '../services/collector_view_service.dart';
import '../services/prompt_capture_view_service.dart';
import '../state/agent_ops_jobs_provider.dart';

class AgenticCollectorTab extends ConsumerStatefulWidget {
  const AgenticCollectorTab({super.key, required this.sessionId});

  final String sessionId;

  @override
  ConsumerState<AgenticCollectorTab> createState() =>
      _AgenticCollectorTabState();
}

class _AgenticCollectorTabState extends ConsumerState<AgenticCollectorTab> {
  bool _checkCadence = false;

  @override
  void didUpdateWidget(covariant AgenticCollectorTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId != widget.sessionId) _checkCadence = false;
  }

  String get _pendingKey => AgentOpsJobKeys.collectorPending(widget.sessionId);
  String _recoveryKey(String runId) =>
      AgentOpsJobKeys.collectorRecovery(widget.sessionId, runId);

  AgentOpsJobsNotifier get _jobs => ref.read(agentOpsJobsProvider.notifier);

  /// Callbacks read the current flags; `build` subscribes only to this session's
  /// pending/recovery flags rather than every job in the app.
  bool get _runningPending => _jobs.isRunning(_pendingKey);
  bool get _recovering => _jobs.isAnyRunning(
    AgentOpsJobKeys.collectorRecoveryScope(widget.sessionId),
  );
  Future<void> _runPendingCollectors() async {
    if (_runningPending || _recovering) return;
    // Held in a provider, not in this State: the run keeps going when the
    // sheet is closed, so reopening it has to find the same spinner and the
    // same guard against starting it twice. The notifier is captured up front
    // because `ref` is unusable once the widget is gone.
    final jobs = _jobs;
    final sessionId = widget.sessionId;
    final key = _pendingKey;
    final service = ref.read(automatedCardEvolutionServiceProvider);
    var started = false;
    try {
      if (!(started = await jobs.startWithForeground(key))) return;
      final outcome = await service.runPendingCollectors(sessionId);
      if (!mounted || widget.sessionId != sessionId) return;
      _refresh();
      final isFailure = const {
        'disabled',
        'collectorUnavailable',
        'unexpectedFailure',
      }.contains(outcome.kind);
      GlazeToast.show(
        context,
        _pendingRunMessage(outcome.kind, outcome.detail),
        isError: isFailure,
      );
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          'agent_ops_collector_run_failed'.tr(namedArgs: {'error': '$error'}),
          isError: true,
        );
      }
    } finally {
      if (started) await jobs.finishWithForeground(key);
    }
  }

  Future<void> _retryCollector(String runId, {bool exact = false}) async {
    if (_runningPending || _recovering) {
      return;
    }
    final jobs = _jobs;
    final sessionId = widget.sessionId;
    final key = _recoveryKey(runId);
    final service = ref.read(automatedCardEvolutionServiceProvider);
    var started = false;
    try {
      if (!(started = await jobs.startWithForeground(key))) return;
      final outcome = exact
          ? await service.retryFailedCollector(runId)
          : await service.rebuildFailedCollector(runId);
      if (!mounted || widget.sessionId != sessionId) return;
      _refresh();
      GlazeToast.show(
        context,
        _recoveryMessage(outcome.kind, outcome.detail),
        isError: !const {
          'collectorCompleted',
          'persisted',
          'alreadyCompleted',
        }.contains(outcome.kind),
      );
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          'agent_ops_collector_retry_failed'.tr(namedArgs: {'error': '$error'}),
          isError: true,
        );
      }
    } finally {
      if (started) await jobs.finishWithForeground(key);
    }
  }

  Future<void> _correct(CollectorRunView run) async {
    if (_runningPending || _recovering) return;
    final sessionId = widget.sessionId;
    final controller = TextEditingController(text: run.latestResponse ?? '');
    String? response;
    await GlazeBottomSheet.show<void>(
      context,
      title: 'agent_ops_collector_correct_title'.tr(),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('agent_ops_collector_correct_body'.tr()),
            const SizedBox(height: 12),
            GlazeTextField(
              controller: controller,
              maxLines: 12,
              hint: '{"observations": []}',
            ),
            const SizedBox(height: 12),
            GlazeActionButton(
              icon: Icons.check_rounded,
              label: 'agent_ops_validate_apply'.tr(),
              tone: GlazeActionTone.primary,
              expand: true,
              onTap: () {
                response = controller.text.trim();
                Navigator.of(context, rootNavigator: true).pop();
              },
            ),
          ],
        ),
      ),
    );
    controller.dispose();
    if (!mounted ||
        widget.sessionId != sessionId ||
        response == null ||
        response!.isEmpty ||
        _runningPending ||
        _recovering) {
      return;
    }
    final jobs = _jobs;
    final key = _recoveryKey(run.row.id);
    final service = ref.read(automatedCardEvolutionServiceProvider);
    var started = false;
    try {
      if (!(started = await jobs.startWithForeground(key))) return;
      final outcome = await service.correctFailedCollector(
        run.row.id,
        response: response!,
      );
      if (!mounted || widget.sessionId != sessionId) return;
      _refresh();
      GlazeToast.show(context, _recoveryMessage(outcome.kind, outcome.detail));
    } catch (error) {
      if (mounted && widget.sessionId == sessionId) {
        GlazeToast.show(
          context,
          'agent_ops_collector_correction_failed'.tr(
            namedArgs: {'error': '$error'},
          ),
        );
      }
    } finally {
      if (started) await jobs.finishWithForeground(key);
    }
  }

  void _refresh() {
    ref.invalidate(collectorViewProvider(widget.sessionId));
    ref.invalidate(promptCaptureViewsProvider(widget.sessionId));
  }

  static String _recoveryMessage(String kind, String? detail) => switch (kind) {
    'collectorCompleted' => 'agent_ops_collector_recovery_completed'.tr(),
    'persisted' ||
    'alreadyCompleted' => 'agent_ops_collector_proposal_ready'.tr(),
    'exactCaptureUnavailable' ||
    'collectorPromptChanged' => 'agent_ops_collector_use_fresh_retry'.tr(),
    'staleInput' => detail ?? 'agent_ops_collector_evidence_changed'.tr(),
    'collectorEvidenceStale' => 'agent_ops_collector_evidence_changed'.tr(),
    'parserRejected' => detail ?? 'agent_ops_collector_response_invalid'.tr(),
    _ =>
      detail ??
          'agent_ops_collector_recovery_stopped'.tr(namedArgs: {'kind': kind}),
  };

  static String _pendingRunMessage(String kind, String? detail) =>
      switch (kind) {
        'collectorCompleted' => 'agent_ops_collector_run_completed'.tr(),
        'collectorUpToDate' => 'agent_ops_collector_up_to_date'.tr(),
        'persisted' ||
        'alreadyCompleted' => 'agent_ops_collector_proposal_ready'.tr(),
        _ =>
          detail ??
              'agent_ops_collector_run_stopped'.tr(namedArgs: {'kind': kind}),
      };

  @override
  Widget build(BuildContext context) {
    ref.watch(
      agentOpsJobsProvider.select(
        (jobs) => (
          jobs.contains(_pendingKey),
          jobs.any(
            (key) => key.startsWith(
              AgentOpsJobKeys.collectorRecoveryScope(widget.sessionId),
            ),
          ),
        ),
      ),
    );
    final sessionId = widget.sessionId;
    final view = collectorViewProvider(sessionId);
    final service = ref.watch(collectorViewServiceProvider);
    final snapshot = ref.watch(view);
    return snapshot.when(
      loading: () => const Center(child: GlazeSpinner()),
      error: (error, _) => Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'agent_ops_collector_load_failed'.tr(
                  namedArgs: {'error': '$error'},
                ),
              ),
              const SizedBox(height: 8),
              GlazeActionButton(
                icon: Icons.refresh,
                label: 'btn_retry'.tr(),
                onTap: () =>
                    ref.invalidate(collectorViewProvider(widget.sessionId)),
              ),
            ],
          ),
        ),
      ),
      data: (data) =>
          _buildLists(context, data, service, sessionId, snapshot.isLoading),
    );
  }

  Widget _buildLists(
    BuildContext context,
    CollectorViewSnapshot data,
    CollectorViewService service,
    String sessionId,
    bool refreshing,
  ) {
    final cadenceQuery = collectorCadenceProvider(sessionId);
    final cadence = _checkCadence ? ref.watch(cadenceQuery) : null;
    final starts = cadence?.asData?.value.startOrdinals;
    return RefreshIndicator(
      onRefresh: () async {
        final view = collectorViewProvider(sessionId);
        ref.invalidate(view);
        try {
          await ref.read(view.future);
        } catch (_) {
          // The first-page error is rendered by the provider consumer.
        }
      },
      child: CustomScrollView(
        key: PageStorageKey(('collector', sessionId)),
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 24),
            sliver: SliverMainAxisGroup(
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      GlassSurface(
                        borderRadius: BorderRadius.circular(14),
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Row(
                            children: [
                              _SummaryValue(
                                label: 'agent_ops_runs'.tr(),
                                value:
                                    '${data.runPage.rows.length + data.runPage.remaining}',
                              ),
                              _SummaryValue(
                                label: 'agent_ops_completed'.tr(),
                                value: '${data.completedCount}',
                              ),
                              _SummaryValue(
                                label: 'agent_ops_observations'.tr(),
                                value:
                                    '${data.observationPage.rows.length + data.observationPage.remaining}',
                              ),
                            ],
                          ),
                        ),
                      ),
                      if (data.blockingFailedRun case final failed?) ...[
                        const SizedBox(height: 10),
                        GlazeExpansionTile(
                          surface: true,
                          leading: Icon(
                            Icons.error_outline,
                            color: context.cs.error,
                          ),
                          title: Text(
                            'agent_ops_collector_blocked'.tr(
                              namedArgs: {
                                'ordinal': '${failed.ordinal}',
                                'reason':
                                    failed.code ?? 'agent_ops_unknown'.tr(),
                                'detail': '',
                              },
                            ),
                          ),
                          childrenBuilder: (_) => [_runDetails(failed.id)],
                        ),
                        const SizedBox(height: 6),
                        GlazeActionButton(
                          icon: Icons.refresh,
                          label: 'agent_ops_retry_collector_fresh'.tr(),
                          tone: GlazeActionTone.primary,
                          busy: _jobs.isRunning(_recoveryKey(failed.id)),
                          onTap: refreshing || _runningPending || _recovering
                              ? null
                              : () => _retryCollector(failed.id),
                        ),
                      ],
                      const SizedBox(height: 10),
                      if (cadence == null)
                        GlazeActionButton(
                          icon: Icons.search,
                          label: 'agent_ops_collector_check_pending'.tr(),
                          onTap: () => setState(() => _checkCadence = true),
                        )
                      else
                        cadence.when(
                          skipLoadingOnRefresh: false,
                          loading: () => const Center(child: GlazeSpinner()),
                          error: (error, _) => _CollectorLoadError(
                            error: error,
                            onRetry: () => ref.invalidate(cadenceQuery),
                          ),
                          data: (result) => result.pending == 0
                              ? Text('agent_ops_collector_up_to_date'.tr())
                              : GlazeActionButton(
                                  icon: Icons.play_arrow_outlined,
                                  label: 'agent_ops_run_collector'.tr(
                                    namedArgs: {'count': '${result.pending}'},
                                  ),
                                  tone: GlazeActionTone.primary,
                                  busy: _runningPending,
                                  onTap:
                                      _recovering ||
                                          data.blockingFailedRun != null
                                      ? null
                                      : _runPendingCollectors,
                                ),
                        ),
                      const SizedBox(height: 14),
                      Text(
                        'agent_ops_collector_runs'.tr(),
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 6),
                    ],
                  ),
                ),
                _CollectorSection<CollectorRunSummary>(
                  initial: data.runPage,
                  keyOf: (row) => row.id,
                  loadMore: (row) =>
                      service.loadRuns(sessionId, beforeOrdinal: row.ordinal),
                  empty: 'agent_ops_no_collector_runs'.tr(),
                  tile: (run) => Padding(
                    key: ValueKey(run.id),
                    padding: const EdgeInsets.only(bottom: 6),
                    child: GlazeExpansionTile(
                      surface: true,
                      leading: Icon(
                        switch (run.status) {
                          'completed' => Icons.check_circle_outline,
                          'failed' => Icons.error_outline,
                          _ => Icons.hourglass_top,
                        },
                        size: 20,
                        color: switch (run.status) {
                          'completed' => context.cs.primary,
                          'failed' => context.cs.error,
                          _ => context.cs.tertiary,
                        },
                      ),
                      title: Text(
                        _collectorRunLabel(
                          run,
                          starts?[run.reconciliationRunId],
                        ),
                      ),
                      subtitle: Text(_collectorStatusLabel(run.status)),
                      childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                      childrenBuilder: (_) => [_runDetails(run.id)],
                    ),
                  ),
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 14, bottom: 6),
                    child: Text(
                      'agent_ops_observations'.tr(),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                ),
                _CollectorSection<CollectorObservationSummary>(
                  initial: data.observationPage,
                  keyOf: (row) => row.cursor.id,
                  loadMore: (row) =>
                      service.loadObservations(sessionId, before: row.cursor),
                  empty: 'agent_ops_no_observations'.tr(),
                  tile: (row) => _ObservationTile(
                    key: ValueKey(row.cursor.id),
                    sessionId: sessionId,
                    observation: row,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _runDetails(String id) {
    final query = collectorRunDetailsProvider((
      sessionId: widget.sessionId,
      id: id,
    ));
    return Consumer(
      builder: (context, ref, _) => ref
          .watch(query)
          .when(
            loading: () => const GlazeSpinner(),
            error: (error, _) => _CollectorLoadError(
              error: error,
              onRetry: () => ref.invalidate(query),
            ),
            data: (run) => run == null
                ? Text('agent_ops_unavailable'.tr())
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _Detail(
                        label: 'agent_ops_run_id'.tr(),
                        value: run.row.id,
                      ),
                      _Detail(
                        label: 'agent_ops_reconciliation'.tr(),
                        value: run.row.reconciliationRunId,
                      ),
                      _Detail(
                        label: 'agent_ops_range_hash'.tr(),
                        value: run.row.rangeHash,
                      ),
                      _Detail(
                        label: 'agent_ops_input_hash'.tr(),
                        value: run.row.inputHash,
                      ),
                      _Detail(
                        label: 'agent_ops_output_hash'.tr(),
                        value:
                            run.row.modelOutputHash ??
                            'agent_ops_unavailable'.tr(),
                      ),
                      if (run.row.failureCode != null)
                        _Detail(
                          label: 'agent_ops_failure'.tr(),
                          value: run.row.failureCode!,
                        ),
                      if (run.row.failureDetail != null)
                        _Detail(
                          label: 'agent_ops_failure_detail'.tr(),
                          value: run.row.failureDetail!,
                        ),
                      if (run.latestResponse != null)
                        _Detail(
                          label: 'agent_ops_last_response'.tr(),
                          value: run.latestResponse!,
                        ),
                      if (run.latestParserVerdict case final verdict?) ...[
                        _Detail(
                          label: 'agent_ops_parser_verdict'.tr(),
                          value:
                              '${verdict.kind}: ${verdict.parserCode ?? 'agent_ops_unknown'.tr()}',
                        ),
                        if (verdict.parserDetail != null)
                          _Detail(
                            label: 'agent_ops_parser_detail'.tr(),
                            value: verdict.parserDetail!,
                          ),
                      ],
                      const SizedBox(height: 6),
                      if (run.row.status == 'failed') ...[
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            GlazeActionButton(
                              icon: Icons.refresh,
                              label: 'agent_ops_retry_collector_fresh'.tr(),
                              tone: GlazeActionTone.primary,
                              onTap:
                                  !_runningPending &&
                                      !_recovering &&
                                      run.canRetry
                                  ? () => _retryCollector(run.row.id)
                                  : null,
                            ),
                            if (run.canRetryExact)
                              GlazeActionButton(
                                icon: Icons.replay_outlined,
                                label: 'agent_ops_retry_exact_prompt'.tr(),
                                onTap: !_runningPending && !_recovering
                                    ? () => _retryCollector(
                                        run.row.id,
                                        exact: true,
                                      )
                                    : null,
                              ),
                            GlazeActionButton(
                              icon: Icons.edit_outlined,
                              label: 'agent_ops_correct_response'.tr(),
                              onTap: !_runningPending && !_recovering
                                  ? () => _correct(run)
                                  : null,
                            ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            'agent_ops_collector_fresh_retry_notice'.tr(),
                            style: TextStyle(
                              color: context.cs.onSurfaceVariant,
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ] else if (run.callEvents.isEmpty)
                        Text(
                          'agent_ops_legacy_details_unavailable'.tr(),
                          style: TextStyle(
                            color: context.cs.onSurfaceVariant,
                            fontSize: 11,
                          ),
                        ),
                    ],
                  ),
          ),
    );
  }
}

class _SummaryValue extends StatelessWidget {
  const _SummaryValue({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Expanded(
    child: Column(
      children: [
        Text(value, style: Theme.of(context).textTheme.titleLarge),
        Text(
          label,
          style: TextStyle(color: context.cs.onSurfaceVariant, fontSize: 11),
        ),
      ],
    ),
  );
}

class _CollectorSection<T> extends StatefulWidget {
  const _CollectorSection({
    required this.initial,
    required this.keyOf,
    required this.loadMore,
    required this.empty,
    required this.tile,
  });

  final ({List<T> rows, int remaining}) initial;
  final String Function(T) keyOf;
  final Future<({List<T> rows, int remaining})> Function(T) loadMore;
  final String empty;
  final Widget Function(T) tile;

  @override
  State<_CollectorSection<T>> createState() => _CollectorSectionState<T>();
}

class _CollectorSectionState<T> extends State<_CollectorSection<T>> {
  late final _rows = [...widget.initial.rows];
  late T _cursor = _rows.last;
  late int _remaining = widget.initial.remaining;
  bool _loading = false;
  Object? _error;

  Future<void> _loadMore() async {
    if (_loading || _remaining == 0) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await widget.loadMore(_cursor);
      if (!mounted) return;
      final seen = _rows.map(widget.keyOf).toSet();
      setState(() {
        // Observation timestamps can move while paging. Never render a second
        // instance of an already shown ID; still advance the actual DB cursor.
        _rows.addAll(page.rows.where((row) => seen.add(widget.keyOf(row))));
        if (page.rows.isNotEmpty) _cursor = page.rows.last;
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
  Widget build(BuildContext context) {
    if (_rows.isEmpty) {
      return SliverToBoxAdapter(child: _CollectorEmpty(text: widget.empty));
    }
    return SliverList.builder(
      itemCount: _rows.length + (_remaining > 0 ? 1 : 0),
      itemBuilder: (context, index) {
        if (index < _rows.length) return widget.tile(_rows[index]);
        if (_error case final error?) {
          return _CollectorLoadError(error: error, onRetry: _loadMore);
        }
        return GlazeActionButton(
          icon: Icons.expand_more,
          label: 'agent_ops_snapshot_load_more'.tr(
            namedArgs: {'count': '$_remaining'},
          ),
          busy: _loading,
          onTap: _loading ? null : _loadMore,
        );
      },
    );
  }
}

class _CollectorLoadError extends StatelessWidget {
  const _CollectorLoadError({required this.error, required this.onRetry});

  final Object error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        'agent_ops_collector_load_failed'.tr(namedArgs: {'error': '$error'}),
      ),
      GlazeActionButton(
        icon: Icons.refresh,
        label: 'btn_retry'.tr(),
        onTap: onRetry,
      ),
    ],
  );
}

class _ObservationTile extends StatelessWidget {
  const _ObservationTile({
    super.key,
    required this.sessionId,
    required this.observation,
  });

  final String sessionId;
  final CollectorObservationSummary observation;

  @override
  Widget build(BuildContext context) {
    final color = switch (observation.status) {
      'promoted' => context.cs.primary,
      'expired' => context.cs.error,
      'consumed' => context.cs.onSurfaceVariant,
      _ => context.cs.tertiary,
    };
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: GlazeExpansionTile(
        surface: true,
        leading: Icon(Icons.auto_awesome_outlined, size: 20, color: color),
        title: Text(observation.observedChange),
        subtitle: Text(
          'agent_ops_observation_summary'.tr(
            namedArgs: {
              'status': _observationStatusLabel(observation.status),
              'confidence': '${(observation.confidence * 100).round()}',
              'count': '${observation.repeatCount}',
            },
          ),
        ),
        childrenPadding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
        childrenBuilder: (_) {
          final query = collectorObservationDetailsProvider((
            sessionId: sessionId,
            id: observation.cursor.id,
          ));
          return [
            Consumer(
              builder: (context, ref, _) => ref
                  .watch(query)
                  .when(
                    loading: () => const GlazeSpinner(),
                    error: (error, _) => _CollectorLoadError(
                      error: error,
                      onRetry: () => ref.invalidate(query),
                    ),
                    data: (details) => details == null
                        ? Text('agent_ops_unavailable'.tr())
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              _Detail(
                                label: 'agent_ops_scope'.tr(),
                                value: details.semanticScopeKey,
                              ),
                              _Detail(
                                label: 'agent_ops_target'.tr(),
                                value:
                                    details.targetKind ??
                                    'agent_ops_unavailable'.tr(),
                              ),
                              if (details.canonicalClaim case final claim?)
                                _Detail(
                                  label: 'agent_ops_claim'.tr(),
                                  value: claim,
                                ),
                              _Detail(
                                label: 'agent_ops_evidence'.tr(),
                                value: details.evidenceMessageIds.join(', '),
                              ),
                            ],
                          ),
                  ),
            ),
          ];
        },
      ),
    );
  }
}

String _collectorRunLabel(CollectorRunSummary run, int? first) {
  if (first == null) {
    return 'agent_ops_collector_run'.tr(
      namedArgs: {'ordinal': '${run.ordinal}'},
    );
  }
  return 'agent_ops_collector_run_commits'.tr(
    namedArgs: {
      'ordinal': '${run.ordinal}',
      'start': '$first',
      'end': '${run.reconciliationRunOrdinal}',
    },
  );
}

String _collectorStatusLabel(String status) => switch (status) {
  'completed' => 'agent_ops_status_completed'.tr(),
  'failed' => 'agent_ops_status_failed'.tr(),
  _ => 'agent_ops_status_pending'.tr(),
};

String _observationStatusLabel(String status) => switch (status) {
  'promoted' => 'agent_ops_status_promoted'.tr(),
  'expired' => 'agent_ops_status_expired'.tr(),
  'consumed' => 'agent_ops_status_consumed'.tr(),
  'active' => 'agent_ops_status_active'.tr(),
  _ => status,
};

class _Detail extends StatelessWidget {
  const _Detail({required this.label, required this.value});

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

class _CollectorEmpty extends StatelessWidget {
  const _CollectorEmpty({required this.text});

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
