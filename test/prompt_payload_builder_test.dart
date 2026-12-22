import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/embedding_repo.dart';
import 'package:glaze_flutter/core/llm/embedding_service.dart';
import 'package:glaze_flutter/core/llm/memory_injection_service.dart';
import 'package:glaze_flutter/core/llm/message_recall_service.dart';
import 'package:glaze_flutter/core/llm/message_recall_compute.dart';
import 'package:glaze_flutter/core/state/lorebook_embedding_provider.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';
import 'package:glaze_flutter/core/llm/prompt_payload_builder.dart';
import 'package:glaze_flutter/core/llm/prompt_inputs_collector.dart';
import 'package:glaze_flutter/core/llm/prompt_builder.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/tracker.dart';
import 'package:glaze_flutter/core/models/tracker_snapshot.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_snapshot_repo.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/state/memory_settings_provider.dart';

class _RecallEmbedder extends EmbeddingService {
  @override
  Future<List<EmbeddingChunk>> getEmbeddingsWithChunks(
    List<String> texts,
    EmbeddingConfig config, {
    cancelToken,
    captureContext,
  }) async => [
    EmbeddingChunk(text: texts.single, vector: [1, 0]),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final duplicate in [false, true]) {
    test(
      duplicate
          ? 'fresh indexed send rejects ambiguous evidence IDs'
          : 'fresh indexed send reads verified continuity outside the query tail',
      () async {
        SharedPreferences.setMockInitialValues({});
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final embeddings = EmbeddingRepo(db);
        var usedIndexedPreparation = false;
        final container = ProviderContainer(
          overrides: [
            appDbProvider.overrideWithValue(db),
            embeddingConfigProvider.overrideWithValue(
              const EmbeddingConfig(endpoint: 'test'),
            ),
            messageRecallServiceProvider.overrideWithValue(
              MessageRecallService(
                embeddings,
                _RecallEmbedder(),
                prepare: (input) {
                  usedIndexedPreparation =
                      input.requireSourceIds && input.sources == null;
                  return prepareRecallInIsolate(input);
                },
              ),
            ),
          ],
        );
        addTearDown(() async {
          container.dispose();
          await db.close();
        });
        final provider = Provider((ref) {
          Future<void> initialize() async {}
          Future<List<ChatMessage>> inject({
            required String sessionId,
            required List<ChatMessage> messages,
          }) async => messages;
          List<RuntimePromptBlock> blocks(String _) => const [];
          return PromptPayloadBuilder(
            ref,
            inputsCollector: PromptInputsCollector(
              ref,
              initializeApiConfigs: initialize,
              readActiveApiConfig: () => null,
              injectHistory: inject,
              readRuntimePromptBlocks: blocks,
            ),
            initializeApiConfigs: initialize,
            readActiveApiConfig: () => null,
            injectHistory: inject,
            readRuntimePromptBlocks: blocks,
          );
        });
        await container
            .read(characterRepoProvider)
            .put(const Character(id: 'c', name: 'Alice'));
        final chats = container.read(chatRepoProvider);
        const text = 'Alice locked the observatory and hid the silver key.';
        await chats.insertIfAbsent(
          ChatSession(
            id: 's',
            characterId: 'c',
            sessionIndex: 0,
            messages: [
              const ChatMessage(
                id: 'question',
                role: 'user',
                content: 'What did Alice do?',
                time: '09:30',
              ),
              const ChatMessage(
                id: 'evidence',
                role: 'assistant',
                content: text,
                time: '09:35',
              ),
              if (duplicate)
                const ChatMessage(
                  id: 'evidence',
                  role: 'assistant',
                  content: text,
                  time: '09:40',
                ),
              for (var i = 0; i < 10; i++)
                ChatMessage(
                  id: 'recent-$i',
                  role: 'user',
                  content: 'Recent scene $i',
                ),
            ],
          ),
        );
        await embeddings.putEmbeddingVector(
          entryId: 'old',
          sourceType: 'chat_message',
          sourceId: 's',
          vectors: [
            [1, 0],
          ],
          textHash: computeHash('assistant: $text'),
          retrievalMetadata: {
            'messageIds': ['evidence'],
            'chunks': [
              {'index': 0, 'text': 'assistant: $text'},
            ],
          },
        );
        final session = (await chats.appendUserMessageAndClearDraft(
          sessionId: 's',
          message: const ChatMessage(
            id: 'current',
            role: 'user',
            content: 'Alice locked the observatory and hid the silver key.',
          ),
          updatedAt: 1,
        ))!;
        final inputs = await container
            .read(provider)
            .collectGenerationContext(
              charId: 'c',
              session: session,
              apiConfigOverride: const ApiConfig(id: 'api'),
              skipVectorSearch: true,
            );
        expect(usedIndexedPreparation, isTrue);
        if (duplicate) {
          expect(inputs.recalledMessageChunks, isEmpty);
          return;
        }
        expect(inputs.recalledMessageChunks.single.messageIds, [
          'question',
          'evidence',
        ]);
        expect(
          inputs.recalledMessageChunks.single.ledgerRange,
          '09:30 -> 09:35',
        );
      },
      skip: !const bool.fromEnvironment('ASTORIA_INDEXED_RECALL_DB_READS'),
    );
  }

  test(
    'buildFromPreFetched never bypasses effective-canon resolution with legacy graph state',
    () async {
      SharedPreferences.setMockInitialValues({});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final container = ProviderContainer(
        overrides: [appDbProvider.overrideWithValue(db)],
      );
      addTearDown(container.dispose);
      addTearDown(db.close);
      var loadCount = 0;
      final builderProvider = Provider((ref) {
        Future<void> initializeApiConfigs() async {}
        Future<List<ChatMessage>> injectHistory({
          required String sessionId,
          required List<ChatMessage> messages,
        }) async => messages;
        List<RuntimePromptBlock> readRuntimePromptBlocks(String sessionId) =>
            const [];
        final inputsCollector = PromptInputsCollector(
          ref,
          initializeApiConfigs: initializeApiConfigs,
          readActiveApiConfig: () => null,
          injectHistory: injectHistory,
          readRuntimePromptBlocks: readRuntimePromptBlocks,
        );
        return PromptPayloadBuilder(
          ref,
          inputsCollector: inputsCollector,
          initializeApiConfigs: initializeApiConfigs,
          readActiveApiConfig: () => null,
          injectHistory: injectHistory,
          readRuntimePromptBlocks: readRuntimePromptBlocks,
          loadEffectiveLedgerTrackers: (sessionId) async {
            loadCount++;
            return [
              Tracker(
                sessionId: sessionId,
                name: 'world:weather',
                value: 'rain',
                scope: 'ledger',
              ),
              Tracker(
                sessionId: sessionId,
                name: 'arc:escape.status',
                value: 'active',
                scope: 'ledger',
              ),
              Tracker(
                sessionId: sessionId,
                name: 'arc:escape.title',
                value: 'Escape',
                scope: 'ledger',
              ),
            ];
          },
        );
      });
      final builder = container.read(builderProvider);
      await container
          .read(characterRepoProvider)
          .put(const Character(id: 'c1', name: 'Character'));

      for (final (mode, expectedArc) in [
        ('balanced', false),
        ('fast', false),
      ]) {
        await container
            .read(memoryGlobalSettingsProvider.notifier)
            .save(MemoryGlobalSettings(memoryMode: mode));
        final callsBeforeBuild = loadCount;

        final payload = await builder.buildFromPreFetched(
          charId: 'c1',
          session: const ChatSession(
            id: 's1',
            characterId: 'c1',
            sessionIndex: 0,
          ),
          character: const Character(id: 'c1', name: 'Character'),
          chatApi: const ApiConfig(id: 'api'),
          preset: null,
          persona: null,
          lorebooks: const [],
        );

        expect(loadCount - callsBeforeBuild, 0, reason: mode);
        expect(payload.studioSessionStateContent, isNull, reason: mode);
        expect(payload.arcContent != null, expectedArc, reason: mode);
      }

      await container
          .read(memoryGlobalSettingsProvider.notifier)
          .save(const MemoryGlobalSettings(enabled: false));
      final callsBeforeGlobalDisable = loadCount;
      final globallyDisabledPayload = await builder.buildFromPreFetched(
        charId: 'c1',
        session: const ChatSession(
          id: 's1',
          characterId: 'c1',
          sessionIndex: 0,
        ),
        character: const Character(id: 'c1', name: 'Character'),
        chatApi: const ApiConfig(id: 'api'),
        preset: null,
        persona: null,
        lorebooks: const [],
      );

      expect(loadCount, callsBeforeGlobalDisable);
      expect(globallyDisabledPayload.studioSessionStateContent, isNull);
      expect(globallyDisabledPayload.arcContent, isNull);
      expect(globallyDisabledPayload.entitiesContent, isNull);

      await container
          .read(memoryGlobalSettingsProvider.notifier)
          .save(const MemoryGlobalSettings());
      await container
          .read(memoryBookRepoProvider)
          .put(
            const MemoryBook(
              id: 'memorybook_s1',
              sessionId: 's1',
              settings: MemoryBookSettings(enabled: false),
            ),
          );
      final callsBeforeBookDisable = loadCount;
      final bookDisabledPayload = await builder.buildFromPreFetched(
        charId: 'c1',
        session: const ChatSession(
          id: 's1',
          characterId: 'c1',
          sessionIndex: 0,
        ),
        character: const Character(id: 'c1', name: 'Character'),
        chatApi: const ApiConfig(id: 'api'),
        preset: null,
        persona: null,
        lorebooks: const [],
      );

      expect(loadCount, callsBeforeBookDisable);
      expect(bookDisabledPayload.studioSessionStateContent, isNull);
      expect(bookDisabledPayload.arcContent, isNull);
      expect(bookDisabledPayload.entitiesContent, isNull);

      const session = ChatSession(
        id: 's1',
        characterId: 'c1',
        sessionIndex: 0,
        messages: [
          ChatMessage(id: 'before', role: 'assistant', content: 'Before'),
          ChatMessage(id: 'question', role: 'user', content: 'Question'),
          ChatMessage(id: 'target', role: 'assistant', content: 'Target'),
          ChatMessage(
            id: 'future',
            role: 'assistant',
            content: 'Future secret',
          ),
        ],
      );
      await container.read(chatRepoProvider).put(session);
      // A user message cannot supply a committed Ledger clock.
      for (final (messageId, day) in [
        ('before', '12'),
        ('question', '24'),
        ('future', '37'),
      ]) {
        await TrackerSnapshotRepo(db).upsert(
          TrackerSnapshot(
            sessionId: 's1',
            messageId: messageId,
            swipeId: 0,
            agentSwipeId: 0,
            committed: true,
            trackers: [
              Tracker(
                sessionId: 's1',
                name: 'world:day',
                value: day,
                scope: 'ledger',
              ),
            ],
          ),
        );
      }
      final historical = await builder.collectGenerationContext(
        charId: 'c1',
        session: session,
        apiConfigOverride: const ApiConfig(id: 'api'),
        excludeSnapshotMessageId: 'target',
        allowRemoteRetrieval: false,
      );
      expect(historical.history.map((message) => message.id), [
        'before',
        'question',
      ]);
      expect(historical.gameDay, isNull);
      final studio = await builder.collectGenerationContext(
        charId: 'c1',
        session: session,
        apiConfigOverride: const ApiConfig(id: 'api'),
        excludeSnapshotMessageId: 'target',
        allowRemoteRetrieval: false,
        includeEffectiveCanon: true,
      );
      expect(studio.gameDay, '12');
      expect(historical.summaryContent, isNull);
      expect(historical.entitiesContent, isNull);
      expect(historical.studioSessionStateContent, isNull);
    },
  );
}
