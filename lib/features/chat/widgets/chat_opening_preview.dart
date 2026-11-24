import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/widgets/glaze_spinner.dart';
import '../chat_session_service.dart';

/// Deliberately has no chat provider, composer, message actions, or WebView.
/// Going to the full chat mounts the ordinary owner with its canonical state.
class ChatOpeningPreview extends ConsumerStatefulWidget {
  const ChatOpeningPreview({
    super.key,
    required this.initialPage,
    required this.onOpen,
    required this.onRefresh,
  });

  final ChatOpeningPage initialPage;
  final VoidCallback onOpen;
  final VoidCallback onRefresh;

  @override
  ConsumerState<ChatOpeningPreview> createState() => _ChatOpeningPreviewState();
}

class _ChatOpeningPreviewState extends ConsumerState<ChatOpeningPreview> {
  late ChatOpeningPage _page = widget.initialPage;
  bool _loading = false;
  bool _reload = false;
  bool _verified = false;
  int _epoch = 0;
  late final StreamSubscription<void> _changes;

  @override
  void initState() {
    super.initState();
    final service = ref.read(chatOpeningServiceProvider);
    _changes = service
        .openingPageChanges(_page)
        .listen((_) => _retire(), onError: (Object _) => _retire());
    unawaited(_verifyInitial(service));
  }

  Future<void> _verifyInitial(ChatSessionService service) async {
    final epoch = _epoch;
    bool current;
    try {
      current = await service.isOpeningPageCurrent(_page);
    } catch (_) {
      current = false;
    }
    if (!mounted || epoch != _epoch) return;
    if (!current) {
      _retire();
      return;
    }
    setState(() => _verified = true);
  }

  void _retire() {
    if (!mounted || _reload) return;
    _epoch++;
    setState(() {
      _reload = true;
      _loading = false;
    });
  }

  @override
  void dispose() {
    unawaited(_changes.cancel());
    super.dispose();
  }

  Future<void> _older() async {
    if (_loading || _reload || !_verified) return;
    final epoch = _epoch;
    setState(() => _loading = true);
    ChatOpeningPage? older;
    try {
      // Use the widget's container without starting a canonical chat owner.
      older = await ref
          .read(chatOpeningServiceProvider)
          .readOlderOpeningPage(_page);
    } catch (_) {
      // A stale or unavailable snapshot can only be replaced, never extended.
    }
    if (!mounted || epoch != _epoch) return;
    setState(() {
      _loading = false;
      _reload = older == null;
      if (older != null) _page = older;
    });
  }

  @override
  Widget build(BuildContext context) {
    final start = _page.startIndex;
    final end = start + _page.messages.length;
    return SafeArea(
      top: false,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  children: [
                    Text(
                      '${'label_preview'.tr()} · ${start + 1}–$end / ${_page.totalCount}',
                    ),
                    if (_reload || start != widget.initialPage.startIndex)
                      TextButton(
                        onPressed: _loading ? null : widget.onRefresh,
                        child: Text('btn_reload'.tr()),
                      ),
                    if (!_reload && _verified && _page.hasOlder)
                      TextButton(
                        onPressed: _loading ? null : _older,
                        child: Text('catalog_load_more'.tr()),
                      ),
                    FilledButton(
                      onPressed: widget.onOpen,
                      child: Text(
                        'chat_message_migration.ledger_continue'.tr(),
                      ),
                    ),
                  ],
                ),
              ),
              if (_loading || (!_verified && !_reload)) const GlazeSpinner(),
              if (_verified && !_reload)
                Expanded(
                  child: ListView.builder(
                    key: ValueKey(start),
                    reverse: start == widget.initialPage.startIndex,
                    padding: const EdgeInsets.all(16),
                    itemCount: _page.messages.length,
                    itemBuilder: (context, i) {
                      final index = start == widget.initialPage.startIndex
                          ? _page.messages.length - 1 - i
                          : i;
                      final message = _page.messages[index];
                      final role = switch (message.role) {
                        'user' => 'role_user'.tr(),
                        'assistant' || 'character' => 'role_assistant'.tr(),
                        _ => '',
                      };
                      return ListTile(
                        title: Text('#${start + index + 1}  $role'),
                        subtitle: Text(
                          message.text ?? 'no_preview_available'.tr(),
                        ),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
