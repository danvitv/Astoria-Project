import 'dart:convert';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/backup_export_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_sql.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';

final class _TranscriptReadProbe extends QueryInterceptor {
  int count = 0;
  final selects = <String>[];
  final parents = <String>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) {
    if (RegExp(
      r'\bFROM\s+"?chat_message_rows\b',
      caseSensitive: false,
    ).hasMatch(statement)) {
      count++;
      selects.add(statement);
    }
    if (RegExp(
      r'\bFROM\s+"?chat_sessions\b',
      caseSensitive: false,
    ).hasMatch(statement)) {
      parents.add(statement);
    }
    return executor.runSelect(statement, args);
  }
}

void main() {
  late AppDatabase db;
  late ChatRepo chats;
  late _TranscriptReadProbe probe;

  setUp(() {
    probe = _TranscriptReadProbe();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(probe));
    chats = ChatRepo(db);
  });

  tearDown(() async => db.close());

  test(
    'bounded reads keep transcript order and reject a same-count edit',
    () async {
      final session = _session().copyWith(
        messages: [
          for (var i = 0; i < 8; i++)
            ChatMessage(id: 'm$i', role: 'user', content: '$i'),
        ],
      );
      await chats.insertIfAbsent(session);
      final storage = ChatMessageStorageRepo(db);
      final state = (await storage.stateFor(session.id))!;
      await db
          .into(db.chatMessageRows)
          .insert(
            ChatMessageRowsCompanion.insert(
              sessionId: session.id,
              storageGeneration: state.activeGeneration + 1,
              positionKey: 1024,
              messageId: 'm1',
              role: 'user',
              messageJson: '{}',
            ),
          );
      final tail = (await storage.readPageBefore(state, limit: 2))!;
      Iterable<String> ids(List<StoredChatMessage>? entries) =>
          entries!.map((e) => e.message.id);
      expect(ids(tail), ['m6', 'm7']);
      expect(
        ids(
          await storage.readPageBefore(
            state,
            position: tail.first.row.positionKey,
            limit: 2,
          ),
        ),
        ['m4', 'm5'],
      );
      final exact = (await storage.readByIds(state, {'m6', 'absent', 'm1'}))!;
      expect(ids(exact), ['m1', 'm6']);
      expect(
        ids(
          await storage.readPageAfter(
            state,
            position: exact.first.row.positionKey,
            limit: 2,
          ),
        ),
        ['m2', 'm3'],
      );
      await chats.mutateMessage(
        sessionId: session.id,
        messageId: 'm1',
        updatedAt: 42,
        mutate: (message) => message.copyWith(content: 'edited'),
      );
      final current = (await storage.stateFor(session.id))!;
      expect(current.messageCount, state.messageCount);
      expect(await storage.readPageBefore(state, limit: 1), isNull);
      expect(await storage.readByIds(state, {'m1'}), isNull);
      expect(
        (await storage.readByIds(current, {'m1'}))!.single.message.content,
        'edited',
      );
    },
  );

  test('insertIfAbsent creates an exact row-backed session', () async {
    final session = _session();

    expect(await chats.insertIfAbsent(session), isTrue);
    expect(await chats.insertIfAbsent(session), isFalse);

    final parent = await (db.select(
      db.chatSessions,
    )..where((table) => table.sessionId.equals(session.id))).getSingle();
    final state = await (db.select(
      db.chatMessageStorageRows,
    )..where((table) => table.sessionId.equals(session.id))).getSingle();
    final rows =
        await (db.select(db.chatMessageRows)
              ..where((table) => table.sessionId.equals(session.id))
              ..orderBy([(table) => OrderingTerm.asc(table.positionKey)]))
            .get();

    expect(parent.messagesJson, '[]');
    expect(state.messageCount, session.messages.length);
    expect(rows.map((row) => row.messageId), ['', '']);
    expect(rows.map((row) => row.positionKey), [1024, 2048]);
    expect(
      jsonEncode((await chats.getById(session.id))?.toJson()),
      jsonEncode(session.toJson()),
    );
  });

  test(
    'proven Send reads only the indexed tail position and fresh metadata',
    () async {
      final session = _session().copyWith(
        messages: [
          for (var i = 0; i < 256; i++)
            ChatMessage(id: 'm$i', role: 'user', content: 'Message $i'),
        ],
      );
      await chats.insertIfAbsent(session);
      final base = (await chats.readSessionSelection(
        (hydrate) => hydrate(session.id),
      ))!;
      final fromComposer = base.copyWith(draft: 'local snapshot');
      await (db.update(
        db.chatSessions,
      )..where((t) => t.sessionId.equals(session.id))).write(
        const ChatSessionsCompanion(
          draft: Value('newer draft'),
          sessionVarsJson: Value('{"preserved":"newer"}'),
        ),
      );
      probe.selects.clear();
      probe.parents.clear();
      const outgoing = ChatMessage(
        id: 'outgoing',
        role: 'user',
        content: 'Sent',
      );
      final appended = (await chats.appendUserMessageAndClearDraft(
        sessionId: session.id,
        message: outgoing,
        updatedAt: 10,
        baseSession: fromComposer,
      ))!;

      expect(probe.selects, hasLength(1));
      expect(probe.selects.single.toLowerCase(), contains('position_key'));
      expect(
        probe.selects.single.toLowerCase(),
        isNot(contains('message_json')),
      );
      expect(probe.selects.single.toLowerCase(), contains('limit'));
      expect(probe.parents, hasLength(1));
      expect(
        probe.parents.single.toLowerCase(),
        isNot(contains('messages_json')),
      );
      expect(probe.parents.single, isNot(contains('*')));
      expect(appended.messages, [...base.messages, outgoing]);
      expect(appended.sessionVars['preserved'], 'newer');
      expect(appended.draft, '');
      expect(appended, await chats.getById(session.id));
    },
  );

  test(
    'proof rejects an older prefix even when row storage state is unchanged',
    () async {
      final session = _session().copyWith(
        messages: const [
          ChatMessage(id: 'older', role: 'user', content: 'old'),
          ChatMessage(id: 'tail', role: 'user', content: 'tail'),
        ],
      );
      await chats.insertIfAbsent(session);
      final storage = ChatMessageStorageRepo(db);
      final base = (await chats.getById(session.id))!;
      final state = await storage.stateFor(session.id);
      final edited = base.messages.first.copyWith(content: 'newer');
      await (db.update(db.chatMessageRows)..where(
            (t) =>
                t.sessionId.equals(session.id) & t.messageId.equals(edited.id),
          ))
          .write(
            ChatMessageRowsCompanion(
              messageJson: Value(jsonEncode(edited.toJson())),
            ),
          );
      expect(await storage.stateFor(session.id), state);
      final staleCommit = await chats.commitGenerationResult(
        baseSession: base,
        generatedSession: base.copyWith(
          messages: [
            ...base.messages,
            const ChatMessage(id: 'stale', role: 'assistant', content: 'stale'),
          ],
        ),
        regenTargetId: null,
      );
      expect(staleCommit, isNull);
      final appended = (await chats.appendUserMessageAndClearDraft(
        sessionId: session.id,
        message: const ChatMessage(id: 'sent', role: 'user', content: 'sent'),
        updatedAt: 10,
        baseSession: base,
      ))!;
      expect(appended.messages.first, edited);
      expect(appended, await chats.getById(session.id));
    },
  );

  test(
    'row-backed append edit and suffix delete retain unaffected rows',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);
      final before = await _rows(db, session.id);

      probe.count = 0;
      final appended = await chats.appendUserMessageAndClearDraft(
        sessionId: session.id,
        message: const ChatMessage(id: 'tail', role: 'user', content: 'tail'),
        updatedAt: 10,
      );
      expect(probe.count, 1, reason: 'no full readback after user append');
      expect(appended?.messages.length, 3);
      final appendState = ChatRepo.appendedStorageFor(db, appended!);
      expect(
        appendState,
        await ChatMessageStorageRepo(db).stateFor(session.id),
      );
      expect(
        ChatRepo.appendedStorageFor(db, appended.copyWith(draft: 'new')),
        isNull,
      );
      final afterAppend = await _rows(db, session.id);
      expect(
        afterAppend.take(2).map((row) => row.rowId),
        before.map((row) => row.rowId),
      );

      final edited = await chats.mutateMessage(
        sessionId: session.id,
        messageId: 'tail',
        updatedAt: 11,
        mutate: (message) => message.copyWith(content: 'edited'),
      );
      expect(edited?.messages.last.content, 'edited');
      expect(
        await ChatMessageStorageRepo(db).readByIds(appendState!, {'tail'}),
        isNull,
      );
      final afterEdit = await _rows(db, session.id);
      expect(
        afterEdit.map((row) => row.rowId),
        afterAppend.map((row) => row.rowId),
      );

      final shortened = await chats.mutateMessages(
        sessionId: session.id,
        updatedAt: 12,
        mutate: (messages) => messages.sublist(0, 2),
      );
      expect(shortened?.messages.length, 2);
      final afterDelete = await _rows(db, session.id);
      expect(
        afterDelete.map((row) => row.rowId),
        before.map((row) => row.rowId),
      );
      expect(
        (await (db.select(db.chatSessions)
                  ..where((table) => table.sessionId.equals(session.id)))
                .getSingle())
            .messagesJson,
        '[]',
      );
    },
  );

  for (final rowBacked in [true, false]) {
    test(
      'generation returns post-reconciliation metadata (rows=$rowBacked)',
      () async {
        final session = _session();
        if (rowBacked) {
          await chats.insertIfAbsent(session);
        } else {
          await chats.put(session);
        }
        final base = (await chats.getById(session.id))!;
        const reply = ChatMessage(
          id: 'reply',
          role: 'assistant',
          content: 'reply',
        );
        final committed = await chats.commitGenerationResult(
          baseSession: base,
          generatedSession: base.copyWith(messages: [...base.messages, reply]),
          regenTargetId: null,
          beforeWrite: (before, after) async {
            await (db.update(db.chatSessions)
                  ..where((row) => row.sessionId.equals(session.id)))
                .write(const ChatSessionsCompanion(sessionIndex: Value(88)));
          },
        );
        expect(committed?.messages.last, reply);
        expect(committed?.sessionIndex, 88);
        final durable = (await chats.getById(session.id))!;
        expect(durable.sessionIndex, 88);
        expect(durable.messages.last, reply);
      },
    );
  }

  test(
    'metadata-only clock change before generation commit preserves reply',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);
      final base = (await chats.getById(session.id))!;
      await (db.update(db.chatSessions)
            ..where((row) => row.sessionId.equals(session.id)))
          .write(const ChatSessionsCompanion(sessionIndex: Value(96)));
      const reply = ChatMessage(
        id: 'reply',
        role: 'assistant',
        content: 'reply',
      );
      final committed = await chats.commitGenerationResult(
        baseSession: base,
        generatedSession: base.copyWith(messages: [...base.messages, reply]),
        regenTargetId: null,
      );
      expect(committed?.sessionIndex, 96);
      expect(committed?.messages.last, reply);
    },
  );

  test(
    'generation commit appends through the row backend atomically',
    () async {
      await chats.insertIfAbsent(_session());
      final base = (await chats.getById('session'))!;
      final assistant = const ChatMessage(
        id: 'generated',
        role: 'assistant',
        content: 'generated',
        timestamp: 3000,
      );

      probe.count = 0;
      probe.selects.clear();
      final committed = await chats.commitGenerationResult(
        baseSession: base,
        generatedSession: base.copyWith(
          messages: [...base.messages, assistant],
        ),
        regenTargetId: null,
      );

      expect(probe.count, 1);
      expect(probe.selects.single.toLowerCase(), contains('position_key'));
      expect(probe.selects.single.toLowerCase(), isNot(contains('raw_json')));
      expect(committed?.messages.last, assistant);
      expect((await _rows(db, 'session')).map((row) => row.messageId), [
        '',
        '',
        'generated',
      ]);
      expect(
        (await (db.select(
              db.chatSessions,
            )..where((table) => table.sessionId.equals('session'))).getSingle())
            .messagesJson,
        '[]',
      );
    },
  );

  test('fresh regen reads only the first active row key', () async {
    const target = ChatMessage(
      id: 'reply',
      role: 'assistant',
      content: 'first reply',
      isHidden: true,
      imageHidden: true,
    );
    final duplicate = target.copyWith(content: 'later reply');
    final session = _session().copyWith(
      messages: [
        _session().messages.first,
        target,
        for (var i = 0; i < 256; i++)
          ChatMessage(id: 'm$i', role: 'user', content: 'Message $i'),
        duplicate,
      ],
    );
    await chats.insertIfAbsent(session);
    final storage = ChatMessageStorageRepo(db);
    final state = (await storage.stateFor(session.id))!;
    await db
        .into(db.chatMessageRows)
        .insert(
          ChatMessageRowsCompanion.insert(
            sessionId: session.id,
            storageGeneration: state.activeGeneration + 1,
            positionKey: 1,
            messageId: target.id,
            role: target.role,
            messageJson: '{}',
          ),
        );
    final base = (await chats.getById(session.id))!;
    final originalRows = await _rows(db, session.id);
    await (db.update(db.chatSessions)
          ..where((row) => row.sessionId.equals(session.id)))
        .write(const ChatSessionsCompanion(draft: Value('fresh draft')));
    final replacement = target.copyWith(
      content: 'variation',
      swipes: [target.content, 'variation'],
      swipeId: 1,
      isHidden: false,
      imageHidden: false,
    );
    final expected = [...base.messages];
    expected[1] = replacement.copyWith(isHidden: true, imageHidden: true);
    probe.selects.clear();
    probe.parents.clear();
    final committed = await chats.commitGenerationResult(
      baseSession: base,
      generatedSession: base.copyWith(
        updatedAt: 10,
        messages: [replacement, duplicate],
      ),
      regenTargetId: target.id,
      beforeWrite: (before, after) async {
        expect(before.messages, base.messages);
        expect(before.draft, 'fresh draft');
        expect(after.messages, expected);
      },
    );

    expect(probe.selects, hasLength(1));
    final sql = probe.selects.single.toLowerCase();
    expect(sql, contains('select row_id'));
    expect(sql, contains('storage_generation = ?'));
    expect(sql, contains('order by position_key asc limit 1'));
    expect(sql, isNot(contains('message_json')));
    expect(probe.parents, hasLength(2));
    expect(
      probe.parents.every(
        (sql) => !sql.contains('messages_json') && !sql.contains('*'),
      ),
      isTrue,
    );
    expect(committed?.draft, 'fresh draft');
    expect(committed?.messages, expected);
    expect(await chats.isCurrentRowBackedTranscript(committed!), isTrue);
    expect(committed, await chats.getById(session.id));
    expect(
      await storage.stateFor(session.id),
      state.copyWith(revision: state.revision + 1),
    );
    final rows = await _rows(db, session.id);
    final changedIndex = originalRows.indexWhere(
      (row) =>
          row.storageGeneration == state.activeGeneration &&
          row.messageId == target.id,
    );
    expect(rows, [
      for (var i = 0; i < originalRows.length; i++)
        if (i == changedIndex)
          originalRows[i].copyWith(
            messageJson: jsonEncode(expected[1].toJson()),
            updatedAt: 10,
          )
        else
          originalRows[i],
    ]);
  });

  for (final changeAnchor in [false, true]) {
    test(
      'stale regen reloads latest rows (anchor changed=$changeAnchor)',
      () async {
        final session = _session();
        await chats.insertIfAbsent(session);
        final base = (await chats.getById(session.id))!;
        final storage = ChatMessageStorageRepo(db);
        final state = (await storage.stateFor(session.id))!;
        final rows = await _rows(db, session.id);
        final first = base.messages.first;
        final latestFirst = first.copyWith(
          content: changeAnchor ? 'different anchor' : first.content,
          isHidden: true,
          imageHidden: true,
        );
        final latestSecond = base.messages.last.copyWith(
          reasoning: 'latest reasoning',
        );
        // Simulate writes seen by the source clock but not the storage revision.
        for (final (row, message) in [
          (rows.first, latestFirst),
          (rows.last, latestSecond),
        ]) {
          await (db.update(
            db.chatMessageRows,
          )..where((t) => t.rowId.equals(row.rowId))).write(
            ChatMessageRowsCompanion(
              messageJson: Value(jsonEncode(message.toJson())),
            ),
          );
        }
        expect(await storage.stateFor(session.id), state);
        probe.selects.clear();
        final replacement = first.copyWith(content: 'variation');
        var beforeWriteCalled = false;
        final committed = await chats.commitGenerationResult(
          baseSession: base,
          generatedSession: base.copyWith(
            messages: [replacement, base.messages.last],
          ),
          regenTargetId: first.id,
          beforeWrite: (before, after) async {
            beforeWriteCalled = true;
            expect(
              jsonEncode(before.messages),
              jsonEncode([latestFirst, latestSecond]),
            );
          },
        );
        expect(probe.selects, hasLength(1));
        expect(probe.selects.single.toLowerCase(), isNot(contains('limit')));
        expect(beforeWriteCalled, !changeAnchor);
        if (changeAnchor) {
          expect(committed, isNull);
          expect(
            jsonEncode((await chats.getById(session.id))?.messages),
            jsonEncode([latestFirst, latestSecond]),
          );
        } else {
          expect(
            jsonEncode(committed?.messages),
            jsonEncode([
              replacement.copyWith(isHidden: true, imageHidden: true),
              latestSecond,
            ]),
          );
          expect(
            jsonEncode(committed),
            jsonEncode(await chats.getById(session.id)),
          );
        }
      },
    );
  }

  for (final proven in [true, false]) {
    test(
      'regen rolls back a transcript change in beforeWrite (proven: $proven)',
      () async {
        final session = _session();
        await chats.insertIfAbsent(session);
        final base = (await chats.getById(session.id))!;
        final rows = await _rows(db, session.id);
        final replacement = base.messages.first.copyWith(content: 'variation');
        probe.selects.clear();
        final committed = await chats.commitGenerationResult(
          baseSession: proven
              ? base
              : base.copyWith(messages: [...base.messages]),
          generatedSession: base.copyWith(
            messages: [replacement, base.messages.last],
          ),
          regenTargetId: replacement.id,
          beforeWrite: (_, _) async {
            await (db.update(db.chatSessions)
                  ..where((row) => row.sessionId.equals(session.id)))
                .write(const ChatSessionsCompanion(sessionIndex: Value(88)));
            await (db.update(
              db.chatMessageRows,
            )..where((row) => row.rowId.equals(rows.last.rowId))).write(
              ChatMessageRowsCompanion(
                messageJson: Value(
                  jsonEncode(
                    base.messages.last
                        .copyWith(content: 'concurrent side effect')
                        .toJson(),
                  ),
                ),
              ),
            );
          },
        );

        expect(committed, isNull);
        expect(probe.selects, hasLength(proven ? 1 : 2));
        for (final sql in probe.selects) {
          expect(sql.toLowerCase(), isNot(contains('limit')));
        }
        expect(await _rows(db, session.id), rows);
        expect(jsonEncode(await chats.getById(session.id)), jsonEncode(base));
        expect(await chats.isCurrentRowBackedTranscript(base), isTrue);
      },
    );
  }

  test(
    'unproven regen writes to an identical row reinserted by beforeWrite',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);
      final base = (await chats.getById(session.id))!;
      final rows = await _rows(db, session.id);
      final old = rows.first;
      final newId = rows.last.rowId + 100;
      final replacement = base.messages.first.copyWith(
        content: 'new variation',
      );
      final committed = await chats.commitGenerationResult(
        baseSession: base.copyWith(messages: [...base.messages]),
        generatedSession: base.copyWith(
          messages: [replacement, base.messages.last],
        ),
        regenTargetId: replacement.id,
        beforeWrite: (_, _) async {
          await (db.delete(
            db.chatMessageRows,
          )..where((row) => row.rowId.equals(old.rowId))).go();
          await db.into(db.chatMessageRows).insert(old.copyWith(rowId: newId));
        },
      );
      expect(committed?.messages.first.content, replacement.content);
      expect(await chats.isCurrentRowBackedTranscript(committed!), isTrue);
      expect(
        jsonEncode(await chats.getById(session.id)),
        jsonEncode(committed),
      );
      final persisted = await _rows(db, session.id);
      expect(persisted.first.rowId, newId);
      expect(persisted.last, rows.last);
    },
  );

  test(
    'an old Send cannot append to a recreated session with the same id',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);
      final old = (await chats.getById(session.id))!;
      await chats.delete(session.id);
      await chats.insertIfAbsent(session);
      expect(
        await chats.appendUserMessageAndClearDraft(
          sessionId: session.id,
          message: const ChatMessage(
            id: 'retired',
            role: 'user',
            content: 'old',
          ),
          updatedAt: 10,
          baseSession: old,
        ),
        isNull,
      );
      expect(
        jsonEncode((await chats.getById(session.id))?.messages),
        jsonEncode(old.messages),
      );
    },
  );

  test('metadata and draft count guards are backend neutral', () async {
    final rowSession = _session(id: 'row');
    final legacySession = _session(id: 'legacy');
    await chats.insertIfAbsent(rowSession);
    await chats.put(legacySession);

    final metadata = await chats.getAllSessionMetadata();
    for (final item in metadata) {
      expect(item.messageCount, 2);
      expect(item.lastMessageContent, 'second');
      expect(item.lastMessageTimestamp, 2000);
      expect(item.originTimestamp, 1000);
    }

    expect(
      await chats.updateDraftIfMessageCount(
        sessionId: rowSession.id,
        draft: 'kept',
        expectedMessageCount: 2,
      ),
      'kept',
    );
    expect(
      await chats.updateDraftIfMessageCount(
        sessionId: rowSession.id,
        draft: 'rejected',
        expectedMessageCount: 1,
      ),
      isNull,
    );
    expect((await chats.getById(rowSession.id))?.draft, 'kept');
  });

  test(
    'cleaner swipe mutations read one active row and match legacy',
    () async {
      final session = _session().copyWith(
        updatedAt: 1700000000,
        draft: 'keep draft',
        sessionVars: {'sessionName': 'keep title'},
        messages: [
          ..._session().messages,
          for (var i = 0; i < 256; i++)
            ChatMessage(id: 'm$i', role: 'user', content: 'Unrelated $i'),
        ],
      );
      final legacy = session.copyWith(id: 'legacy');
      await chats.insertIfAbsent(session);
      await chats.put(legacy);
      final storage = ChatMessageStorageRepo(db);
      final initial = (await storage.stateFor(session.id))!;
      // A newer position in inactive storage must not win the ID lookup.
      await db
          .into(db.chatMessageRows)
          .insert(
            ChatMessageRowsCompanion.insert(
              sessionId: session.id,
              storageGeneration: initial.activeGeneration + 1,
              positionKey: 999999,
              messageId: '',
              role: 'assistant',
              messageJson: '{}',
            ),
          );
      final original = await _rows(db, session.id);
      final operations =
          <
            ({
              Future<bool> Function(String sessionId) run,
              bool succeeds,
              bool changes,
            })
          >[
            (
              run: (id) => chats.appendAgentSwipe(
                sessionId: id,
                messageId: '',
                content: '',
                kind: 'cleaned',
              ),
              succeeds: true,
              changes: true,
            ),
            for (final changed in [true, false])
              (
                run: (id) => chats.updateAgentSwipeContent(
                  sessionId: id,
                  messageId: '',
                  agentSwipeId: 1,
                  content: 'Cleaned',
                  genTime: '2s',
                  tokens: 8,
                ),
                succeeds: true,
                changes: changed,
              ),
            for (final found in [true, false])
              (
                run: (id) => chats.removeAgentSwipe(
                  sessionId: id,
                  messageId: '',
                  agentSwipeId: 1,
                ),
                succeeds: found,
                changes: found,
              ),
            (
              run: (id) => chats.appendCleanerSwipe(
                sessionId: id,
                messageId: 'missing',
                cleanedText: 'Never written',
              ),
              succeeds: false,
              changes: false,
            ),
          ];

      var revision = initial.revision;
      var source = (await storage.sourceVersionFor(session.id))!;
      for (final op in operations) {
        probe.selects.clear();
        probe.parents.clear();
        expect(await op.run(session.id), op.succeeds);
        final select = probe.selects.single.toLowerCase();
        expect(select, contains('indexed by idx_chat_message_rows_message_id'));
        expect(select, contains('order by position_key desc limit 1'));
        final parentSelect = probe.parents.single.toLowerCase();
        expect(parentSelect, isNot(contains('messages_json')));
        expect(parentSelect, isNot(contains('*')));

        expect(await op.run(legacy.id), op.succeeds);
        expect(
          jsonDecode(jsonEncode((await chats.getById(session.id))!.toJson())),
          jsonDecode(
            jsonEncode(
              (await chats.getById(
                legacy.id,
              ))!.copyWith(id: session.id).toJson(),
            ),
          ),
        );
        final state = (await storage.stateFor(session.id))!;
        if (op.changes) revision++;
        expect(state.revision, revision);
        expect(state.messageCount, initial.messageCount);
        expect(state.activeGeneration, initial.activeGeneration);
        final nextSource = (await storage.sourceVersionFor(session.id))!;
        expect(nextSource.incarnation, source.incarnation);
        expect(nextSource.revision, source.revision + (op.changes ? 1 : 0));
        source = nextSource;
      }

      final after = await _rows(db, session.id);
      expect(after[1].rowId, original[1].rowId);
      expect(after[1].messageJson, isNot(original[1].messageJson));
      expect(after..removeAt(1), original..removeAt(1));
    },
  );

  test('swipe failure rolls back the row and source revision', () async {
    final session = _session();
    await chats.insertIfAbsent(session);
    final storage = ChatMessageStorageRepo(db);
    final state = await storage.stateFor(session.id);
    final source = await storage.sourceVersionFor(session.id);
    final rows = await _rows(db, session.id);
    // The target row was already updated by the time the revision CAS runs.
    await db.customStatement('''
      CREATE TRIGGER fail_swipe_revision BEFORE UPDATE OF revision
      ON chat_message_storage_rows BEGIN
        SELECT RAISE(ABORT, 'forced swipe revision failure');
      END
    ''');

    await expectLater(
      chats.appendCleanerSwipe(
        sessionId: session.id,
        messageId: '',
        cleanedText: 'Must roll back',
      ),
      throwsA(
        predicate((Object e) => '$e'.contains('forced swipe revision failure')),
      ),
    );
    expect(await _rows(db, session.id), rows);
    expect(await storage.stateFor(session.id), state);
    expect(await storage.sourceVersionFor(session.id), source);
  });

  test(
    'backup projection materializes rows into the legacy chat payload',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);

      final pages = await BackupExportRepo(db).pages('chat_sessions').toList();
      final exported = pages.expand((page) => page).single;
      final messages = jsonDecode(exported['messages_json'] as String) as List;

      expect(messages.length, session.messages.length);
      expect(messages.first['content'], 'first');
      expect(messages.last['studioOutputs'], isNotEmpty);
      expect(exported.keys, isNot(contains('export_messages_json')));
    },
  );

  test(
    'compatibility SQL projection exposes the active row generation',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);

      final row = await db
          .customSelect(
            '''
       WITH ${ChatMessageStorageSql.targetPayloadCte('?')}
       SELECT messages_json FROM chat_message_payloads
    ''',
            variables: [Variable.withString(session.id)],
          )
          .getSingle();
      final messages = jsonDecode(row.read<String>('messages_json')) as List;

      expect(messages.map((message) => message['content']), [
        'first',
        'second',
      ]);
      expect(messages.last['agentSwipes'], isNotEmpty);

      final metadata = await db
          .customSelect(
            '''
            WITH ${ChatMessageStorageSql.metadataCte}
            SELECT integrity_ok, message_count, first_timestamp, last_timestamp
            FROM chat_message_payloads WHERE session_id = ?
            ''',
            variables: [Variable.withString(session.id)],
          )
          .getSingle();
      expect(metadata.read<int>('integrity_ok'), 1);
      expect(metadata.read<int>('message_count'), 2);
      expect(metadata.read<int>('first_timestamp'), 1000);
      expect(metadata.read<int>('last_timestamp'), 2000);
    },
  );

  test(
    'backend-neutral reads and SQL projections reject damaged rows',
    () async {
      final session = _session();
      await chats.insertIfAbsent(session);
      final storage = ChatMessageStorageRepo(db);

      expect(
        (await storage.loadMessagesBySessionId(
          session.id,
        ))!.map((message) => message.content),
        ['first', 'second'],
      );
      await (db.update(db.chatMessageRows)
            ..where((row) => row.sessionId.equals(session.id))
            ..where((row) => row.positionKey.equals(2048)))
          .write(const ChatMessageRowsCompanion(role: Value('system')));

      await expectLater(
        storage.loadMessagesBySessionId(session.id),
        throwsA(isA<StateError>()),
      );
      final projected = await db
          .customSelect(
            '''
          WITH ${ChatMessageStorageSql.targetPayloadCte('?')}
          SELECT integrity_ok, messages_json FROM chat_message_payloads
          ''',
            variables: [Variable.withString(session.id)],
          )
          .getSingle();
      expect(projected.read<int>('integrity_ok'), 0);
      expect(projected.readNullable<String>('messages_json'), isNull);
    },
  );
}

ChatSession _session({String id = 'session'}) => ChatSession(
  id: id,
  characterId: 'character',
  sessionIndex: 0,
  updatedAt: 1,
  messages: const [
    ChatMessage(
      id: '',
      role: 'user',
      content: 'first',
      timestamp: 1000,
      extraImagePaths: ['/two.png'],
      contextRefs: ['memory'],
    ),
    ChatMessage(
      id: '',
      role: 'assistant',
      content: 'second',
      timestamp: 2000,
      swipes: ['draft', 'second'],
      swipeId: 1,
      studioOutputs: [
        {'agent': 'writer', 'content': 'kept'},
      ],
      agentSwipes: [AgentSwipe(content: 'second', kind: 'final')],
    ),
  ],
);

Future<List<ChatMessageRow>> _rows(AppDatabase db, String sessionId) =>
    (db.select(db.chatMessageRows)
          ..where((table) => table.sessionId.equals(sessionId))
          ..orderBy([(table) => OrderingTerm.asc(table.positionKey)]))
        .get();
