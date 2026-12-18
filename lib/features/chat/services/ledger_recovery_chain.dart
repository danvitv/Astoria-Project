import '../../../core/db/repositories/tracker_snapshot_repo.dart';
import '../../../core/models/chat_message.dart';

/// Missing selected snapshots after the nearest committed predecessor, up to
/// the due endpoint. An empty list means there is no safe chain to run.
Future<List<ChatMessage>> readLedgerRecoveryChain({
  required TrackerSnapshotRepo snapshots,
  required String sessionId,
  required List<ChatMessage> transcript,
  required ChatMessage endpoint,
}) async {
  final end = transcript.indexWhere((message) => message.id == endpoint.id);
  if (end < 0) return const [];
  final missing = <ChatMessage>[];
  for (var index = end; index >= 0; index--) {
    final message = transcript[index];
    if (message.role != 'assistant' ||
        message.isHidden ||
        message.isError ||
        message.isTyping ||
        message.content.trim().isEmpty) {
      continue;
    }
    final snapshot = await snapshots.getByAnchor(
      sessionId: sessionId,
      messageId: message.id,
      swipeId: message.swipeId,
      agentSwipeId: message.agentSwipeId,
    );
    if (snapshot?.committed == true) {
      return missing.reversed.toList(growable: false);
    }
    // A tip rerun has its own commit path. Never overwrite a tentative row
    // when filling a historical gap.
    if (index == end && index == transcript.length - 1) return [message];
    if (snapshot != null) return const [];
    missing.add(message);
  }
  return const [];
}
