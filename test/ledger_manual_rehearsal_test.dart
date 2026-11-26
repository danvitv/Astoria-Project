// Skipped unless ASTORIA_LEDGER_MANUAL_DB names a disposable database copy and
// ASTORIA_LEDGER_MANUAL_SESSIONS lists session id prefixes separated by commas.
// Replays, without any provider call, what the reconciler tab computes before a
// manual Ledger run. Prints counts, timings and short status words only.
import 'dart:io';

import 'package:drift/drift.dart' show Variable;
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_debug_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_checkpoint_repo.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_snapshot_repo.dart';
import 'package:glaze_flutter/core/llm/studio_ledger_reconciliation.dart';
import 'package:glaze_flutter/features/chat/services/reconciler_view_service.dart';

void main() {
  final path = Platform.environment['ASTORIA_LEDGER_MANUAL_DB'];
  final prefixes =
      (Platform.environment['ASTORIA_LEDGER_MANUAL_SESSIONS'] ?? '')
          .split(',')
          .where((part) => part.trim().isNotEmpty)
          .map((part) => part.trim())
          .toList();
  test(
    'inspect what a manual Ledger run would do in a disposable copy',
    () async {
      final db = AppDatabase.fixedNativeFile(File(path!));
      addTearDown(db.close);
      final runs = LedgerReconciliationRunRepo(db);
      final snapshots = TrackerSnapshotRepo(db);
      final checkpoints = LedgerReconciliationCheckpointRepo(db);
      final chats = ChatRepo(db);
      final view = ReconcilerViewService(
        runRepo: runs,
        debugRepo: LedgerDebugRunRepo(db),
        checkpointRepo: checkpoints,
        chatRepo: chats,
        snapshotRepo: snapshots,
      );
      for (final prefix in prefixes) {
        final ids = await (db
            .customSelect(
              'SELECT session_id FROM chat_sessions WHERE session_id LIKE ?',
              variables: [Variable.withString('$prefix%')],
            )
            .get());
        for (final row in ids) {
          final sessionId = row.read<String>('session_id');
          final session = await chats.getById(sessionId);
          final messages = session?.messages ?? const [];
          final trigger = messages.reversed
              .where(
                (m) =>
                    m.role == 'assistant' &&
                    !m.isError &&
                    !m.isTyping &&
                    !m.isHidden &&
                    m.content.trim().isNotEmpty,
              )
              .firstOrNull;
          final watch = Stopwatch()..start();
          final audit = await runs.readSessionAudit(sessionId);
          final auditMs = watch.elapsedMilliseconds;
          final head = audit.logical.lastOrNull;
          final physicalHead = audit.physical.lastOrNull;
          final checkpoint = await checkpoints.get(sessionId);
          final plan = trigger == null
              ? null
              : const LedgerReconciliationPlanner().plan(
                  messages: messages,
                  currentAssistantMessageId: trigger.id,
                  checkpoint: checkpoint,
                  previousEndMessageId: head?.endMessageId,
                );
          final endpoint = plan?.endMessage;
          final snapshot = endpoint == null
              ? null
              : await snapshots.getByAnchor(
                  sessionId: sessionId,
                  messageId: endpoint.id,
                  swipeId: endpoint.swipeId,
                  agentSwipeId: endpoint.agentSwipeId,
                );
          watch.reset();
          final evidence = await view.loadEvidence(sessionId);
          final evidenceMs = watch.elapsedMilliseconds;
          // ignore: avoid_print
          print(
            'MANUAL ${sessionId.substring(0, 8)} messages=${messages.length} '
            'runs=${audit.physical.length} visible=${audit.logical.length} '
            'invalidations=${audit.invalidations.length} '
            'integrity=${audit.integrity.runtimeType} auditMs=$auditMs '
            'head=${head?.ordinal} physicalHead=${physicalHead?.ordinal} '
            'plan=${plan == null ? 'null' : '${plan.startMessageId}..${plan.endMessage.id}'} '
            'endpointIsTrigger=${endpoint != null && endpoint.id == trigger?.id} '
            'endpointCommitted=${snapshot?.committed} '
            'missingLedger=${evidence.missingLedgerTarget != null} '
            'evidenceMs=$evidenceMs '
            'current=${audit.logical.where((r) => evidence.logicalIds.contains(r.id)).length}',
          );
        }
      }
    },
    skip: path == null || prefixes.isEmpty,
    timeout: const Timeout(Duration(minutes: 30)),
  );
}
