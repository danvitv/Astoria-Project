import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/memory_consolidation_pack_builder.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_repo.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_sync_repo.dart';
import 'package:glaze_flutter/core/models/memory_event_semantics.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/memory_entry_revisions.dart';
import 'package:glaze_flutter/core/models/memory_source_manifest.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/state/shared_prefs_provider.dart';
import 'package:glaze_flutter/features/chat/chat_session_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _sessionService = Provider(ChatSessionService.new);

void main() {
  late AppDatabase db;
  late ProviderContainer container;
  late MemoryEventRegistryRepo registry;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(db)],
    );
    await container.read(sharedPreferencesProvider.future);
    await container
        .read(characterRepoProvider)
        .put(const Character(id: 'char', name: 'Character'));
    registry = container.read(memoryEventRegistryRepoProvider);
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    ChatSessionService.clearCache();
  });

  Future<ChatSession> seed(
    List<ChatMessage> messages,
    List<MemoryEntry> entries,
  ) async {
    final session = ChatSession(
      id: 'char_0',
      characterId: 'char',
      sessionIndex: 0,
      messages: messages,
    );
    await container.read(chatRepoProvider).put(session);
    await container
        .read(memoryBookRepoProvider)
        .put(MemoryBook(id: 'book', sessionId: session.id, entries: entries));
    return session;
  }

  Future<ChatSession> fork(ChatSession session, int index) => container
      .read(_sessionService)
      .branchSession(session.characterId, session, index);

  Future<Map<String, MemoryEntry>> entries(String sessionId) async => {
    for (final entry
        in (await container
                .read(memoryBookRepoProvider)
                .getBySessionId(sessionId))!
            .entries)
      entry.id: entry,
  };

  Future<List<MemoryEventRow>> events(String sessionId) =>
      registry.getActiveEvents(sessionId: sessionId, branchId: sessionId);

  Future<List<MemoryEventLinkRow>> links(String sessionId) =>
      registry.getActiveLinks(sessionId: sessionId, branchId: sessionId);

  Future<bool> acceptBounded(
    String sessionId,
    List<MemoryEventInput> operations,
    List<String> suppliedEntries, {
    List<MemoryEventLinkInput> relations = const [],
  }) async {
    final pack = await MemoryConsolidationPackBuilder(db).build(
      sessionId: sessionId,
      branchId: sessionId,
      proposedEventId: 'draft',
      memoryEntryIds: suppliedEntries,
    );
    return registry.acceptPackage(
      events: operations,
      links: relations,
      boundedRequest: pack!,
      isCurrent: () => true,
    );
  }

  test(
    'fork snapshots only complete prefix facts and their local links',
    () async {
      // Opaque IDs are deliberately in reverse lexicographic order.
      const early = ChatMessage(id: 'z', role: 'user', content: 'Promise');
      const cut = ChatMessage(id: 'k', role: 'assistant', content: 'Confirmed');
      const future = ChatMessage(
        id: 'a',
        role: 'assistant',
        content: 'Fulfilled',
      );
      final parent = await seed(
        [early, cut, future],
        [
          _entry('early', [early]),
          _entry('cut', [cut]),
          _entry('future', [future]),
          _entry('spans-cut', [early, future]),
          _entry('child-work', [cut]),
        ],
      );
      final source = await entries(parent.id);
      final confirmationSource = source['cut']!;
      final semantics = MemoryEventSemantics.read({
        'version': 1,
        'claims': [
          {
            'kind': 'subject',
            'value': 'cut',
            'quote': confirmationSource.content,
            'sourceFingerprint': MemoryEventRegistryRepo.sourceFingerprint(
              confirmationSource.revisions.last,
              sourceSwipeId: confirmationSource.sourceSwipeId,
              sourceAgentSwipeId: confirmationSource.sourceAgentSwipeId,
            ),
          },
        ],
      })!;
      expect(
        await acceptBounded(
          parent.id,
          [
            _event(parent.id, 'promise', [source['early']!]),
          ],
          ['early'],
        ),
        isTrue,
      );
      expect(
        await acceptBounded(
          parent.id,
          [
            _event(
              parent.id,
              'confirmation',
              [confirmationSource],
              boundary: cut,
              semantics: semantics,
            ),
          ],
          ['cut'],
          relations: [_link('retained-link', 'confirmation', 'promise')],
        ),
        isTrue,
      );
      expect(
        await acceptBounded(
          parent.id,
          [
            _event(parent.id, 'future-fact', [source['future']!]),
            _event(parent.id, 'mixed-fact', [
              source['early']!,
              source['future']!,
            ], boundary: early),
            _event(parent.id, 'spanning-fact', [source['spans-cut']!]),
          ],
          ['future', 'spans-cut'],
          relations: [
            _link(
              'future-link',
              'future-fact',
              'promise',
              relation: 'fulfills',
            ),
          ],
        ),
        isTrue,
      );

      final child = await fork(parent, 1);
      final inherited = {
        for (final row in await events(child.id)) row.description: row,
      };
      expect(inherited.keys, unorderedEquals(['promise', 'confirmation']));
      final inheritedPromise = inherited['promise']!;
      final inheritedConfirmation = inherited['confirmation']!;
      expect(inheritedPromise.id, isNot('promise'));
      expect(inheritedConfirmation.boundaryMessageId, cut.id);
      expect(
        inheritedConfirmation.semanticsJson,
        jsonEncode(semantics.toJson()),
      );
      expect(
        inherited.values.every(
          (row) => row.sessionId == child.id && row.branchId == child.id,
        ),
        isTrue,
      );
      final inheritedLink = (await links(child.id)).single;
      expect(inheritedLink.relation, 'confirms');
      expect(inheritedLink.fromEventId, inheritedConfirmation.id);
      expect(inheritedLink.toEventId, inheritedPromise.id);
      expect(
        await registry.getCoveredEntryIds(
          sessionId: child.id,
          branchId: child.id,
        ),
        unorderedEquals(['early@${child.id}', 'cut@${child.id}']),
      );
      expect((await events(parent.id)).length, 5);
      expect((await links(parent.id)).length, 2);

      final localEntryId = 'child-work@${child.id}';
      final pack = await MemoryConsolidationPackBuilder(db).build(
        sessionId: child.id,
        branchId: child.id,
        proposedEventId: 'child-event',
        memoryEntryIds: [localEntryId],
      );
      expect(
        pack!.candidates.map((candidate) => candidate.description),
        unorderedEquals(['promise', 'confirmation']),
      );
      expect(pack.unexaminedOpenObligationIds, isEmpty);
      expect(
        pack.sources.expand((source) => source.messageIds),
        isNot(contains(future.id)),
      );

      final childEvent = _event(child.id, 'child-event', [
        (await entries(child.id))[localEntryId]!,
      ]);
      expect(
        await registry.acceptPackage(
          events: [childEvent],
          links: [_link('cross-branch', childEvent.id, 'future-fact')],
          isCurrent: () => true,
        ),
        isFalse,
      );
      expect((await events(child.id)).length, 2);

      // Existing sync payloads carry the branch-local snapshot as ordinary canon.
      final sync = MemoryEventRegistrySyncRepo(db);
      final payload = (await sync.getBySessionId(child.id))!;
      expect(payload['schemaVersion'], 3);
      expect(await sync.mergeBySessionId(child.id, payload), payload);

      // The branch does not follow later writes to its parent's registry, even
      // when the new event would have been eligible at the same fork point.
      expect(
        await acceptBounded(
          parent.id,
          [
            _event(parent.id, 'late-acceptance', [source['early']!]),
          ],
          ['early'],
        ),
        isTrue,
      );
      final grandchild = await fork(child, 0);
      expect((await events(grandchild.id)).map((row) => row.description), [
        'promise',
      ]);
      expect(await links(grandchild.id), isEmpty);

      expect(
        await registry.acceptPackage(
          events: [childEvent],
          links: [
            _link('local-acceptance', childEvent.id, inheritedPromise.id),
          ],
          isCurrent: () => true,
        ),
        isTrue,
      );
    },
  );

  test(
    'fork excludes invalidation, stale variation, and ambiguous IDs',
    () async {
      const changed = ChatMessage(
        id: 'changed',
        role: 'assistant',
        content: 'Before',
      );
      const duplicate = ChatMessage(
        id: 'duplicate',
        role: 'user',
        content: 'Same',
      );
      const cut = ChatMessage(id: 'cut', role: 'user', content: 'Fork here');
      final parent = await seed(
        [changed, duplicate, cut],
        [
          _entry('stale', [changed]),
          _entry('ambiguous', [duplicate]),
          _entry('invalid', [cut]),
          _entry('good', [cut]),
        ],
      );
      final source = await entries(parent.id);
      for (final entry in [
        source['good']!,
        ...source.values.where((entry) => entry.id != 'good'),
      ]) {
        expect(
          await acceptBounded(
            parent.id,
            [
              _event(parent.id, '${entry.id}-event', [
                entry,
              ], state: 'completed'),
            ],
            [entry.id],
          ),
          isTrue,
        );
      }
      await registry.invalidateForMemoryEntries(
        sessionId: parent.id,
        branchId: parent.id,
        memoryEntryIds: ['invalid'],
        reason: 'test_invalidation',
      );
      final edited = parent.copyWith(
        messages: [changed.copyWith(swipeId: 1), duplicate, cut, duplicate],
      );
      await container.read(chatRepoProvider).put(edited);
      // Stale and duplicate evidence stays visible as rows in the source; it is
      // specifically rejected during transfer, even with matching message IDs.
      expect((await events(parent.id)).length, 3);
      final child = await fork(edited, 2);
      expect((await events(child.id)).map((row) => row.description), [
        'good-event',
      ]);
    },
  );

  test(
    'uncited future input blocks inheritance of both state and relation',
    () async {
      const early = ChatMessage(id: 'early', role: 'user', content: 'Promise');
      const later = ChatMessage(
        id: 'later',
        role: 'assistant',
        content: 'Fulfilled',
      );
      final parent = await seed(
        [early, later],
        [
          _entry('early', [early]),
          _entry('later', [later]),
        ],
      );
      final source = await entries(parent.id);
      for (final id in ['left', 'right']) {
        expect(
          await acceptBounded(
            parent.id,
            [
              _event(parent.id, id, [source['early']!]),
            ],
            ['early'],
          ),
          isTrue,
        );
      }
      // Both endpoints of the second link can survive only if their own evidence
      // is early. A separate request attaching a relation still saw the future.
      expect(
        await acceptBounded(
          parent.id,
          [
            _event(parent.id, 'closed', [source['early']!], state: 'completed'),
          ],
          ['early', 'later'],
          relations: [
            _link('future-relation', 'closed', 'left', relation: 'fulfills'),
          ],
        ),
        isTrue,
      );
      // The full request context has later evidence despite the sole early cite.
      expect(
        (await events(
          parent.id,
        )).singleWhere((row) => row.id == 'closed').forkEvidenceJson,
        contains('later'),
      );
      expect(
        (await links(parent.id)).single.forkEvidenceJson,
        contains('later'),
      );
      expect(
        await registry.accept(
          event: _event(parent.id, 'legacy', [source['early']!]),
          isCurrent: () => true,
        ),
        isTrue,
      );
      final child = await fork(parent, 0);
      expect(
        (await events(child.id)).map((row) => row.description),
        unorderedEquals(['left', 'right']),
      );
      expect(await links(child.id), isEmpty);
    },
  );

  test(
    'edited uncited prose and old evidence stay local and cannot certify a fork',
    () async {
      const early = ChatMessage(id: 'early', role: 'user', content: 'Promise');
      const cut = ChatMessage(id: 'cut', role: 'assistant', content: 'Waiting');
      const future = ChatMessage(
        id: 'later',
        role: 'assistant',
        content: 'Won',
      );
      final parent = await seed(
        [early, cut, future],
        [
          _entry('old', [early]),
          _entry('edited', [early]),
          _entry('clean', [cut]),
        ],
      );
      final book = container.read(memoryBookRepoProvider);
      final original = (await entries(parent.id))['edited']!;
      final edited = (await book.reviseEntry(
        sessionId: parent.id,
        expected: original,
        proposed: original.copyWith(content: 'The result was a win.'),
      ))!;
      expect(edited.sourceManifest, original.sourceManifest);
      final source = await entries(parent.id);
      expect(
        await acceptBounded(
          parent.id,
          [
            _event(parent.id, 'uncited-edit', [source['clean']!]),
          ],
          ['clean', 'edited'],
        ),
        isTrue,
      );
      expect((await events(parent.id)).single.forkEvidenceJson, isNull);

      // Neither message-only nor pre-keyword chronology proofs are sufficient.
      for (final version in [1, 2]) {
        await (db.update(
          db.memoryEventRows,
        )..where((row) => row.id.equals('uncited-edit'))).write(
          MemoryEventRowsCompanion(
            forkEvidenceJson: Value(
              jsonEncode({
                'version': version,
                'messages': [MemorySourceStamp.capture(cut).toJson()],
              }),
            ),
          ),
        );
        final id = 'saw-old-certificate-$version';
        expect(
          await acceptBounded(
            parent.id,
            [
              _event(parent.id, id, [source['old']!]),
            ],
            ['old'],
          ),
          isTrue,
        );
        expect(
          (await events(
            parent.id,
          )).singleWhere((row) => row.id == id).forkEvidenceJson,
          isNull,
        );
      }
      final child = await fork(parent, 1);
      expect(await events(child.id), isEmpty);
      expect(
        (await entries(child.id)).keys,
        unorderedEquals(['old@${child.id}', 'clean@${child.id}']),
      );
      expect((await entries(parent.id))['edited']?.content, edited.content);
    },
  );

  test('independent offline forks cannot union their registries', () async {
    const early = ChatMessage(id: 'early', role: 'user', content: 'Promise');
    final parent = await seed(
      [early],
      [
        _entry('early', [early]),
      ],
    );
    final source = await entries(parent.id);
    expect(
      await acceptBounded(
        parent.id,
        [
          _event(parent.id, 'promise', [source['early']!]),
        ],
        ['early'],
      ),
      isTrue,
    );
    final child = await fork(parent, 0);
    final remoteDb = AppDatabase.forTesting(NativeDatabase.memory());
    final remote = ProviderContainer(
      overrides: [appDbProvider.overrideWithValue(remoteDb)],
    );
    addTearDown(() async {
      remote.dispose();
      await remoteDb.close();
    });
    await remote.read(sharedPreferencesProvider.future);
    await remote
        .read(characterRepoProvider)
        .put(const Character(id: 'char', name: 'Character'));
    await remote.read(chatRepoProvider).put(parent);
    final remoteChild = await remote
        .read(_sessionService)
        .branchSession('char', parent, 0);
    expect(remoteChild.characterId, child.characterId);
    expect(remoteChild.sessionIndex, child.sessionIndex);
    expect(remoteChild.id, isNot(child.id));
    final localSync = MemoryEventRegistrySyncRepo(db);
    final remoteSync = MemoryEventRegistrySyncRepo(remoteDb);
    final payload = (await localSync.getBySessionId(child.id))!;
    expect(payload['schemaVersion'], 1);
    final sourceRow = (payload['sources'] as List).single as Map;
    final qualified = (await entries(child.id)).values.single.revisions.last;
    final legacyManifest = MemorySourceManifest.fromJson(
      qualified.sourceManifest!.toJson()..remove('generatedTextHash'),
    );
    expect(
      jsonDecode(sourceRow['sourceManifestJson'] as String),
      legacyManifest.toJson(),
    );
    expect(
      sourceRow['fingerprint'],
      sha256
          .convert(
            utf8.encode(
              jsonEncode({
                'id': qualified.id,
                'title': qualified.title,
                'content': qualified.content,
                'keys': qualified.keys,
                'keyParagraphs': qualified.keyParagraphs,
                'ledgerRange': qualified.ledgerRange,
                'messageIds': qualified.messageIds,
                'sourceManifest': legacyManifest.toJson(),
                'sourceSwipeId': sourceRow['sourceSwipeId'],
                'sourceAgentSwipeId': sourceRow['sourceAgentSwipeId'],
              }),
            ),
          )
          .toString(),
    );
    await expectLater(
      remoteSync.mergeBySessionId(remoteChild.id, payload),
      throwsFormatException,
    );
    expect(await remoteSync.getBySessionId(remoteChild.id), isNull);
    await remote.read(chatRepoProvider).put(child);
    await remoteSync.mergeBySessionId(child.id, payload);
    await remoteSync.mergeBySessionId(child.id, payload);
    expect(
      (await remote.read(chatRepoProvider).getById(remoteChild.id))!
          .sessionVars,
      remoteChild.sessionVars,
    );
    expect(await remoteSync.getBySessionId(remoteChild.id), isNull);
    expect(await remoteSync.getBySessionId(child.id), payload);
    expect(await localSync.getBySessionId(child.id), payload);
  });
}

MemoryEntry _entry(String id, List<ChatMessage> messages) {
  final ids = messages.map((message) => message.id).toList();
  return MemoryEntryRevisions.initialize(
    MemoryEntry(
      id: id,
      title: id,
      content: 'Memory $id',
      messageIds: ids,
      sourceManifest: MemorySourceManifest.capture('char_0', messages, ids)
          .bindGeneratedText(
            title: id,
            content: 'Memory $id',
            ledgerRange: '',
            keys: const [],
          ),
    ),
    reason: 'approved_generation',
  );
}

MemoryEventInput _event(
  String session,
  String id,
  List<MemoryEntry> entries, {
  ChatMessage? boundary,
  String state = 'open',
  MemoryEventSemantics? semantics,
}) => MemoryEventInput(
  id: id,
  sessionId: session,
  branchId: session,
  kind: 'promise',
  description: id,
  state: state,
  semantics: semantics,
  boundaryMessageId: boundary?.id,
  boundarySwipeId: boundary?.swipeId,
  boundaryAgentSwipeId: boundary?.agentSwipeId,
  boundaryOrdinal: boundary == null ? null : 0,
  sources: [
    for (final entry in entries)
      MemoryEventSourceInput(
        id: '$id-${entry.id}-source',
        memoryEntryId: entry.id,
        revisionId: entry.activeRevisionId!,
        messageIds: entry.messageIds,
        sourceSwipeId: entry.sourceSwipeId,
        sourceAgentSwipeId: entry.sourceAgentSwipeId,
        fingerprint: MemoryEventRegistryRepo.sourceFingerprint(
          entry.revisions.last,
          sourceSwipeId: entry.sourceSwipeId,
          sourceAgentSwipeId: entry.sourceAgentSwipeId,
        ),
      ),
  ],
);

MemoryEventLinkInput _link(
  String id,
  String from,
  String to, {
  String relation = 'confirms',
}) => MemoryEventLinkInput(
  id: id,
  fromEventId: from,
  toEventId: to,
  relation: relation,
);
