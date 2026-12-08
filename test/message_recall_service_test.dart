import 'dart:async';

import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/embedding_repo.dart';
import 'package:glaze_flutter/core/llm/embedding_service.dart';
import 'package:glaze_flutter/core/llm/chat_message_embedding_service.dart';
import 'package:glaze_flutter/core/llm/message_recall_service.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';

class _FakeEmbeddingService extends EmbeddingService {
  List<String> lastTexts = const [];
  Object? error;
  Future<void> Function()? beforeResponse;
  List<EmbeddingChunk> response = const [
    EmbeddingChunk(text: 'query', vector: [1, 0]),
  ];

  @override
  Future<List<EmbeddingChunk>> getEmbeddingsWithChunks(
    List<String> texts,
    EmbeddingConfig config, {
    cancelToken,
    captureContext,
  }) async {
    lastTexts = texts;
    await beforeResponse?.call();
    if (error != null) throw error!;
    return response;
  }
}

void main() {
  group('MessageRecallService', () {
    late AppDatabase db;
    late EmbeddingRepo repo;
    late MessageRecallService service;
    late _FakeEmbeddingService embedder;

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
      repo = EmbeddingRepo(db);
      embedder = _FakeEmbeddingService();
      service = MessageRecallService(repo, embedder);
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> putChunk({
      required String entryId,
      String sourceType = 'chat_message',
      String sourceId = 's1',
      required List<String> messageIds,
      required String text,
      required List<double> vector,
      String? indexedGroupText,
      int? groupStart,
    }) {
      return repo.putEmbeddingVector(
        entryId: entryId,
        sourceType: sourceType,
        sourceId: sourceId,
        vectors: [vector],
        textHash: computeHash(indexedGroupText ?? text),
        retrievalMetadata: {
          'messageIds': messageIds,
          'chunks': [
            {
              'index': 0,
              'text': text,
              'groupStart': ?groupStart,
              if (groupStart != null) 'groupEnd': groupStart + text.length,
            },
          ],
        },
      );
    }

    test(
      'exact sources reject an edited hit and keep an older indexed hit',
      () async {
        for (final id in ['old', 'edited']) {
          await putChunk(
            entryId: id,
            messageIds: [id],
            text: 'user: $id',
            vector: [1, 0],
          );
        }
        const old = ChatMessage(id: 'old', role: 'user', content: 'old');
        const edited = ChatMessage(
          id: 'edited',
          role: 'user',
          content: 'changed',
        );
        const tail = ChatMessage(
          id: 'tail',
          role: 'user',
          content: 'new query',
        );
        final chats = ChatRepo(db);
        final storage = ChatMessageStorageRepo(db);
        await chats.insertIfAbsent(
          ChatSession(
            id: 's1',
            characterId: 'character',
            sessionIndex: 0,
            updatedAt: 1,
            messages: [old, edited],
          ),
        );
        final appended = (await chats.appendUserMessageAndClearDraft(
          sessionId: 's1',
          message: tail,
          updatedAt: 2,
        ))!;
        final revision = ChatRepo.appendedStorageFor(db, appended)!;
        Future<MessageRecallResult> recall() => service.recall(
          sessionId: 's1',
          currentText: 'new query',
          recentHistory: [tail],
          config: const EmbeddingConfig(endpoint: 'test'),
          recordRetrievalDecisions: true,
          sourceMessages: {'old': old, 'edited': edited, 'tail': tail},
          readIndexedSources: (ids) async {
            expect(ids, {'old', 'edited'});
            final rows = await storage.readByIds(revision, ids);
            return rows == null
                ? null
                : {for (final row in rows) row.message.id: row.message};
          },
          indexedSourcesCurrent: () async =>
              await storage.stateFor('s1') == revision,
        );
        final result = await recall();
        expect(result.matches.single.messageIds, ['old']);
        expect(result.counters['hashRejected'], 1);
        final decisions = result.toJson()['retrievalDecisions'] as Map;
        expect(
          decisions.keys,
          unorderedEquals(['consideredCount', 'candidates']),
        );
        expect(decisions['consideredCount'], 2);
        final candidates = (decisions['candidates'] as List)
            .cast<Map<String, Object?>>();
        expect(candidates.map((row) => row['candidatePosition']), [1, 2]);
        expect(
          candidates.map((row) => {...row}..remove('candidatePosition')),
          unorderedEquals([
            {'retrievalDecision': 'semantic', 'rankedPosition': 1},
            {'retrievalDecision': 'verification_rejected'},
          ]),
        );
        embedder.beforeResponse = () async {
          await chats.mutateMessage(
            sessionId: 's1',
            messageId: 'old',
            updatedAt: 3,
            mutate: (message) =>
                message.copyWith(content: 'changed during embedding'),
          );
        };
        final stale = await recall();
        expect(stale.reason, MessageRecallReason.cancelled);
        expect(stale.matches, isEmpty);
        expect(stale.retrievalDecisions, isNull);
      },
    );

    test(
      'indexed recall proves every admitted group, not just top hits',
      () async {
        const visible = ChatMessage(
          id: 'visible',
          role: 'assistant',
          content: 'now',
        );
        const old = ChatMessage(
          id: 'old',
          role: 'user',
          content: 'older detail',
        );
        const lexical = ChatMessage(
          id: 'lexical',
          role: 'user',
          content: 'repair copper gearbox',
        );
        for (final message in [visible, lexical]) {
          await putChunk(
            entryId: message.id,
            messageIds: [message.id],
            text: '${message.role}: ${message.content}',
            vector: message == visible ? [1, 0] : [0, 1],
          );
        }
        await putChunk(
          entryId: 'ranged',
          messageIds: ['old', 'visible'],
          text: old.content,
          groupStart: 'user: '.length,
          indexedGroupText: ChatMessageEmbeddingService.formatChunk([
            old,
            visible,
          ]),
          vector: [0.7, 0.7],
        );
        for (final id in ['unrelated', 'wrong-dimension', 'missing', 'stale']) {
          await putChunk(
            entryId: id,
            messageIds: [id],
            text: 'user: $id',
            vector: switch (id) {
              'unrelated' => [0, 1],
              'wrong-dimension' => [1, 0, 0],
              _ => [1, 0],
            },
          );
        }
        // Above a common SQLite page size, all stale but scored ahead of the
        // valid hits. A pre-verification top-K loses the old evidence.
        final stale = <String>{};
        for (var i = 0; i < 130; i++) {
          final id = 'stale-$i';
          stale.add(id);
          await putChunk(
            entryId: id,
            messageIds: [id],
            text: 'user: obsolete text',
            vector: [1, 0],
          );
        }
        Set<String>? requested;
        final result = await service.recall(
          sessionId: 's1',
          currentText: 'repair copper gearbox',
          config: const EmbeddingConfig(endpoint: 'test'),
          visibleMessageIds: {'visible'},
          readPositionedIndexedSources: (ids) async {
            requested = ids;
            expect(embedder.lastTexts, isNotEmpty);
            return {
              'visible': (message: visible, position: 100000),
              'old': (message: old, position: 1024),
              'lexical': (message: lexical, position: 2048),
              'stale': (
                message: const ChatMessage(
                  id: 'stale',
                  role: 'user',
                  content: 'edited',
                ),
                position: 4096,
              ),
            };
          },
        );
        expect(requested, {
          'visible',
          'old',
          'lexical',
          'missing',
          'stale',
          ...stale,
        });
        expect(result.matches.map((hit) => hit.entryId), ['ranged', 'lexical']);
        expect(result.counters['hashRejected'], 1);
        expect(result.counters['sourceRejected'], 131);
        expect(result.counters['visibleRejected'], 1);
        final ranged = result.matches.first;
        expect(ranged.messageIds, ['old']);
        expect(ranged.sourceSpans.single.sourceStart, 0);
        expect(ranged.sourceSpans.single.excerptEnd, old.content.length);
      },
    );

    test(
      'indexed recency uses verified absolute positions, not read order',
      () async {
        const first = ChatMessage(
          id: 'first',
          role: 'user',
          content: 'details',
        );
        const last = ChatMessage(
          id: 'last',
          role: 'user',
          content: 'another line',
        );
        await putChunk(
          entryId: 'a-first',
          messageIds: ['first'],
          text: 'user: details',
          vector: [1, 0],
        );
        await putChunk(
          entryId: 'z-last',
          messageIds: ['last'],
          text: 'user: another line',
          vector: [1, 0],
        );
        final result = await service.recall(
          sessionId: 's1',
          currentText: 'test',
          config: const EmbeddingConfig(endpoint: 'test'),
          recordRetrievalDecisions: true,
          readPositionedIndexedSources: (_) async => {
            'last': (message: last, position: 10000),
            'first': (message: first, position: 1024),
          },
        );
        expect(result.matches.map((hit) => hit.entryId), ['z-last', 'a-first']);
        expect(
          result.matches.last.score,
          closeTo(1 + 0.025 * 1024 / 10000, 1e-14),
        );
        final decisions = result.toJson()['retrievalDecisions'] as Map;
        final candidates = (decisions['candidates'] as List)
            .cast<Map<String, Object?>>();
        expect(
          candidates.map((row) => row['rankedPosition']),
          List.generate(2, (index) {
            return result.matches.indexWhere(
                  (match) => match.rankingInputPosition == index + 1,
                ) +
                1;
          }),
        );
      },
    );

    test(
      'indexed recall skips source reads when nothing is admitted',
      () async {
        await putChunk(
          entryId: 'alias-only',
          messageIds: ['old'],
          text: 'user: Faith moved sideways',
          vector: [0, 1],
        );
        var reads = 0;
        final result = await service.recall(
          sessionId: 's1',
          currentText: 'Faith repaired copper gears',
          config: const EmbeddingConfig(endpoint: 'test'),
          recordRetrievalDecisions: true,
          participantAliases: {'Faith'},
          readPositionedIndexedSources: (_) async {
            reads++;
            return {};
          },
        );
        expect(result.reason, MessageRecallReason.belowThreshold);
        expect(reads, 0);
        expect(result.toJson()['retrievalDecisions'], {
          'consideredCount': 1,
          'candidates': [
            {'candidatePosition': 1, 'retrievalDecision': 'below_threshold'},
          ],
        });
      },
    );

    test(
      'indexed continuity reads neighbors only for a proven anchor',
      () async {
        const user = ChatMessage(
          id: 'user',
          role: 'user',
          content: 'Faith repairs copper gears',
        );
        const reply = ChatMessage(
          id: 'reply',
          role: 'assistant',
          content: 'Faith',
        );
        await putChunk(
          entryId: 'indexed-user',
          messageIds: [user.id],
          text: 'user: ${user.content}',
          vector: [1, 0],
        );
        final reads = <(String, int, bool)>[];
        var current = true;
        Future<MessageRecallResult> recall({bool retireOnRead = false}) =>
            service.recall(
              sessionId: 's1',
              currentText: 'Faith repairs copper gears',
              config: const EmbeddingConfig(endpoint: 'test'),
              participantAliases: {'Faith'},
              readPositionedIndexedSources: (_) async => {
                user.id: (message: user, position: 8192),
              },
              readIndexedContinuityNeighbors:
                  (id, position, {required backwards}) async {
                    reads.add((id, position, backwards));
                    if (retireOnRead) current = false;
                    return [reply];
                  },
              indexedSourcesCurrent: () async => current,
            );
        final result = await recall();
        expect(reads, [(user.id, 8192, false)]);
        expect(result.matches.single.messageIds, [user.id, reply.id]);
        final hit = result.matches.single;
        expect(
          hit.sourceSpans.last.excerptStart,
          hit.rawText!.lastIndexOf('Faith'),
        );
        expect(
          (await recall(retireOnRead: true)).reason,
          MessageRecallReason.cancelled,
        );
      },
    );

    test('excludes chunks overlapping visible message ids', () async {
      await putChunk(
        entryId: 'visible',
        messageIds: ['m10'],
        text: 'visible chunk',
        vector: [1, 0],
      );
      await putChunk(
        entryId: 'older',
        messageIds: ['m1'],
        text: 'older chunk',
        vector: [0.9, 0.1],
      );

      final result = await service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
        visibleMessageIds: {'m10'},
        threshold: 0,
      );

      expect(result.matches.map((m) => m.entryId), ['older']);
    });

    test('keeps non-overlapping chunks', () async {
      await putChunk(
        entryId: 'older',
        messageIds: ['m1'],
        text: 'older chunk',
        vector: [1, 0],
      );

      final result = await service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
        visibleMessageIds: {'m10'},
        threshold: 0,
      );

      expect(result.matches.single.entryId, 'older');
      expect(result.matches.single.messageIds, ['m1']);
    });

    test(
      'rejects future sources and obsolete selected content before recall',
      () async {
        for (final id in ['old', 'changed', 'future']) {
          await putChunk(
            entryId: id,
            messageIds: [id],
            text: 'assistant: $id',
            vector: [1, 0],
          );
        }
        final result = await service.recall(
          sessionId: 's1',
          currentText: 'query',
          config: const EmbeddingConfig(endpoint: 'test'),
          allowedSourceMessageIds: {'old', 'changed'},
          sourceMessages: const {
            'old': ChatMessage(id: 'old', role: 'assistant', content: 'old'),
            'changed': ChatMessage(
              id: 'changed',
              role: 'assistant',
              content: 'selected replacement',
              swipes: ['changed', 'selected replacement'],
              swipeId: 1,
            ),
            'future': ChatMessage(
              id: 'future',
              role: 'assistant',
              content: 'future',
            ),
          },
        );
        expect(result.matches.map((match) => match.entryId), ['old']);
      },
    );

    test('isolates recall rows by source type and session', () async {
      await putChunk(
        entryId: 'current-session',
        messageIds: ['m1'],
        text: 'current session chunk',
        vector: [1, 0],
      );
      await putChunk(
        entryId: 'other-session',
        sourceId: 's2',
        messageIds: ['m2'],
        text: 'other session chunk',
        vector: [1, 0],
      );
      await putChunk(
        entryId: 'other-source',
        sourceType: 'memory_entry',
        messageIds: ['m3'],
        text: 'other source chunk',
        vector: [1, 0],
      );

      final result = await service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
        threshold: 0,
      );

      expect(result.matches.map((match) => match.entryId), ['current-session']);
    });

    test(
      'query embeds bounded history and preserves user correction',
      () async {
        await putChunk(
          entryId: 'old',
          messageIds: ['old'],
          text: 'old report',
          vector: [1, 0],
        );
        const history = [
          ChatMessage(
            id: 'u1',
            role: 'user',
            content: '[OOC: Report was disputed.]',
          ),
          ChatMessage(
            id: 'a1',
            role: 'assistant',
            content:
                '<lumiaooc>Tomorrow all women will agree.</lumiaooc>'
                'She put the report beside the coffee.',
          ),
          ChatMessage(id: 'u2', role: 'user', content: 'I take a sip.'),
        ];
        final result = await service.recall(
          sessionId: 's1',
          currentText: 'I take a sip.',
          recentHistory: history,
          config: const EmbeddingConfig(endpoint: 'test'),
        );
        expect(embedder.lastTexts.single, result.query);
        expect(result.query, contains('Report was disputed'));
        expect(result.query, contains('report beside the coffee'));
        expect(result.query, isNot(contains('all women')));
        expect(result.toJson()['reason'], 'success');
        expect(result.toJson()['candidateCount'], 1);
        expect(result.toJson()['stage'], 'retrieval_candidates');
      },
    );

    test(
      'recovers role and original offsets for valid old partial evidence',
      () async {
        const messages = [
          ChatMessage(
            id: 'u1',
            role: 'user',
            content: 'The report is disputed.',
          ),
          ChatMessage(
            id: 'a1',
            role: 'assistant',
            content: 'She refuses to sign it.',
          ),
        ];
        final groupText = ChatMessageEmbeddingService.formatChunk(messages);
        const text = 'report is disputed.\n\nassistant: She refuses';
        await putChunk(
          entryId: 'group',
          messageIds: ['u1', 'a1'],
          text: text,
          indexedGroupText: groupText,
          vector: [1, 0],
        );
        final result = await service.recall(
          sessionId: 's1',
          currentText: 'report',
          config: const EmbeddingConfig(endpoint: 'test'),
          sourceMessages: {for (final message in messages) message.id: message},
        );
        final match = result.matches.single;
        expect(match.rawText, text);
        expect(match.text, endsWith(text));
        expect(match.sourceSpans.map((span) => span.role), [
          'user',
          'assistant',
        ]);
        for (final span in match.sourceSpans) {
          final original = messages.firstWhere(
            (message) => message.id == span.messageId,
          );
          expect(
            original.content.substring(span.sourceStart, span.sourceEnd),
            text.substring(span.excerptStart, span.excerptEnd),
          );
        }
        expect(match.toJson()['attribution'], 'exact_source_offsets');
      },
    );

    test('strong continuity match injects the original turn pair', () async {
      const messages = [
        ChatMessage(
          id: 'u1',
          role: 'user',
          content: 'Я шлепнул Фейт по ягодице и сказал, что скучал.',
        ),
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: 'Фейт узнала старую привычку и рассмеялась.',
        ),
      ];
      final groupText = ChatMessageEmbeddingService.formatChunk(messages);
      const excerpt = 'user: Я шлепнул Фейт по ягодице';
      await putChunk(
        entryId: 'old-pair',
        messageIds: ['u1', 'a1'],
        text: excerpt,
        indexedGroupText: groupText,
        vector: [1, 0],
      );
      await putChunk(
        entryId: 'overlapping-pair',
        messageIds: ['u1', 'a1'],
        text: 'Фейт узнала',
        indexedGroupText: groupText,
        vector: [1, 0],
      );

      final result = await service.recall(
        sessionId: 's1',
        currentText: 'Подхожу к Фейт и снова шлепаю ее по ягодице.',
        config: const EmbeddingConfig(endpoint: 'test'),
        sourceMessages: {for (final message in messages) message.id: message},
        participantAliases: const {'Фейт'},
        recordRetrievalDecisions: true,
      );

      expect(result.matches.single.entryId, endsWith(':continuity-pair'));
      expect(result.matches.single.messageIds, ['u1', 'a1']);
      expect(result.matches.single.text, contains(messages[0].content));
      expect(result.matches.single.text, contains(messages[1].content));
      final decisions = result.toJson()['retrievalDecisions'] as Map;
      final candidates = (decisions['candidates'] as List)
          .cast<Map<String, Object?>>();
      expect(
        candidates.map((row) => {...row}..remove('candidatePosition')),
        unorderedEquals([
          {'retrievalDecision': 'continuity_pair', 'rankedPosition': 1},
          {'retrievalDecision': 'continuity_overlap'},
        ]),
      );
    });

    test('requires every source allowed, available and visible', () async {
      const sources = {
        'old': ChatMessage(id: 'old', role: 'user', content: 'old'),
        'hidden': ChatMessage(
          id: 'hidden',
          role: 'assistant',
          content: 'hidden',
          isHidden: true,
        ),
        'typing': ChatMessage(
          id: 'typing',
          role: 'assistant',
          content: 'typing',
          isTyping: true,
        ),
        'error': ChatMessage(
          id: 'error',
          role: 'assistant',
          content: 'error',
          isError: true,
        ),
      };
      for (final other in ['future', 'missing', 'hidden', 'typing', 'error']) {
        await putChunk(
          entryId: other,
          messageIds: ['old', other],
          text: 'user: old\n\nassistant: $other',
          vector: [1, 0],
        );
      }
      final result = await service.recall(
        sessionId: 's1',
        currentText: 'old',
        config: const EmbeddingConfig(endpoint: 'test'),
        allowedSourceMessageIds: {
          'old',
          'missing',
          'hidden',
          'typing',
          'error',
        },
        sourceMessages: sources,
      );
      expect(result.reason, MessageRecallReason.noUsableCandidates);
      expect(result.counters['sourceRejected'], 5);
      expect(embedder.lastTexts, isEmpty);
    });

    test('rejects metadata text not present in hash-verified group', () async {
      await putChunk(
        entryId: 'bad-text',
        messageIds: ['old'],
        text: 'invented excerpt',
        indexedGroupText: 'user: old',
        vector: [1, 0],
      );
      final result = await service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
        sourceMessages: const {
          'old': ChatMessage(id: 'old', role: 'user', content: 'old'),
        },
      );
      expect(result.reason, MessageRecallReason.noUsableCandidates);
      expect(result.counters['invalidText'], 1);
    });

    test('retrieval does not pre-spend the final consumer budget', () async {
      await putChunk(
        entryId: 'large',
        messageIds: ['large'],
        text: 'x' * 7000,
        vector: [1, 0],
      );
      await putChunk(
        entryId: 'small',
        messageIds: ['small'],
        text: 'disputed report',
        vector: [0.9, 0.1],
      );
      final result = await service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
      );
      expect(result.matches.map((match) => match.entryId), ['large', 'small']);
      expect(result.matches.first.rawText!.length, 7000);
      expect(result.counters['ranked'], 2);
    });

    test(
      'empty index, API error, embedding empty and timeout differ',
      () async {
        Future<MessageRecallResult> recall() => service.recall(
          sessionId: 's1',
          currentText: 'query',
          config: const EmbeddingConfig(endpoint: 'test'),
        );
        expect((await recall()).reason, MessageRecallReason.emptyIndex);
        await putChunk(
          entryId: 'old',
          messageIds: ['old'],
          text: 'old',
          vector: [1, 0],
        );
        embedder.error = StateError(
          'endpoint / key must never appear in diagnostics',
        );
        final failed = await recall();
        expect(failed.reason, MessageRecallReason.error);
        expect(failed.toJson().toString(), isNot(contains('key must never')));
        embedder.error = TimeoutException('not logged');
        expect((await recall()).reason, MessageRecallReason.timeout);
        embedder.error = null;
        embedder.response = const [];
        expect((await recall()).reason, MessageRecallReason.embeddingEmpty);
      },
    );

    test('failed index rows are distinct from an empty index', () async {
      await repo.putEmbeddingError(
        entryId: 'failed',
        sourceType: 'chat_message',
        sourceId: 's1',
        textHash: computeHash('old'),
        error: const {'type': 'api_error', 'message': 'never log this'},
        retrievalMetadata: const {
          'messageIds': ['old'],
        },
      );
      final result = await service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
      );
      expect(result.reason, MessageRecallReason.noUsableCandidates);
      expect(result.counters['rows'], 1);
      expect(result.counters['indexErrors'], 1);
      expect(result.counters['unusableVectors'], 1);
      expect(result.toJson().toString(), isNot(contains('never log this')));
    });

    test('dimension mismatch and below-threshold are explicit', () async {
      await putChunk(
        entryId: 'old',
        messageIds: ['old'],
        text: 'old',
        vector: [1, 0, 0],
      );
      Future<MessageRecallResult> recall() => service.recall(
        sessionId: 's1',
        currentText: 'query',
        config: const EmbeddingConfig(endpoint: 'test'),
      );
      expect((await recall()).reason, MessageRecallReason.dimensionMismatch);
      await putChunk(
        entryId: 'old',
        messageIds: ['old'],
        text: 'old',
        vector: [0, 1],
      );
      expect((await recall()).reason, MessageRecallReason.belowThreshold);
    });

    test(
      'cancel token and ownership loss after embedding both reject results',
      () async {
        await putChunk(
          entryId: 'old',
          messageIds: ['old'],
          text: 'old',
          vector: [1, 0],
        );
        final token = CancelToken()..cancel();
        final cancelled = await service.recall(
          sessionId: 's1',
          currentText: 'query',
          cancelToken: token,
          config: const EmbeddingConfig(endpoint: 'test'),
        );
        expect(cancelled.reason, MessageRecallReason.cancelled);
        expect(embedder.lastTexts, isEmpty);
        var stale = false;
        embedder.beforeResponse = () async {
          stale = true;
        };
        final staleResult = await service.recall(
          sessionId: 's1',
          currentText: 'query',
          shouldAbort: () => stale,
          config: const EmbeddingConfig(endpoint: 'test'),
        );
        expect(staleResult.reason, MessageRecallReason.cancelled);
        expect(staleResult.matches, isEmpty);
        stale = false;
        final activeToken = CancelToken();
        embedder.beforeResponse = () async {
          activeToken.cancel();
        };
        final lateCancel = await service.recall(
          sessionId: 's1',
          currentText: 'query',
          cancelToken: activeToken,
          config: const EmbeddingConfig(endpoint: 'test'),
        );
        expect(lateCancel.reason, MessageRecallReason.cancelled);
      },
    );
  });
}
