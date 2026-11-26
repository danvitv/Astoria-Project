import 'dart:async';
import 'dart:io' show Platform;

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/chat_message_migration_repo.dart';
import '../../../core/db/repositories/database_compaction.dart';
import '../../../core/db/repositories/lorebook_manifest_storage.dart';
import '../../../core/state/db_provider.dart';
import 'chat_open_ledger_migration.dart';

const chatOpenMigrationEnabled = bool.fromEnvironment(
  'ASTORIA_CHAT_AUTOMIGRATION',
  defaultValue: true,
);
// Enabled by default after the emulator rehearsal over every reconciliation
// session of a database copy; `false` restores the legacy reader untouched.
const chatOpenLedgerMigrationEnabled = bool.fromEnvironment(
  'ASTORIA_LEDGER_AUTOMIGRATION',
  defaultValue: true,
);
const chatOpenManifestStorageEnabled = lorebookEntrySnapshotsEnabled;

// Automatic file compaction is off on Android until the abort seen during the
// rebuild on a phone (25.11.2026) is understood. `ASTORIA_DB_COMPACTION=true`
// or `=false` overrides the platform default for a diagnostic build.
const _compactionOverride = bool.fromEnvironment('ASTORIA_DB_COMPACTION');
const _compactionForced = bool.hasEnvironment('ASTORIA_DB_COMPACTION');
bool get chatOpenCompactionEnabled =>
    _compactionForced ? _compactionOverride : !Platform.isAndroid;

typedef ChatOpenMigrationRunner =
    Future<ChatMessageMigrationStatus> Function(
      String sessionId,
      bool Function() shouldPause,
      void Function(int copied, int total) onProgress,
    );

final chatOpenMigrationRunnerProvider = Provider<ChatOpenMigrationRunner>((
  ref,
) {
  final db = ref.watch(appDbProvider);
  return (id, shouldPause, onProgress) =>
      ChatMessageMigrationRepo(db).migrateOnOpen(
        id,
        shouldPause: () =>
            shouldPause() || !ref.mounted || ref.read(appDbProvider) != db,
        freeBytes: () => chatMessageMigrationFreeBytes(db),
        onProgress: onProgress,
      );
});

/// Best-effort file compaction after a published storage migration. The
/// default reads the application database; tests that pump `ChatOpenMigration`
/// must override it together with both migration runners. The second argument
/// is called only when a rebuild is about to start.
typedef ChatOpenCompactionRunner =
    Future<DatabaseCompactionStatus> Function(
      bool Function() shouldPause,
      void Function() onRebuildStart,
    );

final chatOpenCompactionRunnerProvider = Provider<ChatOpenCompactionRunner>((
  ref,
) {
  if (!chatOpenCompactionEnabled) {
    return (_, _) async => DatabaseCompactionStatus.disabled;
  }
  final db = ref.watch(appDbProvider);
  final compaction = DatabaseCompaction(db);
  return (shouldPause, onRebuildStart) => compaction.afterMigration(
    shouldPause: () =>
        shouldPause() || !ref.mounted || ref.read(appDbProvider) != db,
    onRebuildStart: onRebuildStart,
  );
});

/// Best-effort storage pass over lorebook-use manifests: the entry text that
/// repeats across generations of a chat moves into shared snapshots. It starts
/// only after the chat has settled, never blocks it, and can resume when the
/// chat is ready again. Tests may override it with a no-op.
typedef ChatOpenManifestStorageRunner =
    Future<void> Function(bool Function() shouldPause);

final chatOpenManifestStorageRunnerProvider =
    Provider<ChatOpenManifestStorageRunner>((ref) {
      if (!chatOpenManifestStorageEnabled) return (_) async {};
      final db = ref.watch(appDbProvider);
      return (shouldPause) => LorebookManifestStorage(db).compactStored(
        shouldPause: () =>
            shouldPause() || !ref.mounted || ref.read(appDbProvider) != db,
      );
    });

/// Starts only after the selected chat has rendered; the chat remains visible
/// but is temporarily blocked until the best-effort copy is complete.
class ChatOpenMigration extends ConsumerStatefulWidget {
  const ChatOpenMigration({
    super.key,
    required this.sessionId,
    required this.child,
    this.ready = true,
    this.onBlockingChanged,
    this.migrateMessages = chatOpenMigrationEnabled,
    this.migrateLedger = chatOpenLedgerMigrationEnabled,
    this.migrateManifestStorage = chatOpenManifestStorageEnabled,
  });

  final String? sessionId;
  final Widget child;
  final bool ready;
  final ValueChanged<bool>? onBlockingChanged;
  final bool migrateMessages;
  final bool migrateLedger;
  final bool migrateManifestStorage;

  @override
  ConsumerState<ChatOpenMigration> createState() => _ChatOpenMigrationState();
}

class _ChatOpenMigrationState extends ConsumerState<ChatOpenMigration> {
  final _binding = WidgetsBinding.instance;
  late final AppLifecycleListener _lifecycle;
  bool _started = false;
  bool _blocking = false;
  bool _failed = false;
  bool _ledgerPhase = false;
  bool _compacting = false;
  bool _finishedForSession = false;
  bool _manifestRunning = false;
  bool _manifestFinishedForSession = false;
  int _copied = 0;
  int _total = 0;
  int _epoch = 0;

  bool get _isForeground =>
      _binding.lifecycleState == null ||
      _binding.lifecycleState == AppLifecycleState.resumed;

  bool get _hasChatMigration => widget.migrateMessages || widget.migrateLedger;
  bool get _canStartChatMigration =>
      _hasChatMigration && !_started && !_finishedForSession;
  bool get _canStartManifestStorage =>
      widget.migrateManifestStorage &&
      (!_hasChatMigration || _finishedForSession) &&
      !_blocking &&
      !_manifestRunning &&
      !_manifestFinishedForSession;

  bool _shouldPause(int epoch) =>
      !mounted || epoch != _epoch || !_isForeground || !widget.ready;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) {
          _epoch++;
          _started = false;
          _setBlocking(false);
        } else {
          _schedule();
        }
      },
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // This wrapper exists only for the selected ChatScreen. Route-current and
    // TickerMode checks are unreliable through the app's nested shell; relying
    // on them could silently skip migration every time a chat is opened.
    _schedule();
  }

  @override
  void didUpdateWidget(ChatOpenMigration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.sessionId == widget.sessionId) {
      if (oldWidget.ready && !widget.ready) {
        _epoch++;
        if (!_finishedForSession) {
          _started = false;
          _setBlocking(false, deferNotification: true);
        }
      }
      if (!oldWidget.ready && widget.ready) _schedule();
      return;
    }
    _epoch++;
    _started = false;
    _failed = false;
    _finishedForSession = false;
    _manifestFinishedForSession = false;
    _copied = 0;
    _total = 0;
    _setBlocking(false, deferNotification: true);
    _schedule();
  }

  void _schedule() {
    final id = widget.sessionId;
    if (id == null ||
        !widget.ready ||
        !_isForeground ||
        (!_canStartChatMigration && !_canStartManifestStorage)) {
      return;
    }
    final epoch = _epoch;
    _binding.addPostFrameCallback((_) {
      if (_shouldPause(epoch)) return;
      if (_canStartChatMigration) {
        _started = true;
        _failed = false;
        _ledgerPhase = false;
        _compacting = false;
        unawaited(_run(id, epoch));
      } else if (_canStartManifestStorage) {
        unawaited(_runManifestStorage(epoch));
      }
    });
    _binding.ensureVisualUpdate();
  }

  Future<void> _run(String id, int epoch) async {
    try {
      bool shouldPause() => _shouldPause(epoch);
      if (shouldPause()) return;
      void progress(int copied, int total) {
        if (shouldPause()) return;
        setState(() {
          _copied = copied;
          _total = total;
        });
        _setBlocking(true);
      }

      if (widget.migrateMessages) {
        final result = await ref.read(chatOpenMigrationRunnerProvider)(
          id,
          shouldPause,
          progress,
        );
        if (shouldPause()) return;
        _failed = result != ChatMessageMigrationStatus.rows;
      }
      if (_failed || !widget.migrateLedger) return;
      _ledgerPhase = true;
      _setBlocking(false);
      final status = await ref.read(chatOpenLedgerMigrationRunnerProvider)(
        id,
        shouldPause,
        progress,
      );
      // Free pages exist only after a published migration. A paused or deferred
      // attempt publishes nothing, so there is nothing to reclaim yet.
      final settled =
          status == ChatOpenLedgerMigrationStatus.published ||
          status == ChatOpenLedgerMigrationStatus.skipped;
      if (shouldPause() || !settled) return;
      _ledgerPhase = false;
      await ref.read(chatOpenCompactionRunnerProvider)(shouldPause, () {
        // Only a rebuild that is about to run blocks the chat; the check
        // itself must not flash a dialog on every open.
        _compacting = true;
        _setBlocking(true);
      });
    } catch (_) {
      // Ledger keeps the old reader until verified publication; a failed
      // best-effort attempt must never prevent entering the chat.
      if (mounted && epoch == _epoch && !_ledgerPhase) _failed = true;
    } finally {
      if (mounted && epoch == _epoch) {
        _started = true;
        _finishedForSession = true;
        if (_failed && _blocking) {
          setState(() {});
        } else {
          _setBlocking(false);
        }
        _schedule();
      }
    }
  }

  Future<void> _runManifestStorage(int epoch) async {
    // Do not start a second pass until this one yields its current batch, even
    // if a reply or session switch has already invalidated its epoch.
    _manifestRunning = true;
    try {
      await ref.read(chatOpenManifestStorageRunnerProvider)(
        () => _shouldPause(epoch),
      );
    } catch (_) {
      // Storage only: a failed pass leaves exact logical rows behind.
      // Retry on the next open, not every frame.
    } finally {
      _manifestRunning = false;
      if (mounted) {
        if (!_shouldPause(epoch)) _manifestFinishedForSession = true;
        _schedule();
      }
    }
  }

  void _continueLegacy() {
    if (_ledgerPhase) {
      _epoch++;
      _finishedForSession = true;
    }
    _failed = false;
    _setBlocking(false);
    _schedule();
  }

  void _setBlocking(bool value, {bool deferNotification = false}) {
    if (_blocking == value) return;
    _blocking = value;
    if (deferNotification) {
      // didUpdateWidget already schedules a build. Notify the ancestor after
      // this frame rather than asking it to rebuild from a descendant's build.
      _binding.addPostFrameCallback((_) {
        if (mounted && _blocking == value) {
          widget.onBlockingChanged?.call(value);
        }
      });
    } else {
      widget.onBlockingChanged?.call(value);
      if (mounted) setState(() {});
    }
  }

  @override
  void dispose() {
    _epoch++;
    widget.onBlockingChanged?.call(false);
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_blocking) return widget.child;
    final scheme = Theme.of(context).colorScheme;
    final verifyingLedger = _ledgerPhase && _copied >= _total;
    final progress = _total > 0 && !verifyingLedger && !_compacting
        ? (_copied / _total).clamp(0.0, 1.0)
        : null;
    return Focus(
      autofocus: true,
      onKeyEvent: (_, _) => KeyEventResult.handled,
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          const ModalBarrier(dismissible: false, color: Color(0x99000000)),
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 360),
              child: Material(
                color: scheme.surface,
                borderRadius: BorderRadius.circular(18),
                elevation: 12,
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        _compacting
                            ? 'chat_message_migration.compacting_title'.tr()
                            : 'chat_message_migration.blocking_title'.tr(),
                        style: Theme.of(context).textTheme.titleMedium,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 18),
                      LinearProgressIndicator(
                        key: const ValueKey('migration-progress'),
                        value: progress,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        _compacting
                            ? 'chat_message_migration.compacting'.tr()
                            : _ledgerPhase
                            ? (verifyingLedger
                                  ? 'chat_message_migration.ledger_verifying'
                                        .tr()
                                  : 'chat_message_migration.ledger_progress'.tr(
                                      namedArgs: {
                                        'copied': '$_copied',
                                        'total': '$_total',
                                      },
                                    ))
                            : _total == 0
                            ? 'chat_message_migration.blocking_preparing'.tr()
                            : 'chat_message_migration.progress'.tr(
                                namedArgs: {
                                  'copied': '$_copied',
                                  'total': '$_total',
                                },
                              ),
                        textAlign: TextAlign.center,
                      ),
                      if (_failed) ...[
                        const SizedBox(height: 10),
                        Text(
                          'chat_message_migration.blocking_failed'.tr(),
                          textAlign: TextAlign.center,
                          style: TextStyle(color: scheme.error),
                        ),
                      ],
                      if (_failed || _ledgerPhase) ...[
                        const SizedBox(height: 14),
                        TextButton(
                          key: const ValueKey('continue-legacy'),
                          onPressed: _continueLegacy,
                          child: Text(
                            (_ledgerPhase
                                    ? 'chat_message_migration.ledger_continue'
                                    : 'chat_message_migration.continue_legacy')
                                .tr(),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
