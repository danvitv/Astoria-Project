import 'dart:async';

import '../app_db.dart';
import 'chat_message_migration_repo.dart';

enum DatabaseCompactionStatus {
  /// Automatic compaction is not offered here; nothing was read or rebuilt.
  disabled,

  /// Too few vacated pages to justify rebuilding the file.
  belowThreshold,

  /// Already rebuilt by this process; later launches check again.
  alreadyCompacted,
  paused,
  insufficientSpace,
  compacted,
  failed,
}

/// Reclaims file space that a storage migration left behind. SQLite keeps
/// vacated pages inside the database file for reuse, so publishing a migration
/// alone never makes the file, or a copy of it, smaller.
///
/// `VACUUM` cannot be interrupted once started and blocks every other database
/// operation until it finishes. Callers decide the moment; this class decides
/// whether the rebuild is worth it and safe on the current volume.
final class DatabaseCompaction {
  DatabaseCompaction(
    this.db, {
    Future<int> Function()? freeBytes,
    this.minFreeBytes = defaultMinFreeBytes,
    Future<void> Function(AppDatabase db)? rebuild,
  }) : _freeBytes = freeBytes ?? (() => chatMessageMigrationFreeBytes(db)),
       _rebuild = rebuild ?? rebuildFile;

  final AppDatabase db;
  final Future<int> Function() _freeBytes;
  final Future<void> Function(AppDatabase db) _rebuild;

  /// Vacated bytes below this stay in the file. One rebuild then serves many
  /// small migrations instead of stalling the chat after each of them.
  static const defaultMinFreeBytes = 256 * 1024 * 1024;

  /// SQLite rebuilds the database into a temporary copy and the write-ahead
  /// log before the original file shrinks. Both are gone when it finishes.
  static const _copiesOfDatabase = 2;
  static const _diskReserve = 64 * 1024 * 1024;

  // Publication and compaction share the database-wide verification ticket.
  // One rebuild per process and connection is the bounded, predictable cost.
  static final _compacted = Expando<bool>();
  static final _active = Expando<Completer<void>>();

  final int minFreeBytes;

  /// `shouldPause` is honoured only before the rebuild starts. `onRebuildStart`
  /// runs exactly once, immediately before it, so callers show a blocking state
  /// only for a rebuild that really happens and not for this cheap check.
  Future<DatabaseCompactionStatus> afterMigration({
    required bool Function() shouldPause,
    void Function()? onRebuildStart,
  }) async {
    while (!shouldPause()) {
      final active = _active[db];
      if (active == null) break;
      await active.future;
    }
    if (shouldPause()) return DatabaseCompactionStatus.paused;
    if (_compacted[db] == true) {
      return DatabaseCompactionStatus.alreadyCompacted;
    }
    final done = Completer<void>();
    _active[db] = done;
    try {
      final space = await readFreeSpace();
      if (shouldPause()) return DatabaseCompactionStatus.paused;
      if (space.freeBytes < minFreeBytes) {
        return DatabaseCompactionStatus.belowThreshold;
      }
      final available = await _freeBytes();
      if (shouldPause()) return DatabaseCompactionStatus.paused;
      if (available < _copiesOfDatabase * space.fileBytes + _diskReserve) {
        return DatabaseCompactionStatus.insufficientSpace;
      }
      if (shouldPause()) return DatabaseCompactionStatus.paused;
      onRebuildStart?.call();
      try {
        await _rebuild(db);
      } catch (_) {
        // The rebuild is atomic: the database keeps its previous content and
        // the vacated pages stay available for a later attempt.
        return DatabaseCompactionStatus.failed;
      }
      _compacted[db] = true;
      return DatabaseCompactionStatus.compacted;
    } finally {
      _active[db] = null;
      done.complete();
    }
  }

  Future<({int fileBytes, int freeBytes})> readFreeSpace() async {
    final pageSize = await _scalar('PRAGMA page_size');
    final pageCount = await _scalar('PRAGMA page_count');
    final freePages = await _scalar('PRAGMA freelist_count');
    return (fileBytes: pageSize * pageCount, freeBytes: pageSize * freePages);
  }

  Future<int> _scalar(String pragma) async =>
      (await db.customSelect(pragma).getSingle()).read<int>(
        pragma.substring('PRAGMA '.length),
      );

  /// The stock rebuild: `VACUUM`, then hand the rewritten pages back to the
  /// main file so the log does not keep the whole database once more.
  static Future<void> rebuildFile(AppDatabase db) async {
    await db.customStatement('VACUUM');
    // Move the rebuilt pages from the log back into the main file.
    await db.customStatement('PRAGMA wal_checkpoint(TRUNCATE)');
  }
}
