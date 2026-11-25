import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/database_compaction.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_migration.dart';

const _ampleSpace = 4 * 1024 * 1024 * 1024;

void main() {
  late Directory directory;
  late File file;
  late AppDatabase db;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('astoria-compaction-');
    file = File('${directory.path}/compaction.db');
    db = AppDatabase.forTesting(NativeDatabase(file));
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> fillDatabase() async {
    final blob = List.filled(8 * 1024, 7);
    await db.customStatement(
      'CREATE TABLE bulk (id INTEGER PRIMARY KEY, blob)',
    );
    await db.transaction(() async {
      for (var i = 0; i < 2000; i++) {
        await db.customStatement('INSERT INTO bulk (id, blob) VALUES (?, ?)', [
          i,
          blob,
        ]);
      }
    });
    // One kept row proves the content survives; the rest leaves free pages.
    await db.customStatement('DELETE FROM bulk WHERE id > 0');
  }

  Future<int> bulkRows() async =>
      (await db.customSelect('SELECT count(*) AS n FROM bulk').getSingle())
          .read<int>('n');

  Future<int> logBytes() async {
    final log = File('${file.path}-wal');
    return log.existsSync() ? log.lengthSync() : 0;
  }

  test('vacated pages below the default threshold stay in the file', () async {
    await fillDatabase();
    final compaction = DatabaseCompaction(
      db,
      freeBytes: () async => _ampleSpace,
    );
    final before = await compaction.readFreeSpace();
    expect(before.freeBytes, greaterThan(4 * 1024 * 1024));
    expect(
      await compaction.afterMigration(shouldPause: () => false),
      DatabaseCompactionStatus.belowThreshold,
    );
    expect(file.lengthSync(), before.fileBytes);
  });

  test(
    'rebuild shrinks the file, keeps data and runs once per connection',
    () async {
      await fillDatabase();
      final rebuilds = <AppDatabase>[];
      var announced = 0;
      final compaction = DatabaseCompaction(
        db,
        freeBytes: () async => _ampleSpace,
        minFreeBytes: 1024,
        rebuild: (target) async {
          rebuilds.add(target);
          await DatabaseCompaction.rebuildFile(target);
        },
      );
      Future<DatabaseCompactionStatus> run() => compaction.afterMigration(
        shouldPause: () => false,
        onRebuildStart: () => announced++,
      );
      final before = await compaction.readFreeSpace();
      expect(await run(), DatabaseCompactionStatus.compacted);
      expect(announced, 1);
      expect(rebuilds, [db]);
      final after = await compaction.readFreeSpace();
      expect(after.fileBytes, file.lengthSync());
      expect(file.lengthSync(), lessThan(before.fileBytes ~/ 4));
      expect(after.freeBytes, lessThan(64 * 1024));
      expect(await bulkRows(), 1);
      expect(await logBytes(), 0);
      expect(await run(), DatabaseCompactionStatus.alreadyCompacted);
      expect(announced, 1);
      expect(rebuilds, hasLength(1));
    },
  );

  test('a pause or low space never starts the rebuild', () async {
    await fillDatabase();
    var started = 0;
    var announced = 0;
    final compaction = DatabaseCompaction(
      db,
      freeBytes: () async => file.lengthSync(),
      minFreeBytes: 1024,
      rebuild: (_) async => started++,
    );
    Future<DatabaseCompactionStatus> run({bool pause = false}) =>
        compaction.afterMigration(
          shouldPause: () => pause,
          onRebuildStart: () => announced++,
        );
    expect(await run(pause: true), DatabaseCompactionStatus.paused);
    // One database size is not enough: the copy and the log need two.
    expect(await run(), DatabaseCompactionStatus.insufficientSpace);
    expect(started, 0);
    expect(announced, 0);
    expect((await compaction.readFreeSpace()).freeBytes, greaterThan(1024));
  });

  test('a failed rebuild leaves the database usable and retryable', () async {
    await fillDatabase();
    var attempts = 0;
    final compaction = DatabaseCompaction(
      db,
      freeBytes: () async => _ampleSpace,
      minFreeBytes: 1024,
      rebuild: (target) async {
        if (++attempts == 1) throw StateError('volume disconnected');
        await DatabaseCompaction.rebuildFile(target);
      },
    );
    expect(
      await compaction.afterMigration(shouldPause: () => false),
      DatabaseCompactionStatus.failed,
    );
    expect(await bulkRows(), 1);
    expect(file.lengthSync(), greaterThan(4 * 1024 * 1024));
    expect(
      await compaction.afterMigration(shouldPause: () => false),
      DatabaseCompactionStatus.compacted,
    );
    expect(attempts, 2);
    expect(await bulkRows(), 1);
  });

  test('concurrent callers wait and do not rebuild twice', () async {
    await fillDatabase();
    final release = Completer<void>();
    var started = 0;
    final compaction = DatabaseCompaction(
      db,
      freeBytes: () async => _ampleSpace,
      minFreeBytes: 1024,
      rebuild: (_) async {
        started++;
        await release.future;
      },
    );
    final first = compaction.afterMigration(shouldPause: () => false);
    final second = compaction.afterMigration(shouldPause: () => false);
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(started, 1);
    release.complete();
    expect(await first, DatabaseCompactionStatus.compacted);
    expect(await second, DatabaseCompactionStatus.alreadyCompacted);
    expect(started, 1);
  });
  test('the default runner follows the platform switch', () async {
    await fillDatabase();
    final container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    addTearDown(container.dispose);
    var announced = 0;
    final status = await container.read(chatOpenCompactionRunnerProvider)(
      () => false,
      () => announced++,
    );
    // The default threshold of 256 MB is far above this file, so an enabled
    // runner stops at the cheap check; a disabled one never reaches it.
    expect(announced, 0);
    expect(
      status,
      chatOpenCompactionEnabled
          ? DatabaseCompactionStatus.belowThreshold
          : DatabaseCompactionStatus.disabled,
    );
  });
}
