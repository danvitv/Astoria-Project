import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/app_db.dart';
import '../../../core/db/repositories/chat_message_migration_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart';
import '../../../core/state/db_provider.dart';

typedef ChatOpenLedgerMigrationRunner =
    Future<ChatOpenLedgerMigrationStatus> Function(
      String sessionId,
      bool Function() shouldPause,
      void Function(int staged, int total) onProgress,
    );

final chatOpenLedgerMigrationRunnerProvider =
    Provider<ChatOpenLedgerMigrationRunner>((ref) {
      final db = ref.watch(appDbProvider);
      final migration = ChatOpenLedgerMigration(db);
      return (id, shouldPause, onProgress) => migration.migrateOnOpen(
        id,
        shouldPause: () =>
            shouldPause() || !ref.mounted || ref.read(appDbProvider) != db,
        onProgress: onProgress,
      );
    });

enum ChatOpenLedgerMigrationStatus {
  skipped,
  paused,
  published,
  deferred,
  insufficientSpace,
}

typedef _MigrationProgress =
    ({bool isPublished, int stagedRuns, int totalRuns, bool hasEffects});

/// Best-effort reconciliation storage migration for the selected chat only.
/// Until publication commits, the repository keeps legacy evidence canonical.
final class ChatOpenLedgerMigration {
  ChatOpenLedgerMigration(AppDatabase db, {Future<int> Function()? freeBytes})
    : _db = db,
      _repo = LedgerReconciliationRunRepo(db),
      // Both migrations write the same SQLite database and journal. Reuse its
      // volume probe, not the transcript-size estimate (unrelated to Ledger).
      _freeBytes = freeBytes ?? (() => chatMessageMigrationFreeBytes(db));

  final AppDatabase _db;
  final LedgerReconciliationRunRepo _repo;
  final Future<int> Function() _freeBytes;
  // Publication uses a database-wide ticket. Two chat opens on the same
  // connection must not invalidate one another's automatic attempts.
  static final _active = Expando<Completer<void>>();
  static const _diskReserve = 64 * 1024 * 1024;

  /// Resumes from the repository's committed cursor. Progress counts staged
  /// run ordinals (including gaps without effects), not published effects.
  /// Genuine storage or verification errors propagate to the caller; benign
  /// races and low headroom return a status without changing the active format.
  Future<ChatOpenLedgerMigrationStatus> migrateOnOpen(
    String sessionId, {
    required bool Function() shouldPause,
    void Function(int staged, int total)? onProgress,
  }) async {
    // A replacement chat or resumed route may arrive before the old attempt
    // reaches a pause boundary. Wait without emitting blocking progress.
    while (!shouldPause()) {
      final active = _active[_db];
      if (active == null) break;
      await active.future;
    }
    if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
    final done = Completer<void>();
    _active[_db] = done;
    try {
      final initial = await _repo.readReconciliationMigrationProgress(sessionId);
      if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
      if (_nothingToMigrate(initial)) {
        return ChatOpenLedgerMigrationStatus.skipped;
      }

      // A reserve, not a size guarantee: staging and publication still rely
      // on atomic repo transactions if writes exhaust the volume.
      final available = await _freeBytes();
      if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
      if (available < _diskReserve) {
        return ChatOpenLedgerMigrationStatus.insufficientSpace;
      }

      final total = initial.totalRuns;
      var staged = initial.stagedRuns;
      onProgress?.call(staged, total);
      // Bound this attempt by the original head. If a new run arrives, the
      // repo declines publication and the next open can continue the prefix.
      while (staged < total) {
        if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
        final bool advanced;
        try {
          advanced = await _repo.stageNextReconciliationEffect(sessionId);
        } on StateError catch (error) {
          // The repo fence can detect a clear/delete or concurrent staging
          // between reading the source and committing this step.
          if (error.message != 'Reconciliation staging source changed') rethrow;
          return await _afterNoChange(sessionId, shouldPause);
        }
        if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
        if (!advanced) return await _afterNoChange(sessionId, shouldPause);
        staged++;
        onProgress?.call(staged, total);
        // Give route/lifecycle events an opportunity to request a pause.
        await Future<void>.delayed(Duration.zero);
      }

      if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
      if (initial.stagedRuns < total) {
        final remaining = await _freeBytes();
        if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
        if (remaining < _diskReserve) {
          return ChatOpenLedgerMigrationStatus.insufficientSpace;
        }
      }
      final published = await _repo.publishStagedReconciliation(
        sessionId,
        shouldPause: shouldPause,
      );
      if (published) return ChatOpenLedgerMigrationStatus.published;
      return await _afterNoChange(sessionId, shouldPause);
    } finally {
      _active[_db] = null;
      done.complete();
    }
  }

  static bool _nothingToMigrate(_MigrationProgress progress) =>
      progress.isPublished || progress.totalRuns == 0 || !progress.hasEffects;

  Future<ChatOpenLedgerMigrationStatus> _afterNoChange(
    String sessionId,
    bool Function() shouldPause,
  ) async {
    if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
    final current = await _repo.readReconciliationMigrationProgress(sessionId);
    if (shouldPause()) return ChatOpenLedgerMigrationStatus.paused;
    return _nothingToMigrate(current)
        ? ChatOpenLedgerMigrationStatus.skipped
        : ChatOpenLedgerMigrationStatus.deferred;
  }
}
