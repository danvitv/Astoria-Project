import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_sql.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';

final messages = List.generate(
  67,
  (i) => <String, Object?>{
    'id': i.isEven ? '' : 'duplicate',
    'role': i.isEven ? 'user' : 'assistant',
    'content': 'Message $i 🐈',
    'extension': {'opaque': i},
  },
);

Future<void> seed(AppDatabase db) => db.customStatement(
  '''
  INSERT INTO chat_sessions(session_id, character_id, session_index, messages_json, draft)
  VALUES('chat','character',0,?,'draft')
  ''',
  [jsonEncode(messages)],
);

Future<void> migrate(
  AppDatabase db, {
  bool Function()? pause,
  void Function(int, int)? progress,
  int bytes = 1 << 30,
}) => ChatMessageMigrationRepo(db).migrate(
  'chat',
  freeBytes: () async => bytes,
  shouldPause: pause ?? () => false,
  onProgress: progress ?? (_, _) {},
);

void main() {
  test(
    'opening migrates only the requested session and resumes its staging',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      await db.customStatement(
        "INSERT INTO chat_sessions(session_id, character_id, session_index, messages_json) VALUES ('candidate','character',1,?), ('empty','character',2,'[]'), ('paused','character',3,?)",
        [jsonEncode(messages), jsonEncode(messages)],
      );
      final repo = ChatMessageMigrationRepo(db);
      var pause = false;
      await repo.migrate(
        'paused',
        freeBytes: () async => 1 << 30,
        shouldPause: () => pause,
        onProgress: (copied, _) => pause = copied > 0,
      );
      final stagedBefore = (await db.select(db.chatMessageRows).get()).length;
      expect(stagedBefore, greaterThan(0));
      await repo.migrateOnOpen(
        'paused',
        shouldPause: () => false,
        freeBytes: () async => 1 << 30,
      );
      expect(await repo.status('candidate'), ChatMessageMigrationStatus.legacy);
      expect(await repo.status('chat'), ChatMessageMigrationStatus.legacy);
      expect(await repo.status('empty'), ChatMessageMigrationStatus.legacy);
      expect(await repo.status('paused'), ChatMessageMigrationStatus.rows);
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('paused'),
        messages,
      );
    },
  );

  test('insufficient space leaves the chat legacy until next open', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seed(db);
    final repo = ChatMessageMigrationRepo(db);
    await repo.migrateOnOpen(
      'chat',
      shouldPause: () => false,
      freeBytes: () async => 0,
    );
    expect(await repo.status('chat'), ChatMessageMigrationStatus.legacy);
    await repo.migrateOnOpen(
      'chat',
      shouldPause: () => false,
      freeBytes: () async => 1 << 30,
    );
    expect(await repo.status('chat'), ChatMessageMigrationStatus.rows);
  });

  test('automatic retries once if source changes during admission', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seed(db);
    var changed = false;
    final repo = ChatMessageMigrationRepo(db);
    await repo.migrateOnOpen(
      'chat',
      shouldPause: () => false,
      freeBytes: () async {
        if (!changed) {
          changed = true;
          await db.customStatement(
            'UPDATE chat_sessions SET messages_json=? WHERE session_id=?',
            [jsonEncode(messages), 'chat'],
          );
        }
        return 1 << 30;
      },
    );
    expect(await repo.status('chat'), ChatMessageMigrationStatus.rows);
    expect(
      await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
      messages,
    );
  });

  test('automatic stop during admission leaves original history', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seed(db);
    final repo = ChatMessageMigrationRepo(db);
    var pause = false;
    await repo.migrateOnOpen(
      'chat',
      shouldPause: () => pause,
      freeBytes: () async {
        pause = true;
        return 1 << 30;
      },
    );
    expect(await repo.status('chat'), ChatMessageMigrationStatus.legacy);
    expect(
      await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
      messages,
    );
  });

  test(
    'new chat waits for previous migration; a closed waiter never starts',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      await db.customStatement(
        "INSERT INTO chat_sessions(session_id, character_id, session_index, messages_json) VALUES ('next','character',1,?), ('skipped','character',2,?)",
        [jsonEncode(messages), jsonEncode(messages)],
      );
      final repo = ChatMessageMigrationRepo(db);
      final probing = Completer<void>();
      final available = Completer<int>();
      var pauseFirst = false;
      final automatic = repo.migrateOnOpen(
        'chat',
        shouldPause: () => pauseFirst,
        freeBytes: () {
          probing.complete();
          return available.future;
        },
      );
      await probing.future;
      pauseFirst = true;
      var pauseSkipped = false;
      final skipped = repo.migrateOnOpen(
        'skipped',
        shouldPause: () => pauseSkipped,
        freeBytes: () async => throw StateError('closed chat must not start'),
      );
      pauseSkipped = true;
      final next = repo.migrateOnOpen(
        'next',
        shouldPause: () => false,
        freeBytes: () async => 1 << 30,
      );
      expect(await repo.status('next'), ChatMessageMigrationStatus.legacy);
      available.complete(1 << 30);
      await automatic;
      await skipped;
      await next;
      expect(await repo.status('chat'), ChatMessageMigrationStatus.legacy);
      expect(await repo.status('skipped'), ChatMessageMigrationStatus.legacy);
      expect(await repo.status('next'), ChatMessageMigrationStatus.rows);
    },
  );

  test('automatic never stages a message larger than one batch', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seed(db);
    await db.customStatement('UPDATE chat_sessions SET messages_json=?', [
      jsonEncode([
        messages.first,
        {...messages.last, 'content': 'x' * (2 << 20)},
      ]),
    ]);
    final repo = ChatMessageMigrationRepo(db);
    await repo.migrateOnOpen(
      'chat',
      shouldPause: () => false,
      freeBytes: () async => 1 << 30,
    );
    expect(await repo.status('chat'), ChatMessageMigrationStatus.legacy);
    expect(await db.select(db.chatMessageRows).get(), isEmpty);
  });

  test('malformed decoder fields are reported as a format exception', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seed(db);
    await db.customStatement("UPDATE chat_sessions SET messages_json='[{}]'");
    final repo = ChatMessageMigrationRepo(db);
    await expectLater(
      repo.migrateOnOpen(
        'chat',
        shouldPause: () => false,
        freeBytes: () async => 1 << 30,
      ),
      throwsFormatException,
    );
    expect(await repo.status('chat'), ChatMessageMigrationStatus.legacy);
  });

  test('v145 database gains working staging triggers on upgrade', () async {
    final root = Directory(
      Platform.environment['OPENCODE_TEST_SCRATCH'] ??
          Directory.systemTemp.path,
    );
    final dir = await root.createTemp('chat-migration-');
    final file = File('${dir.path}/chat.db');
    var db = AppDatabase.forTesting(NativeDatabase(file));
    try {
      await seed(db);
      // Reproduce a database last opened by the v145 draft: tables exist,
      // staging triggers do not.
      await db.customStatement(
        'DROP TRIGGER chat_message_staging_source_update',
      );
      await db.customStatement('DROP TRIGGER chat_message_staging_no_update');
      await db.customStatement('PRAGMA user_version=145');
      await db.close();
      db = AppDatabase.forTesting(NativeDatabase(file));
      final version = await db.customSelect('PRAGMA user_version').getSingle();
      expect(version.read<int>('user_version'), 148);
      await db
          .into(db.chatMessageRows)
          .insert(
            ChatMessageRowsCompanion.insert(
              sessionId: 'chat',
              storageGeneration: 1,
              positionKey: 1024,
              messageId: '',
              role: 'user',
              messageJson: jsonEncode(messages.first),
            ),
          );
      await expectLater(
        db.customStatement("UPDATE chat_message_rows SET message_json='{}'"),
        throwsA(anything),
      );
      await db.customStatement(
        "UPDATE chat_sessions SET messages_json='[]' WHERE session_id='chat'",
      );
      expect(await db.select(db.chatMessageRows).get(), isEmpty);
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
    } finally {
      await db.close();
      await dir.delete(recursive: true);
    }
  });

  test(
    'SQLite disk-full during copying leaves legacy source canonical',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      final source = jsonEncode([
        for (final message in messages)
          {...message, 'content': List.filled(8192, 'x').join()},
      ]);
      await db.customStatement('UPDATE chat_sessions SET messages_json=?', [
        source,
      ]);
      final pages = (await db.customSelect('PRAGMA page_count').getSingle())
          .read<int>('page_count');
      await db.customStatement('PRAGMA max_page_count=$pages');
      await expectLater(
        migrate(db),
        throwsA(
          predicate<Object>(
            (error) => error.toString().contains('database or disk is full'),
          ),
        ),
      );
      expect(
        (await db.select(db.chatSessions).getSingle()).messagesJson,
        source,
      );
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
      await db.customStatement('PRAGMA max_page_count=1073741823');
      await migrate(db);
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
        jsonDecode(source),
      );
    },
  );

  test(
    'publication failure rolls back state and blob clearing, then resumes',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      await db.customStatement('''
      CREATE TRIGGER fail_publish BEFORE INSERT ON chat_message_storage_rows
      BEGIN SELECT RAISE(ABORT, 'injected publication failure'); END
    ''');
      await expectLater(migrate(db), throwsA(anything));
      expect(
        await ChatMessageMigrationRepo(db).status('chat'),
        ChatMessageMigrationStatus.paused,
      );
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
        messages,
      );
      await db.customStatement('DROP TRIGGER fail_publish');
      await migrate(db);
      expect(
        await ChatMessageMigrationRepo(db).status('chat'),
        ChatMessageMigrationStatus.rows,
      );
    },
  );

  test(
    'real-valued legacy timestamp is rejected before staging or publication',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      final source = jsonEncode([
        {...messages.first, 'timestamp': 1700000000000.0},
      ]);
      await db.customStatement('UPDATE chat_sessions SET messages_json=?', [
        source,
      ]);
      await expectLater(migrate(db), throwsFormatException);
      expect(
        (await db.select(db.chatSessions).getSingle()).messagesJson,
        source,
      );
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
      expect(await db.select(db.chatMessageRows).get(), isEmpty);
    },
  );

  test(
    'integer and absent timestamps satisfy SQL readers after publication',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      final source = [
        {...messages.first, 'timestamp': 1700000000000},
        {...messages.last, 'timestamp': null},
        messages[1],
      ];
      await db.customStatement('UPDATE chat_sessions SET messages_json=?', [
        jsonEncode(source),
      ]);
      await migrate(db);
      final result = await db.customSelect('''
      WITH ${ChatMessageStorageSql.targetPayloadCte("'chat'")}
      SELECT integrity_ok, messages_json FROM chat_message_payloads
    ''').getSingle();
      expect(result.read<int>('integrity_ok'), 1);
      expect(jsonDecode(result.read<String>('messages_json')), source);
    },
  );

  test(
    'resume credits verified staging; discard never deletes active history',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      final sourceBytes = utf8.encode(jsonEncode(messages)).length;
      // This is below the fresh-copy budget, but sufficient with 64/67 staged.
      final reducedBudget = 64 * 1024 * 1024 + sourceBytes * 2;
      await expectLater(migrate(db, bytes: reducedBudget), throwsStateError);
      var pause = false;
      await migrate(
        db,
        pause: () => pause,
        progress: (copied, _) => pause = copied >= 64,
      );
      await migrate(db, bytes: reducedBudget);
      final repo = ChatMessageMigrationRepo(db);
      await repo.discard('chat');
      expect(await repo.status('chat'), ChatMessageMigrationStatus.rows);
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
        messages,
      );
    },
  );

  test('discard paused copy keeps source and permits a fresh start', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seed(db);
    var pause = false;
    await migrate(
      db,
      pause: () => pause,
      progress: (copied, _) => pause = copied > 0,
    );
    await ChatMessageMigrationRepo(db).discard('chat');
    expect(await db.select(db.chatMessageRows).get(), isEmpty);
    expect(
      await ChatMessageMigrationRepo(db).status('chat'),
      ChatMessageMigrationStatus.legacy,
    );
    expect(
      await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
      messages,
    );
    await migrate(db);
  });

  test(
    'unverified staged suffix is not credited toward resume budget',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      var pause = false;
      await migrate(
        db,
        pause: () => pause,
        progress: (copied, _) => pause = copied >= 64,
      );
      // Missing prefix makes the remainder ineligible for space credit.
      await db.customStatement(
        'DELETE FROM chat_message_rows WHERE position_key=1024',
      );
      final sourceBytes = utf8.encode(jsonEncode(messages)).length;
      await expectLater(
        migrate(db, bytes: 64 * 1024 * 1024 + sourceBytes * 2),
        throwsStateError,
      );
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
        messages,
      );
    },
  );

  test(
    'pause persists across reopen and only exact verified rows publish',
    () async {
      final root = Directory(
        Platform.environment['OPENCODE_TEST_SCRATCH'] ??
            Directory.systemTemp.path,
      );
      final dir = await root.createTemp('chat-migration-');
      final file = File('${dir.path}/chat.db');
      var db = AppDatabase.forTesting(NativeDatabase(file));
      try {
        await seed(db);
        var pause = false;
        await migrate(
          db,
          pause: () => pause,
          progress: (copied, _) => pause = copied > 0,
        );
        expect(
          await ChatMessageMigrationRepo(db).status('chat'),
          ChatMessageMigrationStatus.paused,
        );
        final staged = await db.select(db.chatMessageRows).get();
        expect(staged.length, 32);
        expect(
          await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
          messages,
        );
        await db.close();
        db = AppDatabase.forTesting(NativeDatabase(file));
        await migrate(db);
        expect(
          await ChatMessageMigrationRepo(db).status('chat'),
          ChatMessageMigrationStatus.rows,
        );
        final parent = await db.select(db.chatSessions).getSingle();
        expect(parent.messagesJson, '[]');
        expect(parent.draft, 'draft');
        expect(
          await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
          messages,
        );
        final rows = await db.select(db.chatMessageRows).get();
        expect(
          rows.map((row) => row.rowId),
          containsAll(staged.map((row) => row.rowId)),
        );
        await migrate(db); // idempotent
        final sent = await ChatRepo(db).appendUserMessageAndClearDraft(
          sessionId: 'chat',
          message: const ChatMessage(id: 'new', role: 'user', content: 'next'),
          updatedAt: 50,
        );
        expect(sent!.messages.length, messages.length + 1);
      } finally {
        await db.close();
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'low space and malformed source leave canonical history unchanged',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      await expectLater(migrate(db, bytes: 0), throwsStateError);
      expect(await db.select(db.chatMessageRows).get(), isEmpty);
      await db.customStatement("UPDATE chat_sessions SET messages_json='[{}]'");
      await expectLater(migrate(db), throwsFormatException);
      expect(
        (await db.select(db.chatSessions).getSingle()).messagesJson,
        '[{}]',
      );
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
    },
  );

  test(
    'legacy edit at a batch boundary discards stale staging and wins',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await seed(db);
      final edited = [messages.last];
      Future<void>? edit;
      await expectLater(
        migrate(
          db,
          progress: (copied, _) {
            if (copied == 32) {
              edit = db.customStatement(
                'UPDATE chat_sessions SET messages_json=?',
                [jsonEncode(edited)],
              );
            }
          },
        ),
        throwsStateError,
      );
      await edit;
      expect(await db.select(db.chatMessageRows).get(), isEmpty);
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
        edited,
      );
      await migrate(db);
      expect(
        await ChatMessageStorageRepo(db).loadRawMessagesBySessionId('chat'),
        edited,
      );
    },
  );
}
