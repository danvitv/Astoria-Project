import 'package:glaze_flutter/core/llm/diagnostics/studio_recall_routing.dart';
import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/character_knowledge_fact_repo.dart';
import 'package:glaze_flutter/core/models/character_knowledge_fact.dart';
import 'package:glaze_flutter/core/llm/ledger/ledger_provenance.dart';
import 'package:glaze_flutter/core/llm/prompt/prompt_payload.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_prompt_annotation_loader.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/preset.dart';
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
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_snapshot_repo.dart';
import 'package:glaze_flutter/core/models/tracker_snapshot.dart';
import 'package:glaze_flutter/core/models/tracker.dart';
import 'package:glaze_flutter/core/llm/embedding_service.dart';
import 'package:glaze_flutter/core/llm/memory_injection_service.dart';
import 'package:glaze_flutter/core/llm/message_recall_service.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart' show buildPrompt;
import 'package:glaze_flutter/core/llm/studio/studio_context.dart';
import 'package:glaze_flutter/core/llm/studio/studio_context_preparer.dart';
import 'package:glaze_flutter/core/state/lorebook_embedding_provider.dart';
import 'package:glaze_flutter/core/state/summary_providers.dart';
import 'package:glaze_flutter/core/state/memory_settings_provider.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';

class _SyntheticEmbedding extends EmbeddingService {
  final queries = <String>[];

  @override
  Future<List<EmbeddingChunk>> getEmbeddingsWithChunks(
    List<String> texts,
    EmbeddingConfig config, {
    cancelToken,
    captureContext,
  }) async {
    queries.addAll(texts);
    return const [
      EmbeddingChunk(text: 'query', vector: [1, 0]),
    ];
  }
}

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
    String raw = 'We agreed to return the key.',
    bool insertSession = true,
  }) async {
    final history = [
      ChatMessage(
        id: 'message-1',
        role: 'assistant',
        content: raw,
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
    if (insertSession) {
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
    }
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
      for (final (name, npc) in [
        ('Bob', ''),
        ('Karl', ''),
        ('Diana', ''),
        ('Alice', ''),
        ('Narrator', 'Bob'),
        ('Narrator', 'Karl'),
        ('Narrator', 'Bob Karl'),
        ('Alice', 'Karl'),
      ]) {
        await books.updateSettings(
          'session-1',
          MemoryBookSettings(
            memoryMode: 'memory_links',
            knowledgeViewpoint: npc,
          ),
        );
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
        final allowed = npc.isEmpty
            ? name == 'Alice' || name == 'Bob'
            : npc == 'Bob';
        expect(jsonEncode(wire).contains('ORCHID'), allowed, reason: name);
        expect(
          jsonEncode(wire).contains('fulfills'),
          allowed,
          reason: '$name/$npc',
        );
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

  test(
    'denied speech stays out of ordinary and Studio sources including indexed neighbors',
    () async {
      SharedPreferences.setMockInitialValues({});
      final (entry, history) = await seed(
        raw: 'Private ORCHID answer.',
        insertSession: false,
        content: 'Alice told Bob in Elvish: ORCHID. Karl did not understand.',
      );
      final embedder = _SyntheticEmbedding();
      final container = ProviderContainer(
        overrides: [
          appDbProvider.overrideWithValue(db),
          memoryInjectionServiceProvider.overrideWith(
            (ref) => MemoryInjectionService(
              ref.read(memoryBookRepoProvider),
              ref.read(embeddingRepoProvider),
              ref.read(memoryCatalogRepoProvider),
              embedder,
              () => ref.read(memoryGlobalSettingsProvider),
            ),
          ),
          embeddingConfigProvider.overrideWithValue(
            const EmbeddingConfig(endpoint: 'fixture'),
          ),
          messageRecallServiceProvider.overrideWith(
            (ref) =>
                MessageRecallService(ref.read(embeddingRepoProvider), embedder),
          ),
        ],
      );
      addTearDown(container.dispose);
      const api = ApiConfig(id: 'api');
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
              readActiveApiConfig: () => api,
              injectHistory: inject,
              readRuntimePromptBlocks: (_) => const [],
            ),
            initializeApiConfigs: initialize,
            readActiveApiConfig: () => api,
            injectHistory: inject,
            readRuntimePromptBlocks: (_) => const [],
          );
        }),
      );
      const sid = 'session-1';
      const cid = 'character-1';
      final chats = ChatRepo(db);
      const anchor = ChatMessage(
        id: 'anchor',
        role: 'user',
        content: 'Bob Karl open the sapphire treasure chest',
      );
      await chats.insertIfAbsent(
        ChatSession(
          id: sid,
          characterId: cid,
          sessionIndex: 0,
          updatedAt: 1,
          messages: [anchor, ...history],
        ),
      );
      var tick = 1;
      final books = container.read(memoryBookRepoProvider);
      final book = (await books.getBySessionId(sid))!;
      await books.put(
        book.copyWith(
          settings: const MemoryBookSettings(memoryMode: 'memory_links'),
        ),
      );
      await acceptLinkedEvents(entry, speech: true);
      final summary = container.read(summaryServiceProvider);
      await summary.setSummary(
        sessionId: sid,
        content: 'Aggregate ORCHID',
        messageCount: 2,
      );
      for (final m in [anchor, ...history]) {
        final text = '${m.role}: ${m.content}';
        await container
            .read(embeddingRepoProvider)
            .putEmbeddingVector(
              entryId: m.id,
              sourceType: 'chat_message',
              sourceId: sid,
              vectors: const [
                [1, 0],
              ],
              textHash: computeHash(text),
              retrievalMetadata: {
                'messageIds': [m.id],
                'chunks': [
                  {'index': 0, 'text': text},
                ],
              },
            );
      }
      final crowd = [
        'Karl',
        for (var i = 0; i < 28; i++) 'NPC$i',
        'Bob',
      ].join(', ');
      final snapshots = TrackerSnapshotRepo(db);
      Tracker scene(String key, String value) => Tracker(
        sessionId: sid,
        scope: 'ledger',
        name: 'scene.$key',
        value: value,
      );
      for (final (name, npc, links, present, focus, studioAllowed) in [
        ('Bob', '', true, '', '', true),
        ('Narrator', '', true, 'Bob', '', true),
        ('Bob', '', true, 'Karl', '', false),
        ('Narrator', '', true, 'Alice;\nBob', '', true),
        ('Narrator', '', true, crowd, '', false),
        ('Narrator', '', true, crowd, ' bob ', true),
        ('Narrator', '', true, crowd, 'Bob; Karl', false),
        ('Narrator', '', true, crowd, 'Alice', false),
        ('Narrator', 'Karl', true, 'Bob', '', false),
        ('Narrator', ' bob ', true, 'Karl', '', true),
        ('Karl', 'Diana', false, 'Karl', '', true),
      ]) {
        final snapshot = TrackerSnapshot(
          sessionId: sid,
          messageId: 'message-1',
          swipeId: 2,
          agentSwipeId: 3,
          createdAt: tick,
          committed: true,
          trackers: [
            scene('present_entities', present),
            scene('immediate_thread', 'Bob'),
            if (focus.isNotEmpty) scene('focus_npc', focus),
          ],
        );
        await snapshots.upsert(snapshot);
        await snapshots.upsert(
          snapshot.copyWith(
            swipeId: 4,
            committed: false,
            createdAt: tick + 1,
            trackers: [
              scene('present_entities', studioAllowed ? 'Karl' : 'Bob'),
            ],
          ),
        );
        await books.updateSettings(
          sid,
          MemoryBookSettings(
            memoryMode: links ? 'memory_links' : 'balanced',
            knowledgeViewpoint: npc,
          ),
        );
        final allowed =
            !links || (npc.isEmpty ? name : npc).trim().toLowerCase() == 'bob';
        final character = Character(id: cid, name: name);
        await container.read(characterRepoProvider).put(character);
        final appended = (await chats.appendUserMessageAndClearDraft(
          sessionId: sid,
          message: ChatMessage(
            id: 'latest-$tick',
            role: 'user',
            content: 'Bob Karl open the sapphire treasure chest again',
          ),
          updatedAt: ++tick,
        ))!;
        expect(ChatRepo.appendedStorageFor(db, appended), isNotNull);
        expect(await ChatRepo.isAppendedStorageCurrent(db, appended), isTrue);
        for (final session in [
          appended,
          appended.copyWith(draft: 'non-indexed'),
        ]) {
          embedder.queries.clear();
          final inputs = await builder.collectGenerationContext(
            charId: cid,
            session: session,
            apiConfigOverride: api,
            skipVectorSearch: true,
          );
          expect(embedder.queries, isNotEmpty);
          if (!allowed) {
            expect(embedder.queries.join(), isNot(contains('ORCHID')));
          }
          expect(
            inputs.history.map((m) => m.id).contains('message-1'),
            allowed,
          );
          expect(inputs.summaryContent != null, allowed);
          expect(inputs.recalledMessagesContent, contains('sapphire'));
          expect(inputs.recalledMessagesContent!.contains('ORCHID'), allowed);
          expect(
            inputs.recalledMessageChunks.any(
              (c) => c.messageIds.contains('message-1'),
            ),
            allowed,
          );
          expect(
            inputs.recalledMessageChunks.any((c) => c.messageIds.length == 2),
            allowed,
            reason:
                '$npc links=$links indexed=${identical(session, appended)} '
                '${inputs.recalledMessageChunks.map((c) => c.messageIds)}',
          );
          final ordinary = buildPrompt(
            await builder.buildOrdinaryFromGenerationContext(inputs),
          );
          final assembled = buildPrompt(
            PromptPayload.fromGenerationContext(
              inputs,
              preset: const Preset(
                id: 'diagnostic',
                name: 'test',
                blocks: [
                  PresetBlock(
                    id: 'chat_history',
                    name: 'History',
                    role: 'system',
                    content: '',
                  ),
                ],
              ),
            ),
          );
          final decisions =
              assembled.recordedRecallFacts?['memoryDecisions'] as Map;
          expect(decisions['mode'], 'ordinary');
          final ordinaryRow =
              (decisions['entryDecisions'] as List).single as Map;
          expect(
            ordinaryRow['decision'],
            allowed ? 'source_window_excluded' : 'knowledge_excluded',
          );
          expect(
            decisions['viewpoint'],
            !links
                ? 'links_filter_inactive'
                : npc.isNotEmpty
                ? 'manual'
                : 'character_fallback',
          );
          final fallback = buildPrompt(
            PromptPayload.fromGenerationContext(inputs, preset: null),
          );
          expect(fallback.recordedRecallFacts?['packingOutcome'], 'no_preset');
          expect(
            fallback.recordedRecallFacts?['memoryDecisions'],
            isNot(contains('entryDecisions')),
          );
          expect(
            (fallback.recordedRecallFacts?['memoryDecisions']
                as Map)['viewpoint'],
            decisions['viewpoint'],
          );
          expect(decisions['deniedSpeech'], allowed ? 0 : 1);
          expect(decisions['historyRemoved'], allowed ? 0 : 1);
          expect(decisions['recallSourceFence'], !allowed);
          expect(
            jsonEncode(decisions),
            isNot(matches('ORCHID|Bob|Karl|message-1')),
          );
          final studioInputs = await builder.collectGenerationContext(
            charId: cid,
            session: session,
            apiConfigOverride: api,
            skipVectorSearch: true,
            includeEffectiveCanon: true,
            readOnlyEffectiveCanon: true,
          );
          final studio = const StudioContextPreparer().prepare(
            inputs: studioInputs,
            visibleMessageIds: {appended.messages.last.id},
          );
          final routed = StudioRecallRouting(
            studio.diagnostics.memoryCoverage,
            null,
            const [],
          ).observe(const []);
          final observed = routed?['memoryDecisions'] as Map;
          expect(observed['mode'], 'studio');
          final studioRow = (observed['entryDecisions'] as List).single as Map;
          expect(
            studioRow['decision'],
            studioAllowed ? 'packed' : 'knowledge_excluded',
          );
          expect(studioRow['digest'], ordinaryRow['digest']);
          expect(observed['deniedSpeech'], studioAllowed ? 0 : 1);
          expect(
            observed['viewpoint'],
            !links
                ? 'links_filter_inactive'
                : npc.isNotEmpty
                ? 'manual'
                : present.isEmpty
                ? 'character_fallback'
                : focus.isEmpty
                ? 'ledger_all_present'
                : focus.trim() == 'bob'
                ? 'ledger_present_focus'
                : 'ledger_unresolved_focus_all_present',
          );
          expect(
            studio.join(StudioContextSlot.recalledMessages),
            contains('sapphire'),
          );
          expect(
            [
              ...studio.dynamicContext,
              ...studio.history,
            ].map((m) => m.content).join().contains('ORCHID'),
            studioAllowed,
          );
          expect(
            ordinary.messages.map((m) => m.content).join().contains('ORCHID'),
            allowed,
          );
        }
        final fast = await builder.collectInputs(
          charId: cid,
          session: appended,
        );
        expect(fast.summaryContent != null, allowed);
        expect(fast.memoryEntries.isNotEmpty, allowed);
        final prefetched = await builder.buildFromPreFetched(
          charId: cid,
          session: appended,
          character: character,
          chatApi: api,
          preset: null,
          persona: null,
          lorebooks: const [],
          summaryContent: 'ORCHID',
          recalledMessagesContent: 'ORCHID',
          memoryContent: 'ORCHID',
        );
        expect(prefetched.summaryContent != null, allowed);
        expect(prefetched.recalledMessagesContent != null, allowed);
        expect(prefetched.memoryContent != null, allowed);
        for (final projected in [fast.history, prefetched.history]) {
          expect(projected.map((m) => m.id).contains('message-1'), allowed);
        }
        expect((await chats.getById(sid))!.messages, appended.messages);
        expect(await summary.getSummary(sid), 'Aggregate ORCHID');
        if (present == 'Karl' && npc.isEmpty) {
          // A later committed scene must not change the historical audience.
          await snapshots.upsert(
            snapshot.copyWith(
              messageId: appended.messages.last.id,
              createdAt: tick + 2,
              trackers: [scene('present_entities', 'Bob')],
            ),
          );
          final historical = await builder.collectGenerationContext(
            charId: cid,
            session: appended,
            apiConfigOverride: api,
            skipVectorSearch: true,
            includeEffectiveCanon: true,
            excludeSnapshotMessageId: appended.messages.last.id,
          );
          expect(
            historical.history.map((m) => m.id),
            appended.messages
                .take(appended.messages.length - 1)
                .where((m) => m.id != 'message-1')
                .map((m) => m.id),
          );
          expect(
            (await builder.collectInputs(
              charId: cid,
              session: appended,
            )).memoryEntries,
            isNotEmpty,
          );
          await snapshots.deleteForMessage(sid, appended.messages.last.id);
        }
      }
    },
  );

  test(
    'Ledger cannot reopen denied speech; later acquisition is independent and historical',
    () async {
      SharedPreferences.setMockInitialValues({});
      const sid = 'session-1';
      const cid = 'character-1';
      const claim =
          'Alice told Bob in Elvish: ORCHID. Karl did not understand.';
      final (entry, history) = await seed(
        content: claim,
        raw: 'DENIED_DIALOGUE',
        insertSession: false,
      );
      const later = ChatMessage(
        id: 'later',
        role: 'assistant',
        content: 'Karl reads the register.',
      );
      final session = ChatSession(
        id: sid,
        characterId: cid,
        sessionIndex: 0,
        messages: [...history, later],
      );
      await ChatRepo(db).insertIfAbsent(session);
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      await container
          .read(characterRepoProvider)
          .put(const Character(id: cid, name: 'Karl'));
      final books = container.read(memoryBookRepoProvider);
      await books.updateSettings(
        sid,
        const MemoryBookSettings(memoryMode: 'memory_links'),
      );
      await acceptLinkedEvents(entry, speech: true);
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
      const fact = CharacterKnowledgeFact(
        id: 'denied',
        chatSessionId: sid,
        knowerKey: 'karl',
        knowerName: 'Karl',
        subjectKey: 'vault',
        subjectName: 'Vault',
        factClass: CharacterKnowledgeFactClass.knowledge,
        predicate: 'knows',
        object: claim,
        epistemicState: CharacterKnowledgeEpistemicState.confirmed,
        sourceMessageId: 'message-1',
        sourceSwipeId: 2,
        sourceAgentSwipeId: 3,
      );
      final facts = CharacterKnowledgeFactRepo(db);
      Future<void> write(CharacterKnowledgeFact f) async {
        await facts.insertTentative(f);
        await facts.activateAnchor(
          sessionId: sid,
          messageId: f.sourceMessageId,
          swipeId: f.sourceSwipeId,
          agentSwipeId: f.sourceAgentSwipeId,
        );
      }

      await write(fact);
      await TrackerSnapshotRepo(db).upsert(
        TrackerSnapshot(
          sessionId: sid,
          messageId: 'message-1',
          swipeId: 2,
          agentSwipeId: 3,
          createdAt: 1,
          committed: true,
          trackers: [
            Tracker(
              sessionId: sid,
              scope: 'ledger',
              name: 'scene.immediate_thread',
              value: 'DENIED_TRACKER',
              provenance: buildLedgerProvenance(
                messageId: 'message-1',
                swipeId: 2,
                agentSwipeId: 3,
              ),
            ),
          ],
        ),
      );
      Future<void> check({
        bool learned = false,
        bool historical = false,
      }) async {
        final inputs = await builder.collectGenerationContext(
          charId: cid,
          session: session,
          includeEffectiveCanon: true,
          skipVectorSearch: true,
          apiConfigOverride: const ApiConfig(id: 'api'),
          excludeSnapshotMessageId: historical ? later.id : null,
        );
        final projection = inputs.effectiveCanonProjection!;
        expect(
          projection.facts.map((f) => f.id),
          learned ? ['independent'] : isEmpty,
        );
        expect(
          jsonEncode(projection.toJson()),
          isNot(contains('DENIED_TRACKER')),
        );
        expect(inputs.history.map((m) => m.id), isNot(contains('message-1')));
        final ordinary = buildPrompt(
          PromptPayload.fromGenerationContext(inputs, preset: null),
        );
        final rendered = ordinary.messages.map((m) => m.content).join();
        expect(rendered.contains(claim), learned);
        expect(rendered, isNot(contains('DENIED_')));
        final studio = const StudioContextPreparer().prepare(
          inputs: inputs,
          visibleMessageIds: const {},
        );
        expect(
          studio.join(StudioContextSlot.characterKnowledge).contains(claim),
          learned,
        );
        if (learned) {
          expect(
            studio.join(StudioContextSlot.characterKnowledge),
            contains('heard_claim'),
          );
        }
      }

      await check();
      await write(
        fact.copyWith(
          id: 'independent',
          sourceMessageId: 'later',
          sourceSwipeId: 0,
          sourceAgentSwipeId: 0,
          epistemicState: CharacterKnowledgeEpistemicState.heardClaim,
          predicate: 'was told',
        ),
      );
      await check(learned: true);
      await check(historical: true);
      await books.updateSettings(
        sid,
        const MemoryBookSettings(
          memoryMode: 'memory_links',
          knowledgeViewpoint: 'Bob',
        ),
      );
      await write(
        fact.copyWith(id: 'bob', knowerName: 'Bob', knowerKey: 'bob'),
      );
      final inputs = await builder.collectGenerationContext(
        charId: cid,
        session: session,
        includeEffectiveCanon: true,
        skipVectorSearch: true,
        apiConfigOverride: const ApiConfig(id: 'api'),
      );
      final studio = const StudioContextPreparer().prepare(
        inputs: inputs,
        visibleMessageIds: const {},
      );
      final text = studio.dynamicContext.map((m) => m.content).join();
      expect(text, contains('Accepted event'));
      expect(text, contains('Same statement'));
      expect(claim.allMatches(text), hasLength(1));
      expect(inputs.memorySelection!.entries.single.content, claim);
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
