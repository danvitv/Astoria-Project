import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/glaze_action_button.dart';
import '../state/support_workspace_provider.dart';

/// Empty history is not a readable session or a permission grant.
class SupportSettingsStartSession extends ConsumerStatefulWidget {
  const SupportSettingsStartSession({super.key});

  @override
  ConsumerState<SupportSettingsStartSession> createState() =>
      _StartSessionState();
}

class _StartSessionState extends ConsumerState<SupportSettingsStartSession> {
  bool _busy = false, _failed = false;

  Future<void> _start() async {
    if (_busy) return;
    final workspace = ref.read(supportWorkspaceProvider);
    if (workspace.isLoading ||
        workspace.isBusy ||
        !workspace.settingsAvailable ||
        workspace.activeSessionId.isNotEmpty ||
        workspace.sessions.isNotEmpty) {
      return;
    }
    final original = ref.read(supportWorkspaceProvider.notifier);
    setState(() {
      _busy = true;
      _failed = false;
    });
    String? created;
    try {
      created = await original.createNewSession();
    } catch (_) {
      // Do not expose storage errors or pretend that failed reads were empty.
    }
    if (!mounted ||
        !identical(original, ref.read(supportWorkspaceProvider.notifier))) {
      return;
    }
    setState(() {
      _busy = false;
      _failed = created == null;
    });
  }

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.all(16),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Начни сессию Астории',
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 12),
        const Text(
          'Чтобы включить чтение, сначала создай сессию Астории. '
          'После этого сможешь отдельно разрешить доступ. Запрос модели не отправится.',
        ),
        const SizedBox(height: 16),
        GlazeActionButton(
          key: const ValueKey('support_settings_start_session'),
          icon: Icons.add_comment_outlined,
          label: 'Начать сессию',
          tone: GlazeActionTone.primary,
          expand: true,
          busy: _busy,
          onTap: ref.watch(supportWorkspaceProvider).isBusy || _busy
              ? null
              : _start,
        ),
        if (_failed) ...[
          const SizedBox(height: 12),
          const Text(
            'Не удалось создать сессию. Проверь доступ к защищённому хранилищу.',
          ),
        ],
      ],
    ),
  );
}
