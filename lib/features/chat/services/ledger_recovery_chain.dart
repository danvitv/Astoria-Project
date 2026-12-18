import 'dart:convert';

import '../../../core/db/repositories/ledger_reconciliation_checkpoint_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart';
import '../../../core/models/chat_message.dart';

/// Plan historical snapshot-only repairs beyond every persisted reconciliation
/// endpoint, including invalidated runs. Unmappable boundaries fail closed.
List<ChatMessage> planUnreconciledLedgerRecovery({
  required LedgerReconciliationSessionAudit audit,
  required LedgerReconciliationCheckpoint? checkpoint,
  required List<ChatMessage> transcript,
  required Map<(String, int, int), bool> snapshots,
}) {
  if (audit.integrity is! ReconciliationRunValid) return const [];
  final protectedIds = {
    for (final run in audit.physical) run.endMessageId,
    if (checkpoint != null) ...[
      checkpoint.startMessageId,
      checkpoint.endMessageId,
      ...checkpoint.messageIds,
    ],
  };
  for (final run in audit.physical) {
    for (final anchor in jsonDecode(run.anchorsJson) as List) {
      protectedIds.add(anchor['messageId'] as String);
    }
  }
  var boundary = -1;
  final seenBoundaries = <String>{};
  final seenMessageIds = <String>{};
  for (final (index, message) in transcript.indexed) {
    if (message.id.isNotEmpty && !seenMessageIds.add(message.id)) {
      return const [];
    }
    if (protectedIds.contains(message.id)) {
      if (!seenBoundaries.add(message.id)) return const [];
      boundary = index;
    }
  }
  if (seenBoundaries.length != protectedIds.length) return const [];

  var hasPredecessor = false;
  final targets = <ChatMessage>[];
  for (final (index, message) in transcript.indexed) {
    if (!_canHaveLedger(message)) continue;
    final committed =
        snapshots[(message.id, message.swipeId, message.agentSwipeId)];
    if (committed == true) {
      hasPredecessor = true;
    } else if (committed == null &&
        hasPredecessor &&
        index > boundary &&
        index < transcript.length - 1) {
      targets.add(message);
    } else {
      hasPredecessor = false;
    }
  }
  return targets;
}

bool _canHaveLedger(ChatMessage message) =>
    message.id.isNotEmpty &&
    message.role == 'assistant' &&
    !message.isHidden &&
    !message.isError &&
    !message.isTyping &&
    message.content.trim().isNotEmpty;
