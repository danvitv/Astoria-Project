import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/db/repositories/chat_message_migration_repo.dart';
import '../../core/state/db_provider.dart';
import '../../shared/theme/app_colors.dart';
import '../../shared/widgets/glaze_action_button.dart';
import '../../shared/widgets/glaze_bottom_sheet.dart';
import 'chat_history_provider.dart';

Future<void> showChatMessageMigrationSheet(
  BuildContext context,
  WidgetRef ref,
  ChatSessionInfo session,
) async {
  final repo = ChatMessageMigrationRepo(ref.read(appDbProvider));
  final sessionName = session.sessionName?.trim();
  await GlazeBottomSheet.show<void>(
    context,
    title: 'chat_message_migration.title'.tr(),
    locked: true,
    isDismissible: false,
    child: _ChatMessageMigrationContent(
      repo: repo,
      sessionId: session.sessionId,
      characterName: session.fullCharacterName,
      sessionName: sessionName != null && sessionName.isNotEmpty
          ? sessionName
          : 'session_name'.tr(namedArgs: {'id': '${session.sessionIndex + 1}'}),
    ),
  );
}

class _ChatMessageMigrationContent extends StatefulWidget {
  const _ChatMessageMigrationContent({
    required this.repo,
    required this.sessionId,
    required this.characterName,
    required this.sessionName,
  });

  final ChatMessageMigrationRepo repo;
  final String sessionId;
  final String characterName;
  final String sessionName;

  @override
  State<_ChatMessageMigrationContent> createState() =>
      _ChatMessageMigrationContentState();
}

class _ChatMessageMigrationContentState
    extends State<_ChatMessageMigrationContent> {
  ChatMessageMigrationStatus? _status;
  String? _notice;
  bool _checking = false;
  bool _running = false;
  bool _pauseRequested = false;
  bool _completed = false;
  ({int copied, int total})? _progress;

  bool get _migratable =>
      _status == ChatMessageMigrationStatus.legacy ||
      _status == ChatMessageMigrationStatus.paused;

  @override
  void initState() {
    super.initState();
    _checkStatus();
  }

  Future<void> _checkStatus() async {
    if (_checking || _running) return;
    setState(() {
      _checking = true;
      _notice = null;
    });
    ChatMessageMigrationStatus? status;
    try {
      status = await widget.repo.status(widget.sessionId);
    } catch (_) {
      // Keep the action disabled until a fresh status can be read.
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      _checking = false;
      if (status == null) _notice = 'status_error';
    });
  }

  Future<void> _migrate() async {
    if (_running || _checking || !_migratable) return;
    setState(() {
      _running = true;
      _pauseRequested = false;
      _progress = null;
      _notice = null;
    });

    // Keep the sheet open until the repository reaches a durable boundary.
    // If the route is removed anyway, request a pause without touching UI.
    final repo = widget.repo;
    final sessionId = widget.sessionId;
    var diskUnavailable = false;
    var failed = false;
    try {
      await repo.migrate(
        sessionId,
        freeBytes: () async {
          try {
            final bytes = await chatMessageMigrationFreeBytes(repo.db);
            diskUnavailable = bytes <= 0;
            return bytes > 0 ? bytes : 0;
          } catch (_) {
            diskUnavailable = true;
            return 0;
          }
        },
        shouldPause: () => !mounted || _pauseRequested,
        onProgress: (copied, total) {
          if (!mounted) return;
          setState(() => _progress = (copied: copied, total: total));
        },
      );
    } catch (_) {
      failed = true;
    }
    if (!mounted) return;

    ChatMessageMigrationStatus? status;
    try {
      status = await repo.status(sessionId);
    } catch (_) {
      // Do not offer Start or Resume using the pre-migration status.
    }
    if (!mounted) return;
    setState(() {
      _status = status;
      _running = false;
      _completed = status == ChatMessageMigrationStatus.rows;
      if (status == null) {
        _notice = 'status_error';
      } else if (_migratable) {
        if (diskUnavailable) {
          _notice = 'disk_unavailable';
        } else if (failed || !_pauseRequested) {
          _notice = 'incomplete';
        } else if (status == ChatMessageMigrationStatus.legacy) {
          _notice = 'paused_before_copy';
        }
      }
    });
  }

  Future<void> _discard() async {
    if (_running || _checking) return;
    final confirmed = await GlazeBottomSheet.show<bool>(
      context,
      title: _text('discard'),
      bigInfo: BottomSheetBigInfo(
        icon: Icons.delete_outline,
        description: _text('discard_confirm'),
      ),
      items: [
        BottomSheetItem(
          label: _text('discard'),
          isDestructive: true,
          onTap: () => Navigator.of(context, rootNavigator: true).pop(true),
        ),
        BottomSheetItem(
          label: 'btn_cancel'.tr(),
          onTap: () => Navigator.of(context, rootNavigator: true).pop(false),
        ),
      ],
    );
    if (!mounted || confirmed != true) return;
    setState(() => _checking = true);
    try {
      await widget.repo.discard(widget.sessionId);
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _checking = false;
        _notice = 'discard_failed';
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _checking = false;
      _progress = null;
    });
    await _checkStatus();
  }

  String _text(String key) => 'chat_message_migration.$key'.tr();

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final notice = _notice;
    final statusText = switch (_status) {
      ChatMessageMigrationStatus.legacy => 'legacy',
      ChatMessageMigrationStatus.paused => 'paused',
      ChatMessageMigrationStatus.rows => _completed ? 'completed' : 'rows',
      ChatMessageMigrationStatus.missing => 'missing',
      null => null,
    };
    final resuming = _status == ChatMessageMigrationStatus.paused;
    return PopScope(
      canPop: !_running,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${widget.characterName} — ${widget.sessionName}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: 12),
            if (_checking || _running) ...[
              Text(
                _text(
                  _checking
                      ? 'checking'
                      : (_pauseRequested ? 'pausing' : 'copying'),
                ),
              ),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: progress != null && progress.total > 0
                    ? (progress.copied / progress.total)
                          .clamp(0.0, 1.0)
                          .toDouble()
                    : null,
              ),
              if (progress != null)
                Text(
                  'chat_message_migration.progress'.tr(
                    namedArgs: {
                      'copied': '${progress.copied}',
                      'total': '${progress.total}',
                    },
                  ),
                ),
            ] else if (statusText != null) ...[
              Text(_text(statusText)),
              if (_migratable) ...[
                const SizedBox(height: 8),
                Text(_text('opt_in')),
              ],
            ],
            if (notice != null) ...[
              const SizedBox(height: 8),
              Text(
                _text(notice),
                style: TextStyle(color: context.cs.onSurfaceVariant),
              ),
            ],
            const SizedBox(height: 16),
            if (_running)
              GlazeActionButton(
                icon: Icons.pause_rounded,
                label: _text('pause'),
                onTap: _pauseRequested
                    ? null
                    : () => setState(() => _pauseRequested = true),
                expand: true,
              )
            else ...[
              if (!_checking && (_migratable || _status == null)) ...[
                GlazeActionButton(
                  icon: _status == null
                      ? Icons.refresh_rounded
                      : Icons.play_arrow_rounded,
                  label: _status == null
                      ? 'btn_retry'.tr()
                      : _text(resuming ? 'resume' : 'start'),
                  onTap: _status == null ? _checkStatus : _migrate,
                  tone: GlazeActionTone.primary,
                  expand: true,
                ),
                const SizedBox(height: 8),
              ],
              if (!_checking && resuming) ...[
                GlazeActionButton(
                  icon: Icons.delete_outline,
                  label: _text('discard'),
                  onTap: _discard,
                  tone: GlazeActionTone.destructive,
                  expand: true,
                ),
                const SizedBox(height: 8),
              ],
              GlazeActionButton(
                icon: Icons.close_rounded,
                label: 'btn_close'.tr(),
                onTap: () => Navigator.of(context).pop(),
                expand: true,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
