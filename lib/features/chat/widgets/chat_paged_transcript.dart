import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/state/character_provider.dart';
import '../../../shared/widgets/glaze_scaffold.dart';
import '../../../shared/widgets/glaze_spinner.dart';
import '../chat_session_service.dart';
import 'session_lifecycle_tracker.dart';

/// The initial live chat surface. It never watches or constructs a ChatSession.
/// Rich rendering and transcript-dependent actions belong to the canonical UI.
class ChatPagedTranscript extends ConsumerStatefulWidget {
  const ChatPagedTranscript({
    super.key,
    required this.initialPage,
    required this.onOpen,
    required this.onRefresh,
  });

  final ChatOpeningPage initialPage;
  final VoidCallback onOpen;
  final VoidCallback onRefresh;

  @override
  ConsumerState<ChatPagedTranscript> createState() =>
      _ChatPagedTranscriptState();
}

class _ChatPagedTranscriptState extends ConsumerState<ChatPagedTranscript> {
  late ChatOpeningPage _oldest = widget.initialPage;
  // Newest first: adding older pages leaves the current scroll offset intact.
  late final _messages = widget.initialPage.plainMessages!.reversed.toList();
  late final StreamSubscription<void> _changes;
  bool _verified = false;
  bool _validating = false;
  bool _validateAgain = false;
  bool _loadingOlder = false;
  bool _retired = false;

  @override
  void initState() {
    super.initState();
    _changes = ref
        .read(chatOpeningServiceProvider)
        .openingPageChanges(widget.initialPage)
        .listen(
          (_) => unawaited(_validate()),
          onError: (Object _) => _retire(),
        );
    unawaited(_validate());
  }

  @override
  void dispose() {
    unawaited(_changes.cancel());
    super.dispose();
  }

  Future<void> _validate() async {
    if (!mounted || _retired) return;
    if (_validating) {
      _validateAgain = true;
      return;
    }
    _validating = true;
    try {
      do {
        _validateAgain = false;
        if (!await ref
            .read(chatOpeningServiceProvider)
            .isOpeningPageCurrent(widget.initialPage)) {
          _retire();
          return;
        }
      } while (mounted && !_retired && _validateAgain);
      if (mounted && !_retired && !_verified) setState(() => _verified = true);
    } catch (_) {
      _retire();
    } finally {
      _validating = false;
    }
  }

  Future<void> _loadOlder() async {
    if (!_verified || _loadingOlder || _retired) return;
    setState(() => _loadingOlder = true);
    try {
      final page = await ref
          .read(chatOpeningServiceProvider)
          .readOlderOpeningPage(_oldest);
      if (!mounted || _retired) return;
      final older = page?.plainMessages;
      if (page == null) {
        _retire();
        return;
      }
      if (older == null) {
        setState(() {
          _requiresFullChat = true;
          _loadingOlder = false;
        });
        return;
      }
      setState(() {
        _messages.addAll(older.reversed);
        _oldest = page;
        _loadingOlder = false;
      });
    } catch (_) {
      _retire();
    }
  }

  bool _requiresFullChat = false;

  void _retire() {
    if (!mounted || _retired) return;
    setState(() => _retired = true);
  }

  @override
  Widget build(BuildContext context) {
    final charId = widget.initialPage.request.charId;
    final character = ref.watch(characterByIdProvider(charId));
    return SessionLifecycleTracker(
      charId: charId,
      observesCanonical: false,
      child: GlazeScaffold(
        title: character?.name ?? 'Chat',
        onBack: () => context.go('/'),
        body: _retired
            ? Center(
                child: FilledButton(
                  onPressed: widget.onRefresh,
                  child: Text('btn_reload'.tr()),
                ),
              )
            : !_verified
            ? const Center(child: GlazeSpinner())
            : SafeArea(
                top: false,
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 720),
                    child: Column(
                      children: [
                        Expanded(
                          child: ListView.builder(
                            reverse: true,
                            padding: const EdgeInsets.all(12),
                            itemCount:
                                _messages.length +
                                (_oldest.hasOlder && !_requiresFullChat
                                    ? 1
                                    : 0),
                            itemBuilder: (context, index) {
                              if (index == _messages.length) {
                                return Center(
                                  child: TextButton(
                                    onPressed: _loadingOlder
                                        ? null
                                        : _loadOlder,
                                    child: Text('catalog_load_more'.tr()),
                                  ),
                                );
                              }
                              final message = _messages[index];
                              return ListTile(
                                key: ValueKey(message.id),
                                title: Text(
                                  (message.role == 'user'
                                          ? 'role_user'
                                          : 'role_assistant')
                                      .tr(),
                                ),
                                subtitle: SelectableText(message.text),
                              );
                            },
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: OutlinedButton.icon(
                              onPressed: widget.onOpen,
                              icon: const Icon(Icons.edit_note),
                              label: Text(
                                'chat_message_migration.ledger_continue'.tr(),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
      ),
    );
  }
}
