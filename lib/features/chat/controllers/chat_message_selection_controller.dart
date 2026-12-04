import '../../../core/models/chat_message.dart';
import '../chat_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Manages multi-select state and bulk message actions in chat.
class ChatMessageSelectionController {
  bool isSelectionMode = false;
  Set<String> selectedMessageIds = {};

  void updateSelection(Iterable<String> ids) {
    selectedMessageIds = ids.toSet();
    isSelectionMode = selectedMessageIds.isNotEmpty;
  }

  void clearSelection() {
    isSelectionMode = false;
    selectedMessageIds.clear();
  }

  bool allSelectedHidden(List<ChatMessage> messages) {
    if (selectedMessageIds.isEmpty) return false;
    final selected = messages.where((m) => selectedMessageIds.contains(m.id));
    return selected.isNotEmpty && selected.every((m) => m.isHidden);
  }

  /// Whether the current selection is allowed to be deleted.
  ///
  /// Only a contiguous suffix of the current chat may be deleted.
  bool canDeleteSelection(List<ChatMessage> messages) {
    if (selectedMessageIds.isEmpty || messages.isEmpty) return false;
    final first = messages.indexWhere(
      (message) => selectedMessageIds.contains(message.id),
    );
    if (first < 0 || selectedMessageIds.length != messages.length - first) {
      return false;
    }
    return messages
        .skip(first)
        .every((message) => selectedMessageIds.contains(message.id));
  }

  /// Clears the toolbar on the tap and submits one explicit visibility target.
  Future<void> hideSelected(
    List<ChatMessage> messages,
    Future<void> Function(Set<String> ids, {required bool hidden}) setHidden,
  ) {
    final selected = messages.where((m) => selectedMessageIds.contains(m.id));
    final ids = selected.map((m) => m.id).toSet();
    final hidden = !allSelectedHidden(messages);
    clearSelection();
    if (ids.isEmpty) return Future<void>.value();
    return setHidden(ids, hidden: hidden);
  }

  /// Deletes every selected message and leaves selection mode.
  ///
  /// Refuses a selection that is not a contiguous suffix, even if the toolbar
  /// action is invoked directly. The caller owns the confirmation prompt.
  ///
  /// Deliberately not `async`: the indices are resolved and the selection is
  /// dropped synchronously, so a caller that rebuilds before awaiting the
  /// returned future sees the toolbar gone on the frame of the tap. The delete
  /// itself is optimistic (see `ChatMessageOpsController.deleteMessages`) — a
  /// toolbar that outlived the bubbles would be the only thing still lagging.
  Future<void> deleteSelected(
    WidgetRef ref,
    String charId,
    List<ChatMessage> messages,
  ) {
    if (!canDeleteSelection(messages)) {
      return Future<void>.value();
    }
    final indices = selectedMessageIds
        .map((id) => messages.indexWhere((m) => m.id == id))
        .where((idx) => idx >= 0)
        .toSet();
    clearSelection();
    if (indices.isEmpty) return Future<void>.value();
    return ref.read(chatProvider(charId).notifier).deleteMessages(indices);
  }
}
