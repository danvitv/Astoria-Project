import '../../../core/db/repositories/chat_repo.dart';

/// Bound to the loaded chat. Calls already run on the original write queue.
final class ChatNativeMessageVisibilityPort {
  const ChatNativeMessageVisibilityPort({
    required this.observe,
    required this.commit,
  });

  final Future<ChatNativeVisibilityObservation?> Function(
    String sessionId,
    String messageId,
    bool Function() current,
  )
  observe;

  final Future<({ChatNativeVisibilityReceipt receipt, bool published})?>
  Function({
    required ChatNativeVisibilityObservation observed,
    required bool hidden,
    required bool Function() current,
    required int publication,
    ChatNativeVisibilityReceipt? undo,
  })
  commit;
}
