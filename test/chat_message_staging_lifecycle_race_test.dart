import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> seed() => db.customStatement(
    '''
    INSERT INTO chat_sessions(session_id, character_id, session_index, messages_json, draft)
    VALUES('race','character',0,?,'draft')
    ''',
    [
      jsonEncode([
        {'id': 'old', 'role': 'user', 'content': 'old'},
      ]),
    ],
  );

  Future<void> stage() => db
      .into(db.chatMessageRows)
      .insert(
        ChatMessageRowsCompanion.insert(
          sessionId: 'race',
          storageGeneration: 1,
          positionKey: 1,
          messageId: 'old',
          role: 'user',
          messageJson: jsonEncode({
            'id': 'old',
            'role': 'user',
            'content': 'old',
          }),
        ),
      );

  test(
    'legacy send/edit invalidates unpublished staging, not the new source',
    () async {
      await seed();
      await stage();

      await db.customStatement(
        'UPDATE chat_sessions SET messages_json=? WHERE session_id=?',
        [
          jsonEncode([
            {'id': 'new', 'role': 'user', 'content': 'new'},
          ]),
          'race',
        ],
      );

      expect(await db.select(db.chatMessageRows).get(), isEmpty);
      expect(
        (await db.select(db.chatSessions).getSingle()).messagesJson,
        jsonEncode([
          {'id': 'new', 'role': 'user', 'content': 'new'},
        ]),
      );
    },
  );

  test('active publication preserves rows during source clearing', () async {
    await seed();
    await stage();
    await db
        .into(db.chatMessageStorageRows)
        .insert(
          ChatMessageStorageRowsCompanion.insert(
            sessionId: 'race',
            messageCount: const Value(1),
          ),
        );

    await db.customStatement(
      "UPDATE chat_sessions SET messages_json='[]' WHERE session_id='race'",
    );

    expect(await db.select(db.chatMessageRows).get(), hasLength(1));
    expect(await db.select(db.chatMessageStorageRows).get(), hasLength(1));
  });

  test(
    'session deletion removes both active state and staged/active rows',
    () async {
      await seed();
      await stage();
      await db
          .into(db.chatMessageStorageRows)
          .insert(
            ChatMessageStorageRowsCompanion.insert(
              sessionId: 'race',
              messageCount: const Value(1),
            ),
          );

      await (db.delete(
        db.chatSessions,
      )..where((row) => row.sessionId.equals('race'))).go();

      expect(await db.select(db.chatMessageRows).get(), isEmpty);
      expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
    },
  );

  test('staged rows reject mutation until published', () async {
    await seed();
    await stage();

    await expectLater(
      db.customStatement("UPDATE chat_message_rows SET message_json='{}'"),
      throwsA(anything),
    );
  });

  for (final mutation in ['send', 'edit', 'delete']) {
    test(
      '$mutation at migration batch boundary preserves durable history',
      () async {
        final original = List.generate(
          67,
          (i) => {
            'id': 'm$i',
            'role': i.isEven ? 'user' : 'assistant',
            'content': 'Message $i',
          },
        );
        await seed();
        await db.customStatement('UPDATE chat_sessions SET messages_json=?', [
          jsonEncode(original),
        ]);
        Future<void>? pending;
        final migration = ChatMessageMigrationRepo(db).migrate(
          'race',
          freeBytes: () async => 1 << 30,
          shouldPause: () => false,
          onProgress: (copied, _) {
            if (copied != 32 || pending != null) return;
            pending = switch (mutation) {
              'send' =>
                ChatRepo(db)
                    .appendUserMessageAndClearDraft(
                      sessionId: 'race',
                      message: const ChatMessage(
                        id: 'sent',
                        role: 'user',
                        content: 'sent',
                      ),
                      updatedAt: 50,
                    )
                    .then((_) {}),
              'edit' => db.customStatement(
                'UPDATE chat_sessions SET messages_json=?',
                [
                  jsonEncode([original.first]),
                ],
              ),
              _ => db.customStatement(
                "DELETE FROM chat_sessions WHERE session_id='race'",
              ),
            };
          },
        );
        if (mutation == 'send') {
          // Send prepares its legacy append on an isolate. Publication may win
          // first; either ordering must retain exactly one appended message.
          try {
            await migration;
          } on StateError {
            // Legacy append committed first, so source-currentness retired copy.
          }
        } else {
          await expectLater(migration, throwsStateError);
        }
        await pending;
        if (mutation != 'send' ||
            (await db.select(db.chatMessageStorageRows).get()).isEmpty) {
          expect(await db.select(db.chatMessageStorageRows).get(), isEmpty);
          expect(await db.select(db.chatMessageRows).get(), isEmpty);
        }
        if (mutation == 'delete') {
          expect(await db.select(db.chatSessions).get(), isEmpty);
        } else {
          final durable = await ChatMessageStorageRepo(
            db,
          ).loadRawMessagesBySessionId('race');
          expect(durable, hasLength(mutation == 'send' ? 68 : 1));
          if (mutation == 'send') expect((durable!.last as Map)['id'], 'sent');
        }
      },
    );
  }
}
