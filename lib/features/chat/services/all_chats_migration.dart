import 'dart:async';

import 'package:drift/drift.dart' show QueryRow;
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/db/app_db.dart';
import '../../../core/db/repositories/chat_message_migration_repo.dart';
import '../../../core/db/repositories/database_compaction.dart';
import '../../../core/navigation/router.dart' show rootNavigatorKey;
import '../../../core/services/onboarding_service.dart';
import '../../../core/state/db_provider.dart';
import 'chat_open_ledger_migration.dart';
import 'chat_open_migration.dart';

enum AllChatsMigrationPhase { messages, ledger, compacting }

typedef AllChatsMigrationRunner =
    Future<AllChatsMigrationReport> Function({
      required bool Function() shouldPause,
      required bool migrateMessages,
      required bool migrateLedger,
      void Function(AllChatsMigrationProgress progress)? onProgress,
    });

final allChatsMigrationRunnerProvider = Provider<AllChatsMigrationRunner>((
  ref,
) {
  final db = ref.watch(appDbProvider);
  final migration = AllChatsMigration(db);
  return ({
    required shouldPause,
    required migrateMessages,
    required migrateLedger,
    onProgress,
  }) => migration.run(
    shouldPause: shouldPause,
    migrateMessages: migrateMessages,
    migrateLedger: migrateLedger,
    onProgress: onProgress,
  );
});

/// What still needs the new storage. Zero means the prompt is not shown.
typedef AllChatsMigrationPending = ({int chats, int ledgers});

/// Reads the application database; tests that offer the prompt override it.
final allChatsMigrationPendingProvider =
    Provider<Future<AllChatsMigrationPending> Function()>((ref) {
      final migration = AllChatsMigration(ref.watch(appDbProvider));
      return migration.pending;
    });

class AllChatsMigrationProgress {
  const AllChatsMigrationProgress({
    required this.phase,
    required this.done,
    required this.total,
  });

  final AllChatsMigrationPhase phase;
  final int done;
  final int total;
}

class AllChatsMigrationReport {
  const AllChatsMigrationReport({
    required this.chats,
    required this.ledgers,
    required this.failures,
    required this.paused,
  });

  final int chats;
  final int ledgers;
  final int failures;
  final bool paused;

  /// Whether anything could have changed on disk.
  bool get touchedAnything => chats + ledgers > 0 && !paused;
}

/// Moves every chat to the new storage in one pass: messages first, then the
/// Ledger and reconciliation history of every session that has one. Each step
/// is the same production call the chat screen makes when it opens, so the
/// result is identical to opening every chat in turn.
final class AllChatsMigration {
  AllChatsMigration(AppDatabase db, {Future<int> Function()? freeBytes})
    : _db = db,
      _freeBytes = freeBytes ?? (() => chatMessageMigrationFreeBytes(db));

  final AppDatabase _db;
  final Future<int> Function() _freeBytes;

  static const promptKey = 'chat_storage_migration_prompt_answered';

  /// Chats without a message-storage row, and sessions that still keep at
  /// least one full before/after snapshot.
  Future<AllChatsMigrationPending> pending() async {
    final chats = await _db.customSelect('''
          SELECT count(*) AS n FROM chat_sessions s
          WHERE NOT EXISTS (SELECT 1 FROM chat_message_storage_rows st
            WHERE st.session_id = s.session_id)
        ''').getSingle();
    final ledgers = await _db.customSelect('''
          SELECT count(DISTINCT session_id) AS n FROM ledger_reconciliation_effects
          WHERE before_ledger_json <> '[]' OR after_ledger_json <> '[]'
            OR before_knowledge_json <> '[]' OR after_knowledge_json <> '[]'
        ''').getSingle();
    return (chats: chats.read<int>('n'), ledgers: ledgers.read<int>('n'));
  }

  Future<AllChatsMigrationReport> run({
    required bool Function() shouldPause,
    required bool migrateMessages,
    required bool migrateLedger,
    void Function(AllChatsMigrationProgress progress)? onProgress,
  }) async {
    // Newest first: the chats the user is most likely to open next. Only
    // chats still in the older storage are visited, so a resumed pass does
    // not walk through what it already moved.
    final chats = migrateMessages
        ? await _db.customSelect('''
                SELECT s.session_id AS sid FROM chat_sessions s
                WHERE NOT EXISTS (SELECT 1 FROM chat_message_storage_rows st
                  WHERE st.session_id = s.session_id)
                ORDER BY s.updated_at DESC, s.session_id
                ''').get()
        : const <QueryRow>[];
    final ledgers = migrateLedger
        ? await _db
              .customSelect(
                'SELECT DISTINCT session_id AS sid '
                'FROM reconciliation_successful_runs ORDER BY session_id',
              )
              .get()
        : const <QueryRow>[];
    final total = chats.length + ledgers.length;
    var done = 0;
    var failures = 0;

    // A paused step keeps its committed prefix; the next run resumes there.
    if (shouldPause()) {
      return AllChatsMigrationReport(
        chats: 0,
        ledgers: 0,
        failures: 0,
        paused: true,
      );
    }

    final messages = ChatMessageMigrationRepo(_db);
    // Only chats that really moved count; one that keeps its older storage
    // reports that when opened.
    var movedChats = 0;
    for (final chat in chats) {
      if (shouldPause()) break;
      try {
        final status = await messages.migrateOnOpen(
          chat.read<String>('sid'),
          shouldPause: shouldPause,
          freeBytes: _freeBytes,
        );
        if (status == ChatMessageMigrationStatus.rows) movedChats++;
      } catch (_) {
        // One chat that cannot move must not hold back the others. It keeps
        // its original storage and reports the error when opened.
        failures++;
      }
      if (shouldPause()) break;
      done++;
      onProgress?.call(
        AllChatsMigrationProgress(
          phase: AllChatsMigrationPhase.messages,
          done: done,
          total: total,
        ),
      );
    }

    final ledgersDone = done == chats.length;
    if (ledgersDone) {
      final migration = ChatOpenLedgerMigration(_db, freeBytes: _freeBytes);
      for (final row in ledgers) {
        if (shouldPause()) break;
        try {
          await migration.migrateOnOpen(
            row.read<String>('sid'),
            shouldPause: shouldPause,
          );
        } catch (_) {
          failures++;
        }
        if (shouldPause()) break;
        done++;
        onProgress?.call(
          AllChatsMigrationProgress(
            phase: AllChatsMigrationPhase.ledger,
            done: done,
            total: total,
          ),
        );
      }
    }

    return AllChatsMigrationReport(
      chats: movedChats,
      ledgers: ledgersDone ? done - chats.length : 0,
      failures: failures,
      paused: done < total,
    );
  }
}

/// Blocking pass over every chat. It offers no way out: every step is short
/// and keeps its progress, and leaving in the middle of the list would only
/// repeat the question. Going to the background pauses until the user
/// returns, on the same screen; the compaction check at the end is the same
/// one a single chat runs after its own migration.
class AllChatsMigrationScreen extends ConsumerStatefulWidget {
  const AllChatsMigrationScreen({super.key});

  @override
  ConsumerState<AllChatsMigrationScreen> createState() =>
      _AllChatsMigrationScreenState();
}

class _AllChatsMigrationScreenState
    extends ConsumerState<AllChatsMigrationScreen> {
  AppLifecycleListener? _lifecycle;
  AllChatsMigrationProgress? _progress;
  bool _compacting = false;
  bool _running = false;
  bool _pausedReport = false;

  /// Only a real departure pauses the pass. `inactive` is how a desktop
  /// window reports lost focus and a phone its notification shade; treating
  /// it as background stopped the pass whenever the user looked elsewhere.
  bool get _isForeground => !const {
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.detached,
  }.contains(WidgetsBinding.instance.lifecycleState);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (!mounted) return;
        setState(() {});
        if (state == AppLifecycleState.resumed) unawaited(_run());
      },
    );
    unawaited(_run());
  }

  @override
  void dispose() {
    _lifecycle?.dispose();
    super.dispose();
  }

  Future<void> _run() async {
    // A resume that arrives while a step is still finishing must not start
    // a second pass over the same chats.
    if (_running) return;
    _running = true;
    bool shouldPause() => !mounted || !_isForeground;
    try {
      while (mounted && _isForeground) {
        final report = await ref.read(allChatsMigrationRunnerProvider)(
          shouldPause: shouldPause,
          migrateMessages: chatOpenMigrationEnabled,
          migrateLedger: chatOpenLedgerMigrationEnabled,
          onProgress: (progress) {
            if (mounted) setState(() => _progress = progress);
          },
        );
        if (report.paused) {
          // A resume that came while the last step was finishing was refused
          // by the guard above: continue here instead of waiting for it again.
          if (mounted && _isForeground) continue;
          break;
        }
        // Free pages exist only after a published migration, and the check
        // must not start while the user is away.
        final compacted = report.touchedAnything
            ? await ref.read(chatOpenCompactionRunnerProvider)(shouldPause, () {
                if (mounted) setState(() => _compacting = true);
              })
            : DatabaseCompactionStatus.belowThreshold;
        if (compacted == DatabaseCompactionStatus.paused && !_isForeground) {
          break;
        }
        _finish();
        return;
      }
      // The screen stays until the pass is done: it offers no way out, and
      // closing it here would leave the user with no visible migration.
      if (mounted) setState(() => _pausedReport = true);
    } catch (_) {
      // The chat-level report already says which chats kept their storage.
      _finish();
    } finally {
      _running = false;
    }
  }

  void _finish() {
    if (!mounted) return;
    Navigator.of(context, rootNavigator: true).pop();
  }

  @override
  Widget build(BuildContext context) {
    final progress = _progress;
    final paused = _pausedReport || !_isForeground;
    return PopScope(
      canPop: false,
      child: Scaffold(
        key: const ValueKey('all-chats-migration'),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 360),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _compacting
                        ? 'chat_message_migration.compacting_title'.tr()
                        : 'chat_message_migration.all_chats_running_title'.tr(),
                    style: Theme.of(context).textTheme.titleMedium,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 18),
                  LinearProgressIndicator(
                    key: const ValueKey('all-chats-migration-progress'),
                    value:
                        _compacting || progress == null || progress.total == 0
                        ? null
                        : (progress.done / progress.total).clamp(0.0, 1.0),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    _compacting
                        ? 'chat_message_migration.compacting'.tr()
                        : paused
                        ? 'chat_message_migration.all_chats_paused'.tr()
                        : 'chat_message_migration.all_chats_progress'.tr(
                            namedArgs: {
                              'done': '${progress?.done ?? 0}',
                              'total': '${progress?.total ?? 0}',
                              'phase':
                                  (progress?.phase ==
                                              AllChatsMigrationPhase.ledger
                                          ? 'chat_message_migration.all_chats_phase_ledger'
                                          : 'chat_message_migration.all_chats_phase_messages')
                                      .tr(),
                            },
                          ),
                    textAlign: TextAlign.center,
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

/// The one-time question at app entry. Answering either way records the
/// decision; dismissing the dialog counts as declining. With nothing to move
/// the question is recorded silently, so an up-to-date installation never
/// sees it.
Future<void> offerAllChatsMigration(WidgetRef ref, BuildContext context) async {
  final prefs = await SharedPreferences.getInstance();
  // A new installation has nothing to move; the question belongs to the
  // first launch that finds older data, never to the welcome screens.
  if (!await isOnboardingComplete(prefs)) return;
  if (prefs.getBool(AllChatsMigration.promptKey) ?? false) return;
  final work = await ref.read(allChatsMigrationPendingProvider)();
  if (work.chats + work.ledgers == 0) {
    await prefs.setBool(AllChatsMigration.promptKey, true);
    return;
  }
  if (!context.mounted) return;
  // The caller is the widget above MaterialApp, so the only usable navigator
  // is the root one. Looking it up from [context] would find none.
  final navigator =
      rootNavigatorKey.currentState ??
      Navigator.of(context, rootNavigator: true);
  if (!navigator.mounted) return;
  final migrate =
      await showDialog<bool>(
        context: navigator.context,
        useRootNavigator: true,
        builder: (dialogContext) => AlertDialog(
          key: const ValueKey('all-chats-migration-prompt'),
          title: Text('chat_message_migration.all_chats_title'.tr()),
          content: Text('chat_message_migration.all_chats_body'.tr()),
          actions: [
            TextButton(
              key: const ValueKey('all-chats-migration-cancel'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('chat_message_migration.all_chats_cancel'.tr()),
            ),
            FilledButton(
              key: const ValueKey('all-chats-migration-confirm'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('chat_message_migration.all_chats_confirm'.tr()),
            ),
          ],
        ),
      ) ??
      false;
  if (migrate && context.mounted) {
    await navigator.push<void>(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => const AllChatsMigrationScreen(),
      ),
    );
  }
  // The question is asked once: whatever a cut-short pass left behind moves
  // when its chat is opened.
  await prefs.setBool(AllChatsMigration.promptKey, true);
}
