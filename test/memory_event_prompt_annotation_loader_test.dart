import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_prompt_annotation_loader.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/memory_event_semantics.dart';
import 'package:glaze_flutter/core/models/memory_source_manifest.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show Provider, ProviderContainer;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:glaze_flutter/core/llm/prompt_inputs_collector.dart';
import 'package:glaze_flutter/core/llm/prompt_payload_builder.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/llm/prompt/memory_context_resolver.dart';
import 'package:glaze_flutter/core/llm/prompt_worker_codec.dart';

void main() {
  late AppDatabase db;
  late MemoryEventRegistryRepo registry;
  late MemoryEventPromptAnnotationLoader loader;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    registry = MemoryEventRegistryRepo(db);
    loader = MemoryEventPromptAnnotationLoader(db);
  });

  tearDown(() => db.close());

  Future<(MemoryEntry, List<ChatMessage>)> seed({
    String content = 'The key will be returned tomorrow.',
  }) async {
    final history = [
      const ChatMessage(
        id: 'message-1',
        role: 'assistant',
        content: 'We agreed to return the key.',
        swipeId: 2,
        agentSwipeId: 3,
      ),
    ];
    final manifest = MemorySourceManifest.capture('session-1', history, const [
      'message-1',
    ]);
    final revision = MemoryEntryRevision(
      id: 'memory-1:r1',
      version: 1,
      title: 'Key agreement',
      content: content,
      messageIds: const ['message-1'],
      sourceManifest: manifest,
      createdAt: 1,
    );
    final entry = MemoryEntry(
      id: 'memory-1',
      title: revision.title,
      content: revision.content,
      messageIds: revision.messageIds,
      sourceSwipeId: 2,
      sourceAgentSwipeId: 3,
      sourceManifest: manifest,
      activeRevisionId: revision.id,
      revisions: [revision],
    );
    await db
        .into(db.chatSessions)
        .insert(
          ChatSessionsCompanion.insert(
            sessionId: 'session-1',
            characterId: 'character-1',
            sessionIndex: 0,
            messagesJson: jsonEncode(
              history.map((item) => item.toJson()).toList(),
            ),
          ),
        );
    await db
        .into(db.memoryBookRows)
        .insert(
          MemoryBookRowsCompanion.insert(
            sessionId: 'session-1',
            entriesJson: Value(jsonEncode([entry.toJson()])),
          ),
        );
    return (entry, history);
  }

  MemoryEventSourceInput source(MemoryEntry entry, String id) {
    final revision = entry.revisions.single;
    return MemoryEventSourceInput(
      id: '$id-source',
      memoryEntryId: entry.id,
      revisionId: revision.id,
      fingerprint: MemoryEventRegistryRepo.sourceFingerprint(
        revision,
        sourceSwipeId: entry.sourceSwipeId,
        sourceAgentSwipeId: entry.sourceAgentSwipeId,
      ),
      messageIds: revision.messageIds,
      sourceSwipeId: entry.sourceSwipeId,
      sourceAgentSwipeId: entry.sourceAgentSwipeId,
    );
  }

  Future<void> acceptLinkedEvents(
    MemoryEntry entry, {
    bool speech = false,
    MemoryEntry? resultEntry,
  }) async {
    final firstSource = source(entry, 'event-old');
    expect(
      await registry.accept(
        event: MemoryEventInput(
          id: 'event-old',
          sessionId: 'session-1',
          branchId: 'session-1',
          kind: 'promise',
          description: 'Return the key.',
          state: 'open',
          sources: [firstSource],
          semantics: speech
              ? MemoryEventSemantics.read({
                  'version': 1,
                  'claims': [
                    for (final (kind, value) in const [
                      ('understood', 'Bob'),
                      ('language', 'Elvish'),
                      ('witness', 'Karl'),
                      ('did_not_understand', 'Karl'),
                      ('participant', 'Alice'),
                      ('understood', 'Alice'),
                    ])
                      {
                        'kind': kind,
                        'value': value,
                        'sourceFingerprint': firstSource.fingerprint,
                        'quote': entry.content,
                      },
                  ],
                })
              : null,
        ),
        isCurrent: () => true,
      ),
      isTrue,
    );
    final secondSource = source(resultEntry ?? entry, 'event-new');
    expect(
      await registry.accept(
        event: MemoryEventInput(
          id: 'event-new',
          sessionId: 'session-1',
          branchId: 'session-1',
          kind: 'result',
          description: 'The key was returned.',
          state: 'completed',
          sources: [secondSource],
        ),
        links: const [
          MemoryEventLinkInput(
            id: 'link-1',
            fromEventId: 'event-new',
            toEventId: 'event-old',
            relation: 'fulfills',
          ),
        ],
        isCurrent: () => true,
      ),
      isTrue,
    );
  }

  test(
    'speech hides mixed source and its linked result without invalidation',
    () async {
      final (entry, history) = await seed(
        content:
            'Alice told Bob in Elvish the key is hidden. Karl did not understand.',
      );
      await acceptLinkedEvents(entry, speech: true);
      for (final name in ['Karl', 'Diana', 'Bo', '', ' bob ', 'Alice']) {
        final excluded = await loader.excludedSources('session-1', name, [
          entry,
        ]);
        final annotations = await loader.load(
          sessionId: 'session-1',
          branchId: 'session-1',
          entries: [entry],
          history: history,
          characterName: name,
        );
        final allowed = name == ' bob ' || name == 'Alice';
        expect(excluded.contains(entry.id), !allowed, reason: name);
        expect(
          annotations[entry.id]?.length ?? 0,
          allowed ? 2 : 0,
          reason: name,
        );
      }
      expect(await db.select(db.memoryEventInvalidationRows).get(), isEmpty);
    },
  );

  test(
    'linked public result survives without exposing private speech in either prompt format',
    () async {
      final (secret, history) = await seed(
        content:
            'Alice told Bob in Elvish: vault code ORCHID. Karl did not understand.',
      );
      const publicText = 'The courier arrived at noon.';
      final revision = MemoryEntryRevision(
        id: 'public:r1',
        version: 1,
        title: 'Courier',
        content: publicText,
        messageIds: secret.messageIds,
        sourceManifest: secret.sourceManifest,
        createdAt: 2,
      );
      final public = secret.copyWith(
        id: 'public',
        title: revision.title,
        content: publicText,
        activeRevisionId: revision.id,
        revisions: [revision],
      );
      final entries = [secret, public];
      await db
          .update(db.memoryBookRows)
          .write(
            MemoryBookRowsCompanion(
              entriesJson: Value(
                jsonEncode(entries.map((e) => e.toJson()).toList()),
              ),
            ),
          );
      await acceptLinkedEvents(secret, speech: true, resultEntry: public);
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      final builder = container.read(
        Provider((ref) {
          Future<void> initialize() async {}
          Future<List<ChatMessage>> inject({
            required String sessionId,
            required List<ChatMessage> messages,
          }) async => messages;
          return PromptPayloadBuilder(
            ref,
            inputsCollector: PromptInputsCollector(
              ref,
              initializeApiConfigs: initialize,
              readActiveApiConfig: () => null,
              injectHistory: inject,
              readRuntimePromptBlocks: (_) => const [],
            ),
            initializeApiConfigs: initialize,
            readActiveApiConfig: () => null,
            injectHistory: inject,
            readRuntimePromptBlocks: (_) => const [],
          );
        }),
      );
      final books = container.read(memoryBookRepoProvider);
      final book = (await books.getBySessionId('session-1'))!;
      await books.put(
        book.copyWith(
          settings: const MemoryBookSettings(memoryMode: 'memory_links'),
        ),
      );
      for (final name in ['Bob', 'Karl', 'Diana', 'Alice']) {
        await container
            .read(characterRepoProvider)
            .put(Character(id: 'character-1', name: name));
        final inputs = await builder.collectGenerationContext(
          charId: 'character-1',
          session: ChatSession(
            id: 'session-1',
            characterId: 'character-1',
            sessionIndex: 0,
            messages: history,
          ),
          apiConfigOverride: const ApiConfig(id: 'api'),
          skipVectorSearch: true,
        );
        final wire = serializeMemorySelection(inputs.memorySelection);
        final allowed = name == 'Alice' || name == 'Bob';
        expect(jsonEncode(wire).contains('ORCHID'), allowed, reason: name);
        for (final mode in ['full', 'chunk_first']) {
          final resolved = const MemoryContextResolver().resolve(
            selection: deserializeMemorySelection(wire)!,
            visibleMessageIds: const {},
            disableSourceWindowExclusion: false,
            excerptingEnabled: mode == 'chunk_first',
            packingMode: mode,
            excerptTokensPerChunk: 120,
            excerptChunksPerEntry: 1,
            chunkFirstTopEntries: 4,
            chunkFirstTopChunks: 4,
          );
          final content = resolved.content!;
          for (final text in [content.hardBlockContent, content.macroContent]) {
            expect(text, contains(publicText), reason: '$name $mode');
            expect(text.contains('ORCHID'), allowed, reason: '$name $mode');
            if (!allowed) {
              expect(text, isNot(contains('The key was returned.')));
              expect(text, isNot(contains('fulfills')));
            }
          }
        }
      }
    },
  );

  test('loads only linked events with exact live source provenance', () async {
    final (entry, history) = await seed();
    await acceptLinkedEvents(entry);

    final annotations = await loader.load(
      sessionId: 'session-1',
      branchId: 'session-1',
      entries: [entry],
      history: history,
    );

    expect(annotations.keys, ['memory-1']);
    expect(annotations['memory-1'], hasLength(2));
    expect(annotations['memory-1']!.map((item) => item.eventId), [
      'event-new',
      'event-old',
    ]);
    expect(
      annotations['memory-1']!.every((item) => item.relation == 'fulfills'),
      isTrue,
    );
  });

  test('does not load an event after its source swipe becomes stale', () async {
    final (entry, history) = await seed();
    await acceptLinkedEvents(entry);
    final staleHistory = [history.single.copyWith(swipeId: 4)];

    final annotations = await loader.load(
      sessionId: 'session-1',
      branchId: 'session-1',
      entries: [entry],
      history: staleHistory,
    );

    expect(annotations, isEmpty);
  });

  test('historical cutoff does not invalidate live events or links', () async {
    final (entry, history) = await seed();
    await acceptLinkedEvents(entry);
    expect(
      await loader.load(
        sessionId: 'session-1',
        branchId: 'session-1',
        entries: [entry],
        history: const [],
        historical: true,
      ),
      isEmpty,
    );
    expect(await db.select(db.memoryEventInvalidationRows).get(), isEmpty);
    expect(
      (await loader.load(
        sessionId: 'session-1',
        branchId: 'session-1',
        entries: [entry],
        history: history,
      ))[entry.id],
      hasLength(2),
    );
  });

  test('does not annotate a stale in-memory selection snapshot', () async {
    final (entry, history) = await seed();
    await acceptLinkedEvents(entry);
    final staleSelection = entry.copyWith(content: 'A prior revision.');

    final annotations = await loader.load(
      sessionId: 'session-1',
      branchId: 'session-1',
      entries: [staleSelection],
      history: history,
    );

    expect(annotations, isEmpty);
  });

  test(
    'does not follow a link to an event with stale source evidence',
    () async {
      final (entry, history) = await seed();
      await acceptLinkedEvents(entry);
      await (db.update(
        db.memoryEventSourceRows,
      )..where((row) => row.id.equals('event-old-source'))).write(
        const MemoryEventSourceRowsCompanion(fingerprint: Value('stale')),
      );

      final annotations = await loader.load(
        sessionId: 'session-1',
        branchId: 'session-1',
        entries: [entry],
        history: history,
      );

      expect(annotations, isEmpty);
      final invalidations = await db
          .select(db.memoryEventInvalidationRows)
          .get();
      expect(
        invalidations
            .where((row) => row.targetType == 'event')
            .map((row) => row.targetId),
        contains('event-old'),
      );
      expect(
        invalidations
            .where((row) => row.targetType == 'event')
            .map((row) => row.targetId),
        isNot(contains('event-new')),
      );
      expect(
        invalidations
            .where((row) => row.targetType == 'link')
            .map((row) => row.targetId),
        contains('link-1'),
      );
    },
  );

  test('keeps stale-event invalidation append-only and idempotent', () async {
    final (entry, history) = await seed();
    await acceptLinkedEvents(entry);
    final staleHistory = [history.single.copyWith(swipeId: 4)];

    for (var i = 0; i < 2; i++) {
      await loader.load(
        sessionId: 'session-1',
        branchId: 'session-1',
        entries: [entry],
        history: staleHistory,
      );
    }

    final invalidations = await db.select(db.memoryEventInvalidationRows).get();
    expect(invalidations, hasLength(3));
    expect(
      (await db.select(db.memoryEventRows).get()).every(
        (row) => row.status == 'active',
      ),
      isTrue,
    );
    expect(
      (await db.select(db.memoryEventLinkRows).get()).every(
        (row) => row.status == 'active',
      ),
      isTrue,
    );
  });
}
