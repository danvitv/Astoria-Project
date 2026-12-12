import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/menu_group.dart';
import '../image_custom_auth_provider.dart';
import '../image_gen_models.dart';

class ImageCustomKeyField extends ConsumerStatefulWidget {
  const ImageCustomKeyField({
    super.key,
    required this.settings,
    required this.onAdmission,
  });

  final ImageGenSettings settings;
  final VoidCallback onAdmission;

  @override
  ConsumerState<ImageCustomKeyField> createState() =>
      _ImageCustomKeyFieldState();
}

class _ImageCustomKeyFieldState extends ConsumerState<ImageCustomKeyField> {
  final _draft = TextEditingController();
  bool _busy = false;

  Future<void> _commit({required bool clear}) async {
    if (!clear && _draft.text.trim().isEmpty) return;
    final notifier = ref.read(imageCustomAuthProvider.notifier);
    final input = clear ? '' : _draft.text;
    widget.onAdmission();
    setState(() => _busy = true);
    final pending = notifier.setApiKey(input, widget.settings);
    _draft.clear();
    try {
      await pending;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(imageCustomCredentialOwnerProvider, (_, _) => _draft.clear());
    final auth = ref.watch(imageCustomAuthProvider);
    final summary = auth.value;
    return MenuFieldItem(
      label: 'Custom image API key',
      controller: _draft,
      obscure: true,
      placeholder: 'Enter a replacement key',
      helper: auth.isLoading
          ? 'Reading protected storage…'
          : summary?.unknownCommit == true
          ? 'Protected write outcome unknown'
          : summary == null || summary.unavailable
          ? 'Protected storage unavailable'
          : summary.retired
          ? 'Key action retired; check the saved image settings'
          : summary.configured
          ? 'Key configured for this destination (not validated)'
          : 'No key configured for this destination',
      helperIsError: summary?.unavailable == true,
      suffix: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Replace key',
            icon: const Icon(Icons.save_outlined),
            onPressed: _busy ? null : () => _commit(clear: false),
          ),
          IconButton(
            tooltip: 'Clear the shared custom image key',
            icon: const Icon(Icons.key_off_outlined),
            onPressed: _busy ? null : () => _commit(clear: true),
          ),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }
}
