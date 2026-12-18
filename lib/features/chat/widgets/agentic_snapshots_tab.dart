import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/tracker_snapshot_repo.dart';
import '../../../core/models/tracker.dart';
import '../../../shared/theme/app_colors.dart';
import '../../../shared/widgets/glaze_expansion_tile.dart';
import '../../../shared/widgets/list_controls.dart';
import '../../../shared/widgets/glaze_spinner.dart';
import '../services/agentic_snapshots_service.dart';
import 'agentic_operations_log_dialog.dart' show AgenticSessionScope;
import 'manual_ledger_clock_sheet.dart';

class AgenticSnapshotsTab extends ConsumerStatefulWidget {
  const AgenticSnapshotsTab({
    super.key,
    this.active = true,
    this.focus,
    this.onClearFocus,
  });

  final bool active;
  final TrackerSnapshotAnchor? focus;
  final VoidCallback? onClearFocus;

  @override
  ConsumerState<AgenticSnapshotsTab> createState() =>
      _AgenticSnapshotsTabState();
}

class _AgenticSnapshotsTabState extends ConsumerState<AgenticSnapshotsTab> {
  List<TrackerSnapshotListItem> _snapshots = [];
  TrackerSnapshotPager? _pager;
  StreamSubscription<void>? _changes;
  bool _refreshPending = false;
  bool _loading = false;
  bool _failed = false;
  bool _retryRefresh = false;
  bool _retryKeepWindow = false;
  bool _restarted = false;
  int _remaining = 0;
  int _skippedNewer = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final sessionId = _sessionIdOf(context);
    if (_pager?.sessionId == sessionId) return;
    unawaited(_changes?.cancel());
    _pager = sessionId == null
        ? null
        : ref.read(agenticSnapshotsServiceProvider).openPager(sessionId);
    _snapshots = [];
    _loading = false;
    _refreshPending = false;
    _failed = false;
    _restarted = false;
    _remaining = 0;
    _skippedNewer = 0;
    final pager = _pager;
    _changes = pager?.changes.listen((_) {
      if (!mounted || !identical(pager, _pager)) return;
      _refreshPending = true;
      _flushPendingRefresh();
    });
    unawaited(_load(refresh: true));
  }

  @override
  void didUpdateWidget(covariant AgenticSnapshotsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focus != widget.focus) _refreshPending = true;
    _flushPendingRefresh();
  }

  void _flushPendingRefresh() {
    if (!widget.active || _loading || !_refreshPending) return;
    _refreshPending = false;
    unawaited(_load(refresh: true, keepWindow: true));
  }

  @override
  void dispose() {
    unawaited(_changes?.cancel());
    super.dispose();
  }

  Future<void> _load({bool refresh = false, bool keepWindow = false}) async {
    final pager = _pager;
    if (pager == null || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final focus = widget.focus;
      final page = await pager.next(
        refresh: refresh,
        visibleCount: keepWindow ? _snapshots.length : 0,
        startAt: refresh ? focus : null,
      );
      if (!mounted || !identical(pager, _pager)) return;
      if (widget.focus != focus) return;
      if (!refresh && page.restarted && focus != null) {
        _refreshPending = true;
        return;
      }
      setState(() {
        _snapshots = refresh || page.restarted
            ? page.items
            : [..._snapshots, ...page.items];
        _remaining = page.remaining;
        if (refresh || page.restarted) _skippedNewer = page.skippedNewer;
        _restarted = page.restarted;
      });
    } catch (_) {
      if (!mounted || !identical(pager, _pager)) return;
      setState(() {
        _failed = true;
        _retryRefresh = refresh;
        _retryKeepWindow = keepWindow;
      });
    } finally {
      if (mounted && identical(pager, _pager)) {
        setState(() => _loading = false);
        _flushPendingRefresh();
      }
    }
  }

  Future<void> _reload() => _load(refresh: true);

  Future<void> _editClock() async {
    final sessionId = _sessionIdOf(context);
    if (sessionId == null) return;
    await showModalBottomSheet<bool>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) =>
          ManualLedgerClockSheet(sessionId: sessionId, onSaved: _reload),
    );
  }

  String? _sessionIdOf(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<AgenticSessionScope>();
    return scope?.sessionId;
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _snapshots.isEmpty) {
      return const Center(child: GlazeSpinner());
    }
    final snapshots = _snapshots;
    return Column(
      children: [
        if (snapshots.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            child: Row(
              children: [
                Text(
                  'agent_ops_snapshot_count'.tr(
                    namedArgs: {
                      'count':
                          '${snapshots.length + _remaining + _skippedNewer}',
                    },
                  ),
                  style: TextStyle(
                    color: context.cs.onSurfaceVariant,
                    fontSize: 12,
                  ),
                ),
                const Spacer(),
                GlazeActionChip(
                  icon: Icons.schedule_outlined,
                  tooltip: 'agent_ops_clock_title'.tr(),
                  onTap: _editClock,
                ),
                const SizedBox(width: 8),
                GlazeActionChip(
                  icon: Icons.refresh,
                  tooltip: 'agent_ops_reload'.tr(),
                  onTap: _reload,
                ),
              ],
            ),
          ),
        if (_restarted) Text('agent_ops_snapshot_restarted'.tr()),
        if (widget.focus != null)
          TextButton(
            onPressed: widget.onClearFocus,
            child: Text('agent_ops_snapshot_show_all'.tr()),
          ),
        if (_failed)
          TextButton(
            onPressed: () =>
                _load(refresh: _retryRefresh, keepWindow: _retryKeepWindow),
            child: Text('btn_retry'.tr()),
          ),
        Expanded(
          child: snapshots.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text(
                      'agent_ops_snapshots_empty'.tr(),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: context.cs.onSurfaceVariant,
                        fontSize: 12,
                      ),
                    ),
                  ),
                )
              : ListView.separated(
                  key: ValueKey(widget.focus),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  itemCount: snapshots.length + (_remaining > 0 ? 1 : 0),
                  // The rows are one list, not cards: a hairline in the
                  // theme's own outline keeps them readable without giving
                  // each snapshot a surface of its own.
                  separatorBuilder: (context, _) => Divider(
                    height: 1,
                    indent: 12,
                    endIndent: 12,
                    color: context.cs.outlineVariant.withValues(alpha: 0.5),
                  ),
                  itemBuilder: (context, i) {
                    if (i == snapshots.length) {
                      return TextButton(
                        onPressed: _loading ? null : () => _load(),
                        child: Text(
                          'agent_ops_snapshot_load_more'.tr(
                            namedArgs: {'count': '$_remaining'},
                          ),
                        ),
                      );
                    }
                    final view = snapshots[i];
                    return _SnapshotTile(
                      key: ValueKey((
                        view.snapshot.messageId,
                        view.snapshot.swipeId,
                        view.snapshot.agentSwipeId,
                      )),
                      view: view,
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _SnapshotTile extends ConsumerWidget {
  final TrackerSnapshotListItem view;

  const _SnapshotTile({super.key, required this.view});

  String _label() => switch (view.anchor) {
    SnapshotAnchorStatus.baseline => 'agent_ops_snapshot_baseline'.tr(),
    SnapshotAnchorStatus.missing => 'agent_ops_snapshot_anchor_missing'.tr(),
    SnapshotAnchorStatus.ambiguousLegacy =>
      'agent_ops_snapshot_legacy_ambiguous'.tr(),
    SnapshotAnchorStatus.ambiguous =>
      'agent_ops_snapshot_anchor_ambiguous'.tr(),
    SnapshotAnchorStatus.exact =>
      view.startMessageNumber == view.endMessageNumber
          ? 'agent_ops_snapshot_message'.tr(
              namedArgs: {'number': '${view.endMessageNumber}'},
            )
          : 'agent_ops_snapshot_range'.tr(
              namedArgs: {
                'start': '${view.startMessageNumber}',
                'end': '${view.endMessageNumber}',
              },
            ),
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final cs = context.cs;
    final tt = Theme.of(context).textTheme;
    final snapshot = view.snapshot;
    final trackers = snapshot.trackers;
    return GlazeExpansionTile(
      childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      leading: Icon(
        Icons.history_edu_outlined,
        size: 20,
        color: snapshot.committed ? cs.primary : cs.onSurfaceVariant,
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              _label(),
              style: tt.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 8),
          Text(
            snapshot.committed
                ? 'agent_ops_snapshot_committed'.tr()
                : 'agent_ops_snapshot_tentative'.tr(),
            style: tt.labelSmall?.copyWith(
              color: snapshot.committed ? cs.primary : cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
      subtitle: Text(
        'agent_ops_snapshot_summary'.tr(
          namedArgs: {
            'swipeId': '${snapshot.swipeId}',
            'agentSwipeId': '${snapshot.agentSwipeId}',
            'count': '${trackers.length}',
            'createdAt': DateTime.fromMillisecondsSinceEpoch(
              snapshot.createdAt * 1000,
            ).toIso8601String(),
          },
        ),
        style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant, fontSize: 11),
      ),
      children: [
        if (trackers.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              'agent_ops_snapshot_no_values'.tr(),
              style: tt.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                fontStyle: FontStyle.italic,
              ),
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final t in trackers) _SnapshotTrackerRow(tracker: t),
              ],
            ),
          ),
      ],
    );
  }
}

class _SnapshotTrackerRow extends StatelessWidget {
  final Tracker tracker;
  const _SnapshotTrackerRow({required this.tracker});

  @override
  Widget build(BuildContext context) {
    final cs = context.cs;
    final tt = Theme.of(context).textTheme;
    final value = tracker.value.trim();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            flex: 5,
            child: Text(
              tracker.name,
              style: tt.bodySmall?.copyWith(fontWeight: FontWeight.w500),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Text(
              tracker.scope,
              style: tt.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            flex: 7,
            child: SelectableText(
              value.isEmpty ? 'agent_ops_empty_value'.tr() : value,
              maxLines: 3,
              style: tt.bodySmall?.copyWith(color: cs.onSurface),
            ),
          ),
        ],
      ),
    );
  }
}
