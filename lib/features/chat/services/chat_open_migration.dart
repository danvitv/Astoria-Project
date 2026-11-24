import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/chat_message_migration_repo.dart';
import '../../../core/state/db_provider.dart';
import '../../../core/state/session_mutation_gate.dart';

const chatOpenMigrationEnabled = bool.fromEnvironment(
  'ASTORIA_CHAT_AUTOMIGRATION',
  defaultValue: true,
);

typedef ChatOpenMigrationRunner =
    Future<void> Function(String sessionId, bool Function() shouldPause);

final chatOpenMigrationRunnerProvider = Provider<ChatOpenMigrationRunner>((
  ref,
) {
  final db = ref.watch(appDbProvider);
  return (id, shouldPause) => ChatMessageMigrationRepo(db).migrateOnOpen(
    id,
    shouldPause: () =>
        shouldPause() || !ref.mounted || ref.read(appDbProvider) != db,
    freeBytes: () => chatMessageMigrationFreeBytes(db),
  );
});

/// Starts only after the selected chat has rendered; never awaits storage work
/// in the chat load path or changes the widget's visible state.
class ChatOpenMigration extends ConsumerStatefulWidget {
  const ChatOpenMigration({
    super.key,
    required this.characterId,
    required this.sessionId,
    required this.child,
  });

  final String characterId;
  final String? sessionId;
  final Widget child;

  @override
  ConsumerState<ChatOpenMigration> createState() => _ChatOpenMigrationState();
}

class _ChatOpenMigrationState extends ConsumerState<ChatOpenMigration> {
  final _binding = WidgetsBinding.instance;
  late final AppLifecycleListener _lifecycle;
  late final void Function() _unlistenSelection;
  bool _visible = false;
  bool _started = false;
  int _epoch = 0;

  @override
  void initState() {
    super.initState();
    _unlistenSelection = ref
        .read(sessionMutationGateProvider)
        .onSelectionStarted(widget.characterId, () => _epoch++);
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) {
          _epoch++;
        } else {
          _schedule();
        }
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.isCurrentOf(context) ?? true;
    _visible = TickerMode.valuesOf(context).enabled && current;
    if (!_visible) _epoch++;
    _schedule();
  }

  @override
  void didUpdateWidget(ChatOpenMigration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId == widget.sessionId) return;
    _epoch++;
    _started = false;
    _schedule();
  }

  void _schedule() {
    final id = widget.sessionId;
    if (id == null ||
        _started ||
        !_visible ||
        _binding.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    final epoch = _epoch;
    _binding.addPostFrameCallback((_) {
      if (!mounted || _started || epoch != _epoch) return;
      _started = true;
      unawaited(_run(id, epoch));
    });
    _binding.ensureVisualUpdate();
  }

  Future<void> _run(String id, int epoch) async {
    try {
      await ref.read(chatOpenMigrationRunnerProvider)(
        id,
        () =>
            !mounted ||
            epoch != _epoch ||
            !_visible ||
            _binding.lifecycleState != AppLifecycleState.resumed,
      );
    } catch (_) {
      // A best-effort storage optimization must never surface as a chat error.
      debugPrint('Chat history migration stopped; will retry on reopen.');
    }
  }

  @override
  void dispose() {
    _epoch++;
    _unlistenSelection();
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
