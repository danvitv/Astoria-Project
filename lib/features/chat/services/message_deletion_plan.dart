import '../../../core/models/chat_message.dart';

/// A deletion preview and its cleanup inputs, derived from one chat snapshot.
/// The service revalidates the snapshot in the transaction before using it.
class MessageDeletionPlan {
  final ChatSession session;
  final Set<int> deletedIndices;
  final int earliestDeletedIndex;

  /// The causal suffix used for derived-state cleanup.
  final Set<String> invalidatedMessageIds;

  /// The selected messages, used to identify affected reconciliation anchors.
  final Set<String> deletedMessageIds;

  const MessageDeletionPlan({
    required this.session,
    required this.deletedIndices,
    required this.earliestDeletedIndex,
    required this.invalidatedMessageIds,
    required this.deletedMessageIds,
  });

  /// Ignores out-of-range indices and accepts only a contiguous suffix.
  static MessageDeletionPlan? forSelection(
    ChatSession session,
    Set<int> indices, {
    required int Function() timestamp,
  }) {
    final messages = session.messages;
    final validIndices = indices
        .where((index) => index >= 0 && index < messages.length)
        .toSet();
    if (validIndices.isEmpty) return null;

    final earliestDeletedIndex = validIndices.reduce((a, b) => a < b ? a : b);
    if (validIndices.length != messages.length - earliestDeletedIndex) {
      return null;
    }
    final invalidatedMessageIds = messages
        .skip(earliestDeletedIndex)
        .map((message) => message.id)
        .where((id) => id.isNotEmpty)
        .toSet();
    final deletedMessageIds = validIndices
        .map((index) => messages[index].id)
        .where((id) => id.isNotEmpty)
        .toSet();
    final newMessages = messages.take(earliestDeletedIndex).toList();
    final updatedVars = Map<String, String>.from(session.sessionVars)
      ..[ChatSessionX.deletedMessagesVarKey] =
          (session.deletedMessageCount + validIndices.length).toString();

    return MessageDeletionPlan(
      session: session.copyWith(
        messages: newMessages,
        sessionVars: updatedVars,
        updatedAt: timestamp(),
      ),
      deletedIndices: validIndices,
      earliestDeletedIndex: earliestDeletedIndex,
      invalidatedMessageIds: invalidatedMessageIds,
      deletedMessageIds: deletedMessageIds,
    );
  }
}
