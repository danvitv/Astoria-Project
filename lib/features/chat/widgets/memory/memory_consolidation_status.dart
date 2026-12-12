import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../../../shared/theme/app_colors.dart';
import '../../../../shared/widgets/glaze_action_button.dart';
import '../../../../shared/widgets/glaze_expansion_tile.dart';

/// One durable package row in the session queue — status, source count,
/// machine-readable failure cause, and the attempt number after retries.
class MemoryConsolidationQueueItem {
  const MemoryConsolidationQueueItem({
    required this.jobId,
    required this.status,
    required this.index,
    this.sourceCount = 0,
    this.lastError,
    this.attemptCount = 0,
    this.awaitsDispatch = false,
  });

  final String jobId;
  final String status;
  final int index;
  final int sourceCount;
  final String? lastError;
  final int attemptCount;
  final bool awaitsDispatch;
}

/// Compact queue of durable consolidation packages for one session.
///
/// Cancelled packages sit in a collapsed history with their recovery actions.
/// Other packages show their state and localized cause in the main queue. Internal
/// job ids stay hidden — rows are numbered by package order.
class MemoryConsolidationStatus extends StatelessWidget {
  const MemoryConsolidationStatus({
    super.key,
    required this.items,
    this.completedCount = 0,
    this.onReview,
    this.onRetry,
    this.onDispatch,
    this.onRebuild,
    this.onCopyDiagnostics,
    this.onSkip,
    this.onCancel,
  });

  final List<MemoryConsolidationQueueItem> items;
  final int completedCount;
  final void Function(String jobId)? onReview;
  final void Function(String jobId)? onRetry;
  final void Function(String jobId, int packageNumber)? onDispatch;
  final void Function(String jobId)? onRebuild;
  final void Function(String jobId)? onCopyDiagnostics;
  final void Function(String jobId)? onSkip;
  final void Function(String jobId)? onCancel;

  static String? _statusLabel(String status) => switch (status) {
    'pending' => 'memory_consolidation_queue_status_pending'.tr(),
    'running' => 'memory_consolidation_queue_status_running'.tr(),
    'review_pending' => 'memory_consolidation_queue_status_review'.tr(),
    'failed' => 'memory_consolidation_queue_status_failed'.tr(),
    'cancelled' => 'memory_consolidation_queue_status_cancelled'.tr(),
    'completed' => 'memory_consolidation_queue_status_completed'.tr(),
    _ => null,
  };

  /// Durable machine reasons → localized explanations. Unknown reasons stay
  /// hidden rather than leaking internal strings into the UI.
  static String? _reasonLabel(String? reason) => switch (reason) {
    'cancelled_by_user' => 'memory_consolidation_reason_user'.tr(),
    'rejected_by_user' => 'memory_consolidation_reason_rejected'.tr(),
    'source_context_changed' =>
      'memory_consolidation_reason_source_changed'.tr(),
    'mode_disabled' => 'memory_consolidation_reason_mode'.tr(),
    'context_changed' => 'memory_consolidation_reason_context'.tr(),
    'worker_stopped' => 'memory_consolidation_reason_worker'.tr(),
    'package_response_invalid' =>
      'memory_consolidation_reason_response_invalid'.tr(),
    'package_request_failed' =>
      'memory_consolidation_reason_request_failed'.tr(),
    'package_api_unavailable' =>
      'memory_consolidation_reason_api_unavailable'.tr(),
    'package_source_unavailable' =>
      'memory_consolidation_reason_source_unavailable'.tr(),
    'item_failed' || 'package_generation_failed' =>
      'memory_consolidation_reason_generation'.tr(),
    'source_pack_exceeds_context_budget' =>
      'memory_consolidation_reason_budget'.tr(),
    'native_dispatch_discarded' => 'memory_consolidation_retry_discarded'.tr(),
    _ => null,
  };

  Widget _rowAction(MemoryConsolidationQueueItem item) => switch (item.status) {
    'failed' when item.awaitsDispatch => Wrap(
      alignment: WrapAlignment.end,
      spacing: 6,
      runSpacing: 4,
      children: [
        GlazeActionButton(
          icon: Icons.play_arrow_rounded,
          label: 'memory_consolidation_dispatch'.tr(),
          onTap: onDispatch == null
              ? null
              : () => onDispatch!(item.jobId, item.index),
        ),
        GlazeActionButton(
          tone: GlazeActionTone.neutral,
          icon: Icons.close_rounded,
          label: 'memory_consolidation_discard_retry'.tr(),
          onTap: onCancel == null ? null : () => onCancel!(item.jobId),
        ),
      ],
    ),
    'review_pending' => GlazeActionButton(
      key: ValueKey('package-review-${item.jobId}'),
      icon: Icons.fact_check_outlined,
      label: 'memory_consolidation_queue_review'.tr(),
      onTap: onReview == null ? null : () => onReview!(item.jobId),
    ),
    'failed' => Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 6,
      runSpacing: 4,
      children: [
        if (onCopyDiagnostics != null)
          IconButton(
            key: ValueKey('package-diagnostics-${item.jobId}'),
            tooltip: 'memory_consolidation_queue_diagnostics'.tr(),
            icon: const Icon(Icons.bug_report_outlined, size: 18),
            onPressed: () => onCopyDiagnostics!(item.jobId),
          ),
        GlazeActionButton(
          key: ValueKey('package-retry-${item.jobId}'),
          icon: Icons.refresh_rounded,
          label: 'memory_consolidation_queue_retry'.tr(),
          onTap: onRetry == null ? null : () => onRetry!(item.jobId),
        ),
        if (onSkip != null)
          GlazeActionButton(
            key: ValueKey('package-skip-${item.jobId}'),
            icon: Icons.skip_next_rounded,
            label: 'memory_consolidation_queue_skip'.tr(),
            onTap: () => onSkip!(item.jobId),
          ),
      ],
    ),
    'cancelled' when item.lastError == 'cancelled_by_user' => GlazeActionButton(
      key: ValueKey('package-restart-${item.jobId}'),
      icon: Icons.restart_alt_rounded,
      label: 'memory_consolidation_queue_restart'.tr(),
      onTap: onRetry == null ? null : () => onRetry!(item.jobId),
    ),
    'cancelled' when item.lastError == 'source_context_changed' =>
      GlazeActionButton(
        key: ValueKey('package-rebuild-${item.jobId}'),
        icon: Icons.replay_rounded,
        label: 'memory_consolidation_queue_rebuild'.tr(),
        onTap: onRebuild == null ? null : () => onRebuild!(item.jobId),
      ),
    'pending' || 'running' => GlazeActionButton(
      key: ValueKey('package-cancel-${item.jobId}'),
      tone: GlazeActionTone.neutral,
      icon: Icons.close_rounded,
      label: 'memory_consolidation_queue_cancel'.tr(),
      onTap: onCancel == null ? null : () => onCancel!(item.jobId),
    ),
    _ => const SizedBox.shrink(),
  };

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty && completedCount == 0) return const SizedBox.shrink();
    final cancelled = items
        .where((item) => item.status == 'cancelled')
        .toList();
    final trailing = <Widget>[
      for (final item in items)
        if (item.status != 'cancelled') _packageRow(context, item),
      if (completedCount > 0)
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(
            'memory_consolidation_queue_completed'.tr(
              namedArgs: {'count': '$completedCount'},
            ),
            style: TextStyle(fontSize: 11, color: context.cs.onSurfaceVariant),
          ),
        ),
      if (cancelled.isNotEmpty)
        GlazeExpansionTile(
          key: const ValueKey('cancelled-memory-packages'),
          title: Text(
            'memory_consolidation_queue_cancelled_history'.tr(
              namedArgs: {'count': '${cancelled.length}'},
            ),
            style: TextStyle(fontSize: 12, color: context.cs.onSurfaceVariant),
          ),
          childrenPadding: EdgeInsets.zero,
          childrenBuilder: (context) => [
            for (final item in cancelled) _packageRow(context, item),
          ],
        ),
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              'memory_consolidation_queue_title'.tr(),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: context.cs.onSurface,
              ),
            ),
          ),
          ...trailing,
        ],
      ),
    );
  }

  Widget _packageRow(BuildContext context, MemoryConsolidationQueueItem item) =>
      Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: _rowLabel(context, item)),
                if (item.status != 'failed') ...[
                  const SizedBox(width: 8),
                  _rowAction(item),
                ],
              ],
            ),
            if (item.status == 'failed') _rowAction(item),
          ],
        ),
      );

  Widget _rowLabel(BuildContext context, MemoryConsolidationQueueItem item) =>
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'memory_consolidation_queue_row'.tr(
              namedArgs: {
                'index': '${item.index}',
                'count': '${item.sourceCount}',
              },
            ),
            style: TextStyle(fontSize: 12, color: context.cs.onSurface),
          ),
          const SizedBox(height: 2),
          Text(
            [
              item.awaitsDispatch
                  ? 'memory_consolidation_awaiting_dispatch'.tr()
                  : _statusLabel(item.status),
              if (!item.awaitsDispatch &&
                  item.status == 'failed' &&
                  item.attemptCount >= 2)
                'memory_consolidation_queue_attempt'.tr(
                  namedArgs: {'count': '${item.attemptCount}'},
                ),
              _reasonLabel(item.lastError),
            ].whereType<String>().where((t) => t.isNotEmpty).join(' · '),
            style: TextStyle(fontSize: 11, color: context.cs.onSurfaceVariant),
          ),
        ],
      );
}
