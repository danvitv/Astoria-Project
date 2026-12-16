import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

import 'package:glaze_flutter/core/credentials/credential_vault.dart';
import 'package:glaze_flutter/core/credentials/memory_custom_api_credential_owner.dart';
import 'package:glaze_flutter/core/credentials/secret_redaction_coordinator.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/memory_book_repo.dart';
import 'package:glaze_flutter/core/db/repositories/memory_consolidation_job_repo.dart';
import 'package:glaze_flutter/core/db/repositories/memory_consolidation_pack_builder.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_prompt_annotation_loader.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_repo.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_sync_repo.dart';
import 'package:glaze_flutter/core/db/repositories/tracker_repo.dart';
import 'package:glaze_flutter/core/llm/aux_llm_client.dart';
import 'package:glaze_flutter/core/llm/memory_excerpt_selector.dart';
import 'package:glaze_flutter/core/llm/memory_formatting.dart';
import 'package:glaze_flutter/core/llm/memory_selector.dart';
import 'package:glaze_flutter/core/llm/memory_draft_api_source.dart';
import 'package:glaze_flutter/core/llm/memory_consolidation_batch_planner.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/extra_request_parameter.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/memory_book_api_settings.dart';
import 'package:glaze_flutter/core/models/memory_source_manifest.dart';
import 'package:glaze_flutter/core/services/memory_consolidation_acceptance_service.dart';
import 'package:glaze_flutter/core/services/memory_consolidation_batch_service.dart';
import 'package:glaze_flutter/core/services/memory_consolidation_service.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/state/shared_prefs_provider.dart';

import 'credentials/fake_credential_storage.dart';
import 'support/memory_setup/memory_setup_preferences_backing.dart';

const _sessionId = 'batch-consolidation-session';
const _characterId = 'batch-consolidation-character';
const _promise =
    'Mira promised in Elvish to return the brass key. '
    'Lee witnessed the promise and did not understand the speech.';

const _config = ApiConfig(
  id: 'batch-test-api',
  endpoint: 'https://example.invalid/v1/chat/completions',
  apiKey: 'test-only',
  model: 'test-model',
  protocol: 'custom_chat_completion',
);

bool _alwaysCurrent() => true;

/// Deterministic v3 package fixture: one promise and one result event, one
/// `fulfills` link between the two newly proposed events.
class _Transport {
  int calls = 0;
  bool failNext = false;
  String? responseOverride;
  List<Map<String, String>>? lastMessages;
  Future<String> Function(int, Map<String, dynamic>)? respond;

  Future<String> call({
    required AuxApiConfig config,
    required List<Map<String, String>> messages,
    required int maxTokens,
    required double temperature,
    required int timeoutMs,
    CancelToken? cancelToken,
  }) async {
    calls++;
    lastMessages = messages;
    if (respond case final callback?) {
      final prompt = messages.last['content']!;
      return callback(
        calls,
        jsonDecode(prompt.substring(prompt.indexOf('\n') + 1))
            as Map<String, dynamic>,
      );
    }
    if (failNext) {
      failNext = false;
      throw Exception('synthetic transport failure');
    }
    if (responseOverride case final response?) return response;
    final prompt = messages.last['content']!;
    final ids = RegExp(
      r'"proposedEventIds":\["([^"]+)","([^"]+)"\]',
    ).firstMatch(prompt)!;
    final pack = jsonDecode(prompt.substring(prompt.indexOf('\n') + 1)) as Map;
    final firstSource = (pack['sources'] as List).first as Map;
    final secondSource = (pack['sources'] as List)[1] as Map;
    final claims = jsonEncode({
      'version': 1,
      'claims': [
        for (final (kind, value) in [
          ('participant', 'Mira'),
          ('subject', 'brass key'),
          ('witness', 'Lee'),
          ('language', 'Elvish'),
          ('did_not_understand', 'Lee'),
        ])
          {
            'kind': kind,
            'value': value,
            'quote': _promise,
            'sourceFingerprint': firstSource['fingerprint'],
          },
      ],
    });
    return '''
{
  "contract":"memory_event_consolidation",
  "version":3,
  "outcome":"confirmed",
  "events":[
    {"eventId":"${ids.group(1)}","kind":"promise","description":"Mira promised to return the brass key.","state":"open","sourceRefs":[${jsonEncode(firstSource['ref'])}],"boundary":null,"semantics":$claims},
    {"eventId":"${ids.group(2)}","kind":"result","description":"Mira returned the brass key.","state":"completed","sourceRefs":[${jsonEncode(secondSource['ref'])}],"boundary":null,"semantics":null}
  ],
  "links":[{"linkId":"batch-link-1","fromEventId":"${ids.group(1)}","toEventId":"${ids.group(2)}","relation":"fulfills"}],
  "unverifiedSourceRefs":[],
  "unexaminedOpenObligationIds":[]
}''';
  }
}

class _Harness {
  _Harness(
    this.db,
    this.container,
    this.repo,
    this.batch,
    this.jobRepo,
    this.transport,
  );

  final AppDatabase db;
  final ProviderContainer container;
  final MemoryBookRepo repo;
  final MemoryConsolidationBatchService batch;
  final MemoryConsolidationJobRepo jobRepo;
  final _Transport transport;

  Future<int> eventCount() async =>
      (await db.select(db.memoryEventRows).get()).length;

  Future<int> linkCount() async =>
      (await db.select(db.memoryEventLinkRows).get()).length;

  Future<MemoryConsolidationJobRow?> job(String id) => (db.select(
    db.memoryConsolidationJobRows,
  )..where((row) => row.id.equals(id))).getSingleOrNull();

  Future<void> dispose() async {
    container.dispose();
    await db.close();
  }
}

Future<_Harness> _makeHarness({int Function()? clock}) async {
  SharedPreferences.setMockInitialValues({});
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final container = ProviderContainer(
    overrides: [appDbProvider.overrideWithValue(db)],
  );
  addTearDown(() async {
    container.dispose();
    await db.close();
  });
  await container
      .read(chatRepoProvider)
      .put(
        ChatSession(
          id: _sessionId,
          characterId: _characterId,
          sessionIndex: 0,
          messages: [
            for (var i = 1; i <= 2; i++)
              ChatMessage(
                id: 'batch-message-$i',
                role: 'assistant',
                content: i == 1 ? _promise : 'Mira returned the brass key.',
                swipeId: 1,
                agentSwipeId: 2,
                time: '13.04.2026 · RP_Day 3 · 21:54',
              ),
          ],
        ),
      );
  final repo = container.read(memoryBookRepoProvider);
  final transport = _Transport();
  final jobRepo = MemoryConsolidationJobRepo(db, clock: clock);
  final batch = MemoryConsolidationBatchService(
    db: db,
    jobRepo: jobRepo,
    packBuilder: MemoryConsolidationPackBuilder(db),
    service: MemoryConsolidationService(call: transport.call),
    acceptance: MemoryConsolidationAcceptanceService(
      MemoryEventRegistryRepo(db),
    ),
  );
  return _Harness(db, container, repo, batch, jobRepo, transport);
}

Future<MemoryBook> _seedBook(
  _Harness harness, {
  int count = 2,
  int contentSize = 0,
  String originSessionId = _sessionId,
}) async {
  final entries = <MemoryEntry>[];
  final messages = <ChatMessage>[];
  for (var i = 1; i <= count; i++) {
    final messageId = 'batch-message-$i';
    final entryId = originSessionId == _sessionId
        ? 'batch-entry-$i'
        : 'batch-entry-$i@$_sessionId';
    final baseContent = i == 1
        ? _promise
        : (i == 2
              ? 'Mira returned the brass key.'
              : 'Mira noted the brass key again.');
    final content = contentSize > 0
        ? '$baseContent${'x' * contentSize}'
        : baseContent;
    final title = '$i-$i';
    final message = ChatMessage(
      id: messageId,
      role: 'assistant',
      content: content,
      swipeId: 1,
      agentSwipeId: 2,
      time: '13.04.2026 · RP_Day 3 · 21:54',
    );
    messages.add(message);
    final manifest =
        MemorySourceManifest.capture(
          originSessionId,
          [message],
          [messageId],
        ).bindGeneratedText(
          title: title,
          content: content,
          ledgerRange: '',
          keys: const [],
        );
    final revision = MemoryEntryRevision(
      id: '$entryId:r1',
      version: 1,
      title: title,
      content: content,
      messageIds: [messageId],
      sourceManifest: manifest,
      createdAt: 1,
      reason: 'approved_generation',
    );
    entries.add(
      MemoryEntry(
        id: entryId,
        title: revision.title,
        content: content,
        messageIds: [messageId],
        sourceSwipeId: 1,
        sourceAgentSwipeId: 2,
        sourceManifest: manifest,
        activeRevisionId: revision.id,
        revisions: [revision],
      ),
    );
  }
  final book = MemoryBook(
    id: 'memorybook_$_sessionId',
    sessionId: _sessionId,
    settings: const MemoryBookSettings(memoryMode: 'memory_links'),
    entries: entries,
  );
  if (count != 2 || contentSize != 0) {
    await _putHistory(harness, messages);
  }
  await harness.repo.put(book);
  return book;
}

Future<void> _putHistory(_Harness harness, List<ChatMessage> messages) =>
    harness.container
        .read(chatRepoProvider)
        .put(
          ChatSession(
            id: _sessionId,
            characterId: _characterId,
            sessionIndex: 0,
            messages: messages,
          ),
        );

Future<void> _changeSecondSourceTime(_Harness harness, MemoryBook book) =>
    _putHistory(harness, [
      for (final (index, entry) in book.entries.indexed)
        ChatMessage(
          id: entry.messageIds.single,
          role: 'assistant',
          content: entry.content,
          swipeId: 1,
          agentSwipeId: 2,
          time: '13.04.2026 · RP_Day 3 · ${index == 0 ? '21:54' : '21:55'}',
        ),
    ]);

/// A structurally valid entry whose manifest was captured by another
/// session: everything is present, but the provenance root is foreign.
MemoryEntry _foreignEntry() {
  const messageId = 'batch-message-3';
  const content = 'A memory captured by another session.';
  final manifest = MemorySourceManifest.capture(
    'other-session',
    const [
      ChatMessage(
        id: messageId,
        role: 'assistant',
        content: content,
        swipeId: 1,
        agentSwipeId: 2,
      ),
    ],
    const [messageId],
  );
  final revision = MemoryEntryRevision(
    id: 'batch-entry-3:r1',
    version: 1,
    title: 'Foreign memory',
    content: content,
    messageIds: const [messageId],
    sourceManifest: manifest,
    createdAt: 1,
  );
  return MemoryEntry(
    id: 'batch-entry-3',
    title: revision.title,
    content: content,
    messageIds: const [messageId],
    sourceSwipeId: 1,
    sourceAgentSwipeId: 2,
    sourceManifest: manifest,
    activeRevisionId: revision.id,
    revisions: [revision],
  );
}

MemoryDraftApiSourceResolver _resolver([ApiConfig config = _config]) =>
    MemoryDraftApiSourceResolver(
      loadApiConfigs: () async => [config],
      readActiveApiConfig: () => config,
    );

Future<bool> _run(
  _Harness harness,
  String ownerId, {
  bool continueAfterPackageFailure = false,
}) => harness.batch.runOnce(
  ownerId: ownerId,
  leaseDurationSeconds: 60,
  settings: const MemoryBookApiSettings(),
  apiResolver: _resolver(),
  originalStamp: null,
  isCurrent: _alwaysCurrent,
  continueAfterPackageFailure: continueAfterPackageFailure,
);

Future<MemoryConsolidationJobRow> _seedReadCandidates(
  _Harness harness, {
  bool addNewEvidence = true,
}) async {
  final book = await _seedBook(harness);
  final registry = MemoryEventRegistryRepo(harness.db);
  for (var i = 0; i < 18; i++) {
    final entry = book.entries[i < 12 || !addNewEvidence ? 0 : 1];
    final revision = entry.revisions.single;
    expect(
      await registry.accept(
        event: MemoryEventInput(
          id: 'historical-$i',
          sessionId: _sessionId,
          branchId: _sessionId,
          kind: 'promise',
          description: 'Historical obligation $i',
          state: 'open',
          sources: [
            MemoryEventSourceInput(
              id: 'source-$i',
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
            ),
          ],
        ),
        isCurrent: _alwaysCurrent,
      ),
      isTrue,
    );
  }
  return harness.batch.enqueue(
    sessionId: _sessionId,
    branchId: _sessionId,
    entries: [book.entries.first],
  );
}

String _requestRead(List<String> refs) => jsonEncode({
  'contract': 'memory_consolidation_read',
  'version': 1,
  'refs': refs,
});

String _singleEventDraft(Map<String, dynamic> pack) => jsonEncode({
  'contract': 'memory_event_consolidation',
  'version': 3,
  'outcome': 'confirmed',
  'events': [
    {
      'eventId': pack['proposedEventId'],
      'kind': 'promise',
      'description': 'Mira promised to return the brass key.',
      'state': 'open',
      'sourceRefs': ['entry:batch-entry-1'],
      'boundary': null,
      'semantics': null,
    },
  ],
  'links': <Object>[],
  'unverifiedSourceRefs': <String>[],
  'unexaminedOpenObligationIds': pack['unexaminedOpenObligationIds'],
});

Future<void> _acceptSeedEvent(
  MemoryEventRegistryRepo registry,
  String id,
  List<MemoryEntry> entries,
) async {
  expect(
    await registry.accept(
      event: MemoryEventInput(
        id: id,
        sessionId: _sessionId,
        branchId: _sessionId,
        kind: 'promise',
        description: 'Seed event $id',
        state: 'open',
        sources: [
          for (final entry in entries)
            MemoryEventSourceInput(
              id: '$id-${entry.id}',
              memoryEntryId: entry.id,
              revisionId: entry.activeRevisionId!,
              fingerprint: MemoryEventRegistryRepo.sourceFingerprint(
                entry.revisions.last,
                sourceSwipeId: entry.sourceSwipeId,
                sourceAgentSwipeId: entry.sourceAgentSwipeId,
              ),
              messageIds: entry.messageIds,
              sourceSwipeId: entry.sourceSwipeId,
              sourceAgentSwipeId: entry.sourceAgentSwipeId,
            ),
        ],
      ),
      isCurrent: _alwaysCurrent,
    ),
    isTrue,
  );
}

final class _NativePackageAdapter implements HttpClientAdapter {
  _NativePackageAdapter(this.respond);
  final String Function(List<Map<String, String>>) respond;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    final request =
        jsonDecode(await utf8.decoder.bind(requestStream!).join())
            as Map<String, dynamic>;
    final answer = respond([
      for (final message in request['messages'] as List)
        Map<String, String>.from(message as Map),
    ]);
    return ResponseBody.fromString(
      jsonEncode({
        'choices': [
          {
            'message': {'content': answer},
          },
        ],
      }),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'native retry sends only the held package and does not recover or drain',
    () async {
      var now = 1000;
      final h = await _makeHarness(clock: () => now);
      final book = await _seedBook(h, count: 4);
      final expired = await h.jobRepo.createOrGet(
        sessionId: _sessionId,
        branchId: _sessionId,
        requestKey: 'already-expired',
        items: [
          MemoryConsolidationJobItemInput(
            memoryEntryId: 'batch-entry-3',
            revisionId: 'unused-r1',
            fingerprint: 'a' * 64,
            proposedEventId: 'expired-event',
          ),
        ],
      );
      await h.jobRepo.claimNext(
        ownerId: 'expired-owner',
        leaseDurationSeconds: 5,
      );
      await h.jobRepo.claimNextItem(
        jobId: expired.id,
        ownerId: 'expired-owner',
      );
      final unrelatedRow = await h.jobRepo.getJob(expired.id);
      final unrelatedItems = await h.jobRepo.getItems(expired.id);
      now += 10;
      final pending = await h.jobRepo.createOrGet(
        sessionId: _sessionId,
        branchId: _sessionId,
        requestKey: 'older-pending',
        items: [
          MemoryConsolidationJobItemInput(
            memoryEntryId: 'batch-entry-4',
            revisionId: 'unused-r1',
            fingerprint: 'b' * 64,
            proposedEventId: 'pending-event',
          ),
        ],
      );
      now++;
      final selected = await h.jobRepo.createOrGet(
        sessionId: _sessionId,
        branchId: _sessionId,
        requestKey: 'held-package',
        items: [
          for (final entry in book.entries.take(2))
            MemoryConsolidationJobItemInput(
              memoryEntryId: entry.id,
              revisionId: entry.activeRevisionId!,
              fingerprint: MemoryEventRegistryRepo.sourceFingerprint(
                entry.revisions.single,
                sourceSwipeId: entry.sourceSwipeId,
                sourceAgentSwipeId: entry.sourceAgentSwipeId,
              ),
              proposedEventId: 'native-event-${entry.id}',
            ),
        ],
      );
      expect(await h.jobRepo.holdForNativeDispatch(selected), isTrue);
      final held = (await h.jobRepo.getJob(selected.id))!;
      final plan = (await h.batch.observeHeldRetry(
        held,
        packageNumber: 3,
        isCurrent: _alwaysCurrent,
      ))!;
      const settings = MemoryBookApiSettings(
        generationSource: 'custom',
        generationModel: 'test-model',
        generationEndpoint: 'https://memory.example.invalid/exact?tenant=1',
      );
      final previous = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = MemorySetupPreferencesBacking({
        'pipelineSettings': jsonEncode({
          'studioAgent': <String, dynamic>{},
          'memoryBookApi': settings.toJson(),
        }),
      });
      addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
      final prefs = await TrackedSharedPreferences.getInstance();
      final storage = FakeCredentialStorage();
      final redaction = SecretRedactionCoordinator();
      addTearDown(redaction.dispose);
      final owner = MemoryCustomApiCredentialOwner(
        vault: CredentialVault(storage: storage, buildChannel: 'dev'),
        redaction: redaction,
        originalPreferences: Future.value(prefs),
      );
      addTearDown(owner.dispose);
      MemoryCustomApiInvocation capture() => owner.capture(
        settings,
        isCurrent: _alwaysCurrent,
        allowLegacyImport: false,
      );
      expect(await MemoryNativeDispatchRoute.validate(capture()), isNull);
      expect(await h.jobRepo.getJob(held.id), held);
      expect(
        (await owner.setApiKey(
          'fixture-key',
          settings: settings,
          isCurrent: _alwaysCurrent,
        )).verifiedCommit,
        isTrue,
      );
      final route = (await MemoryNativeDispatchRoute.validate(capture()))!;
      late Map<String, dynamic> payload;
      final adapter = _NativePackageAdapter((messages) {
        final content = messages.last['content']!;
        payload =
            jsonDecode(content.substring(content.indexOf('\n') + 1))
                as Map<String, dynamic>;
        return jsonEncode({
          'contract': 'memory_event_consolidation',
          'version': 3,
          'outcome': 'unable_to_verify',
          'events': <Object>[],
          'links': <Object>[],
          'unverifiedSourceRefs': [
            for (final source in payload['sources'] as List) source['ref'],
          ],
          'unexaminedOpenObligationIds': <String>[],
        });
      });
      var expireAtAdapter = true;
      final batch = MemoryConsolidationBatchService(
        db: h.db,
        jobRepo: h.jobRepo,
        packBuilder: MemoryConsolidationPackBuilder(h.db),
        service: MemoryConsolidationService(
          llm: AuxLlmClient(
            transportPicker: (_) => throw StateError('Unexpected fallback'),
            memoryCustomAdapterFactory: () {
              if (expireAtAdapter) now += 901;
              return adapter;
            },
          ),
        ),
        acceptance: MemoryConsolidationAcceptanceService(
          MemoryEventRegistryRepo(h.db),
        ),
      );
      Future<bool> send(MemoryNativeDispatchPlan confirmed) =>
          batch.dispatchHeldRetry(
            confirmed,
            route: route,
            ownerId: 'test-native-owner',
            isCurrent: _alwaysCurrent,
            cancelToken: CancelToken(),
          );
      await expectLater(send(plan), throwsA(isA<Object>()));
      expect(adapter.requests, isEmpty);
      final reheld = (await h.jobRepo.getJob(held.id))!;
      expect(MemoryConsolidationJobRepo.awaitsNativeDispatch(reheld), isTrue);
      expireAtAdapter = false;
      expect(await send(plan), isFalse); // version from the old confirmation
      final fresh = (await batch.observeHeldRetry(
        reheld,
        packageNumber: 3,
        isCurrent: _alwaysCurrent,
      ))!;
      expect(await send(fresh), isTrue);
      expect(adapter.requests.single.method, 'POST');
      expect(
        adapter.requests.single.uri.toString(),
        settings.generationEndpoint,
      );
      expect(adapter.requests.single.followRedirects, isFalse);
      expect(payload['candidates'], isEmpty);
      expect(payload.containsKey('availableReads'), isFalse);
      expect(
        (payload['sources'] as List).map((source) => source['memoryEntryId']),
        unorderedEquals(['batch-entry-1', 'batch-entry-2']),
      );
      expect((await batch.loadReview(held.id))?.modelCallCount, 1);
      expect(await h.eventCount(), 0);
      expect(await h.jobRepo.getJob(pending.id), pending);
      expect(await h.jobRepo.getJob(expired.id), unrelatedRow);
      expect(await h.jobRepo.getItems(expired.id), unrelatedItems);
    },
  );
  test(
    'only the explicit draft successor of the exact original is recorded',
    () async {
      final harness = await _makeHarness();
      final registry = MemoryEventRegistryRepo(harness.db);
      await _seedBook(harness);
      final entries = (await harness.repo.getBySessionId(_sessionId))!.entries;
      await _acceptSeedEvent(registry, 'exact-original', entries);
      await _acceptSeedEvent(registry, 'shares-all-sources', entries);
      final first = entries.first;
      final revised = (await harness.repo.reviseEntry(
        sessionId: _sessionId,
        expected: first,
        proposed: first.copyWith(content: 'Current promise evidence.'),
      ))!;
      final job = (await harness.batch.enqueueEventRebuild(
        sessionId: _sessionId,
        branchId: _sessionId,
        eventId: 'exact-original',
      ))!;
      final items = await harness.jobRepo.getItems(job.id);
      final firstId = items
          .singleWhere((item) => item.memoryEntryId == first.id)
          .proposedEventId;
      final secondId = items
          .singleWhere((item) => item.memoryEntryId == entries.last.id)
          .proposedEventId;
      harness.transport.respond = (_, pack) async {
        final draft =
            jsonDecode(_singleEventDraft(pack)) as Map<String, dynamic>;
        draft['events'] = [
          for (final (id, ref) in [
            (firstId, first.id),
            (secondId, entries.last.id),
          ])
            {
              'eventId': id,
              'kind': 'action',
              'description': 'Reviewed event $ref',
              'state': 'completed',
              'sourceRefs': ['entry:$ref'],
              'boundary': null,
              'semantics': null,
            },
        ];
        return jsonEncode(draft);
      };
      expect(await _run(harness, 'rebuild-runner'), isTrue);
      final review = (await harness.batch.loadSessionReview(_sessionId))!;
      expect(review.rebuildOriginal?.id, 'exact-original');
      expect(
        await harness.batch.acceptReviewed(
          jobId: job.id,
          expectedVersion: review.jobVersion,
          isCurrent: _alwaysCurrent,
          replacementEventId: 'shares-all-sources',
        ),
        isFalse,
      );
      expect((await harness.job(job.id))!.status, 'review_pending');
      expect(await harness.eventCount(), 2);

      await harness.jobRepo.cancel(job.id);
      await harness.jobRepo.revive(job.id);
      expect(await _run(harness, 'redraft-runner'), isTrue);
      final redraft = (await harness.batch.loadReview(job.id))!;
      expect(redraft.jobVersion, isNot(review.jobVersion));
      expect(
        await harness.batch.acceptReviewed(
          jobId: job.id,
          expectedVersion: review.jobVersion,
          isCurrent: _alwaysCurrent,
          replacementEventId: secondId,
        ),
        isFalse,
      );
      expect(
        await harness.batch.reject(job.id, expectedVersion: review.jobVersion),
        isFalse,
      );
      expect((await harness.job(job.id))!.status, 'review_pending');
      expect(await harness.eventCount(), 2);

      await harness.db.customStatement(
        '''CREATE TRIGGER block_replacement_test
      BEFORE UPDATE OF status ON memory_consolidation_job_rows
      WHEN NEW.status = 'completed' BEGIN SELECT RAISE(ABORT, 'test failure'); END''',
      );
      await expectLater(
        harness.batch.acceptReviewed(
          jobId: job.id,
          expectedVersion: redraft.jobVersion,
          isCurrent: _alwaysCurrent,
          replacementEventId: secondId,
        ),
        throwsA(anything),
      );
      expect(await harness.eventCount(), 2);
      expect(
        await harness.db.select(harness.db.memoryEventReplacementRows).get(),
        isEmpty,
      );
      expect((await harness.job(job.id))!.status, 'review_pending');
      await harness.db.customStatement('DROP TRIGGER block_replacement_test');

      final choices = await Future.wait([
        for (final id in [secondId, firstId])
          harness.batch.acceptReviewed(
            jobId: job.id,
            expectedVersion: redraft.jobVersion,
            isCurrent: _alwaysCurrent,
            replacementEventId: id,
          ),
      ]);
      expect(choices, [true, false]);
      expect((await harness.job(job.id))!.status, 'completed');
      expect(await harness.eventCount(), 4);
      expect(await harness.linkCount(), 0);
      Future<List<MemoryEventReplacementRow>> edges() => registry
          .getReplacementEdges(sessionId: _sessionId, branchId: _sessionId);
      final edge = (await edges()).single;
      expect(edge.originalEventId, 'exact-original');
      expect(edge.successorEventId, secondId);
      final latestEntry = (await harness.repo.getBySessionId(
        _sessionId,
      ))!.entries.singleWhere((entry) => entry.id == entries.last.id);
      await harness.repo.reviseEntry(
        sessionId: _sessionId,
        expected: latestEntry,
        proposed: latestEntry.copyWith(title: 'Changed successor evidence.'),
      );
      final history = await registry.getInvalidatedEventHistory(
        sessionId: _sessionId,
        branchId: _sessionId,
      );
      expect(
        history
            .singleWhere((row) => row.event.id == 'exact-original')
            .replacements
            .single
            .id,
        secondId,
      );
      expect(
        history
            .singleWhere((row) => row.event.id == 'shares-all-sources')
            .replacements,
        isEmpty,
      );
      expect(history.map((row) => row.event.id), contains(secondId));
      expect(await edges(), [edge]);
      expect(
        (await registry.getActiveEvents(
          sessionId: _sessionId,
          branchId: _sessionId,
        )).map((event) => event.id),
        [firstId],
      );
      expect(revised.id, first.id);

      final wire = (await MemoryEventRegistrySyncRepo(
        harness.db,
      ).getBySessionId(_sessionId))!;
      expect(wire['schemaVersion'], 4);
      expect(wire['links'], isEmpty);
      final target = await _makeHarness();
      final sync = MemoryEventRegistrySyncRepo(target.db);
      final bad = {
        ...wire,
        'replacements': [edge.copyWith(successorEventId: 'missing').toJson()],
      };
      await expectLater(
        sync.mergeBySessionId(_sessionId, bad),
        throwsFormatException,
      );
      expect(await target.eventCount(), 0);
      expect(await sync.mergeBySessionId(_sessionId, wire), wire);
      expect(await sync.mergeBySessionId(_sessionId, wire), wire);
      expect(await target.linkCount(), 0);
      await sync.deleteBySessionId(_sessionId);
      expect(
        await target.db.select(target.db.memoryEventReplacementRows).get(),
        isEmpty,
      );
    },
  );

  test('a newer event rebuild retires only its stale review', () async {
    final harness = await _makeHarness();
    await _seedBook(harness);
    final book = (await harness.repo.getBySessionId(_sessionId))!;
    final registry = MemoryEventRegistryRepo(harness.db);
    await _acceptSeedEvent(registry, 'rebuild-target', book.entries);
    final original = book.entries.first;
    Future<MemoryEntry> revise(MemoryEntry entry, String title) async =>
        (await harness.repo.reviseEntry(
          sessionId: _sessionId,
          expected: entry,
          proposed: entry.copyWith(title: title),
        ))!;
    final revised = await revise(original, 'First edit');
    Future<MemoryConsolidationJobRow?> enqueue() =>
        harness.batch.enqueueEventRebuild(
          sessionId: _sessionId,
          branchId: _sessionId,
          eventId: 'rebuild-target',
        );
    final old = (await enqueue())!;
    harness.transport.respond = (_, pack) async {
      final draft = jsonDecode(_singleEventDraft(pack)) as Map<String, dynamic>;
      draft['unverifiedSourceRefs'] = ['entry:batch-entry-2'];
      return jsonEncode(draft);
    };
    expect(await _run(harness, 'old-runner'), isTrue);
    final draftBefore = (await harness.job(old.id))!.packageDraftJson;
    expect(await enqueue(), isNull);
    expect((await harness.job(old.id))!.status, 'review_pending');

    final unrelated = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: [revised],
    );
    final latest = await revise(revised, 'Second edit');
    final replacement = (await enqueue())!;
    expect(replacement.id, isNot(old.id));
    final retired = (await harness.job(old.id))!;
    expect(retired.status, 'cancelled');
    expect(retired.lastError, 'source_context_changed');
    expect(retired.packageDraftJson, draftBefore);
    expect((await harness.job(unrelated.id))!.status, 'pending');
    expect(
      await harness.batch.acceptReviewed(
        jobId: old.id,
        isCurrent: _alwaysCurrent,
      ),
      isFalse,
    );
    final sources = await harness.jobRepo.getItems(replacement.id);
    expect(
      sources.map((item) => item.revisionId),
      unorderedEquals([
        latest.activeRevisionId,
        book.entries.last.activeRevisionId,
      ]),
    );
    expect(await harness.eventCount(), 1);
    expect(
      (await registry.getInvalidatedEventHistory(
        sessionId: _sessionId,
        branchId: _sessionId,
      )).single.event.id,
      'rebuild-target',
    );
  });

  for (final syncDuringDispatch in [false, true]) {
    test(
      'synced exact rebuild event blocks transport (during dispatch: $syncDuringDispatch)',
      () async {
        final local = await _makeHarness();
        final remote = await _makeHarness();
        await _seedBook(local);
        final book = (await local.repo.getBySessionId(_sessionId))!;
        final registry = MemoryEventRegistryRepo(local.db);
        final original = book.entries.first;
        await _acceptSeedEvent(registry, 'rebuild-target', [original]);
        await local.repo.reviseEntry(
          sessionId: _sessionId,
          expected: original,
          proposed: original.copyWith(title: 'Current title'),
        );
        final current = (await local.repo.getBySessionId(_sessionId))!;
        Future<MemoryConsolidationJobRow?> enqueue() =>
            local.batch.enqueueEventRebuild(
              sessionId: _sessionId,
              branchId: _sessionId,
              eventId: 'rebuild-target',
            );
        final pending = (await enqueue())!;
        final id = (await local.jobRepo.getItems(
          pending.id,
        )).single.proposedEventId;
        expect(
          await local.jobRepo.hasAcceptedRebuildCollision(pending, [id]),
          isFalse,
        );
        await remote.repo.put(current);
        await _acceptSeedEvent(MemoryEventRegistryRepo(remote.db), id, [
          current.entries.first,
        ]);
        final payload = (await MemoryEventRegistrySyncRepo(
          remote.db,
        ).getBySessionId(_sessionId))!;
        Future<void> sync() => MemoryEventRegistrySyncRepo(
          local.db,
        ).mergeBySessionId(_sessionId, payload);
        if (syncDuringDispatch) {
          var guardCalls = 0;
          await expectLater(
            local.batch.runOnce(
              ownerId: 'runner',
              leaseDurationSeconds: 60,
              settings: const MemoryBookApiSettings(),
              apiResolver: _resolver(),
              originalStamp: null,
              isCurrent: _alwaysCurrent,
              beforeRequest: () async {
                if (++guardCalls == 2) await sync();
                return true;
              },
            ),
            throwsStateError,
          );
          expect(guardCalls, 2);
        } else {
          await sync();
          expect(await _run(local, 'runner'), isFalse);
          expect((await local.job(pending.id))!.status, 'cancelled');
        }
        expect(
          await local.jobRepo.hasAcceptedRebuildCollision(pending, [id]),
          isTrue,
        );

        expect(local.transport.calls, 0);
        expect(await enqueue(), isNull);
        expect(await local.eventCount(), 2);
        expect(
          (await registry.getActiveEvents(
            sessionId: _sessionId,
            branchId: _sessionId,
          )).single.id,
          id,
        );
      },
    );
  }

  test(
    'explicit event rebuild queues only current same-branch evidence',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final registry = MemoryEventRegistryRepo(harness.db);
      final original = (await harness.repo.getBySessionId(
        _sessionId,
      ))!.entries.first;
      await _acceptSeedEvent(registry, 'invalidated-promise', [original]);
      await _acceptSeedEvent(registry, 'unrelated-promise', [
        book.entries.last,
      ]);
      Future<MemoryConsolidationJobRow?> enqueue({
        String branch = _sessionId,
        String event = 'invalidated-promise',
      }) => harness.batch.enqueueEventRebuild(
        sessionId: _sessionId,
        branchId: branch,
        eventId: event,
      );
      Future<
        List<
          ({
            MemoryEventRow event,
            List<MemoryEventInvalidationRow> invalidations,
            List<MemoryEventRow> replacements,
          })
        >
      >
      history({String branch = _sessionId}) => registry
          .getInvalidatedEventHistory(sessionId: _sessionId, branchId: branch);

      expect(await enqueue(), isNull);
      expect(await history(), isEmpty);
      final revised = (await harness.repo.reviseEntry(
        sessionId: _sessionId,
        expected: original,
        proposed: original.copyWith(content: 'Current promise evidence.'),
      ))!;
      await _acceptSeedEvent(registry, 'another-current-event', [revised]);
      expect(await enqueue(branch: 'sibling'), isNull);
      expect(await history(branch: 'sibling'), isEmpty);
      expect(await enqueue(event: 'unknown'), isNull);
      final old = (await history()).single;
      expect(old.event.id, 'invalidated-promise');
      expect(old.invalidations.single.reason, 'memory_entry_changed');

      final results = await Future.wait([enqueue(), enqueue()]);
      final job = results.whereType<MemoryConsolidationJobRow>().single;
      expect(job.status, 'pending');
      final item = (await harness.jobRepo.getItems(job.id)).single;
      expect(item.memoryEntryId, revised.id);
      expect(item.revisionId, revised.activeRevisionId);
      expect(item.proposedEventId, isNot(old.event.id));
      expect(harness.transport.calls, 0);
      expect(await harness.eventCount(), 3);

      harness.transport.respond = (_, pack) async {
        expect(pack['candidates'], isEmpty);
        expect(pack, isNot(contains('availableReads')));
        final injected = (pack['sources'] as List).single as Map;
        expect(injected['memoryEntryId'], revised.id);
        expect(injected['revisionId'], revised.activeRevisionId);
        expect(injected['content'], revised.content);
        return _singleEventDraft(pack);
      };
      expect(await _run(harness, 'rebuild-runner'), isTrue);
      expect(await enqueue(), isNull);
      expect(await harness.eventCount(), 3);
      final review = (await harness.batch.loadReview(job.id))!;
      expect(review.modelCallCount, 1);
      expect(review.rebuildOriginal, old.event);
      expect(
        await harness.batch.acceptReviewed(
          jobId: job.id,
          isCurrent: _alwaysCurrent,
        ),
        isTrue,
      );
      expect(await harness.eventCount(), 4);
      final preserved = (await history()).single;
      expect(preserved.event, old.event);
      expect(preserved.invalidations, old.invalidations);
      expect(preserved.replacements, isEmpty);
      final active = await registry.getActiveEvents(
        sessionId: _sessionId,
        branchId: _sessionId,
      );
      expect(
        active.map((event) => event.id),
        unorderedEquals([
          'unrelated-promise',
          'another-current-event',
          item.proposedEventId,
        ]),
      );
      expect(await enqueue(), isNull);
      expect(await harness.linkCount(), 0);
    },
  );

  test(
    'event rebuild requires every original source and respects existing work',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final registry = MemoryEventRegistryRepo(harness.db);
      await _acceptSeedEvent(registry, 'old-event', book.entries);
      final remaining = book.entries.first;
      Future<MemoryConsolidationJobRow?> enqueue() =>
          harness.batch.enqueueEventRebuild(
            sessionId: _sessionId,
            branchId: _sessionId,
            eventId: 'old-event',
          );
      await harness.repo.put(book.copyWith(entries: [remaining]));
      expect(await enqueue(), isNull);
      await harness.repo.put(book);
      final regular = await harness.batch.enqueue(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: [remaining],
      );
      expect(await enqueue(), isNull);
      await harness.jobRepo.cancel(regular.id, reason: 'test_cancelled');
      final job = (await enqueue())!;
      expect(
        (await harness.jobRepo.getItems(
          job.id,
        )).map((item) => item.memoryEntryId),
        unorderedEquals(book.entries.map((entry) => entry.id)),
      );
      await harness.repo.put(book.copyWith(entries: [remaining]));
      await expectLater(_run(harness, 'rebuild-runner'), throwsStateError);
      expect(harness.transport.calls, 0);
      expect(await enqueue(), isNull);
      expect(await harness.eventCount(), 1);
    },
  );

  test(
    'book mode off prevents enqueue and execution of event rebuilds',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final original = (await harness.repo.getBySessionId(
        _sessionId,
      ))!.entries.first;
      await _acceptSeedEvent(MemoryEventRegistryRepo(harness.db), 'old-event', [
        original,
      ]);
      await harness.repo.reviseEntry(
        sessionId: _sessionId,
        expected: original,
        proposed: original.copyWith(title: 'Title changed'),
      );
      final current = (await harness.repo.getBySessionId(_sessionId))!;
      final disabled = current.copyWith(
        settings: book.settings.copyWith(memoryMode: 'balanced'),
      );
      Future<MemoryConsolidationJobRow?> enqueue() =>
          harness.batch.enqueueEventRebuild(
            sessionId: _sessionId,
            branchId: _sessionId,
            eventId: 'old-event',
          );
      await harness.repo.put(disabled);
      expect(await enqueue(), isNull);
      await harness.repo.put(current);
      expect(await enqueue(), isNotNull);
      await harness.repo.put(disabled);
      await expectLater(_run(harness, 'rebuild-runner'), throwsStateError);
      expect(harness.transport.calls, 0);
    },
  );

  test(
    'unexamined count alone does not disable the one-call fork proof',
    () async {
      final harness = await _makeHarness();
      final job = await _seedReadCandidates(harness, addNewEvidence: false);
      harness.transport.respond = (_, pack) async {
        expect(pack, isNot(contains('availableReads')));
        expect(pack['unexaminedRelatedCandidateCount'], 6);
        return _singleEventDraft(pack);
      };
      expect(await _run(harness, 'runner'), isTrue);
      final review = (await harness.batch.loadReview(job.id))!;
      expect(review.modelCallCount, 1);
      // IDs of unexamined obligations still have their own legacy proof check.
      expect(review.boundedStoryInput, true);
    },
  );

  test(
    'sent read cards disable incomplete fork proof even if the model never asks to read',
    () async {
      final harness = await _makeHarness();
      final job = await _seedReadCandidates(harness);
      harness.transport.respond = (_, pack) async {
        expect(pack['availableReads'], isNotEmpty);
        return _singleEventDraft(pack);
      };
      expect(await _run(harness, 'runner'), isTrue);
      final review = (await harness.batch.loadReview(job.id))!;
      expect(review.modelCallCount, 1);
      expect(review.boundedStoryInput, false);
    },
  );

  test(
    'changing an extra source retires its review even if the draft does not cite it',
    () async {
      final harness = await _makeHarness();
      final job = await _seedReadCandidates(harness);
      harness.transport.respond = (call, pack) async =>
          call == 1 ? _requestRead(['read:1']) : _singleEventDraft(pack);
      expect(await _run(harness, 'runner'), isTrue);
      final book = (await harness.repo.getBySessionId(_sessionId))!;
      final ready = (await harness.job(job.id))!;
      await harness.repo.put(book.copyWith(entries: [book.entries.first]));
      final retired = (await harness.job(job.id))!;
      expect(retired.status, 'cancelled');
      expect(retired.packageDraftJson, ready.packageDraftJson);
      expect(
        await harness.batch.acceptReviewed(
          jobId: job.id,
          isCurrent: _alwaysCurrent,
        ),
        isFalse,
      );
      expect(await harness.eventCount(), 18);
    },
  );

  test(
    'one approved read sends only the exact selected evidence and preserves remainder',
    () async {
      final harness = await _makeHarness();
      final job = await _seedReadCandidates(harness);
      late String selectedId;
      harness.transport.respond = (call, pack) async {
        if (call == 1) {
          expect(pack['sources'], hasLength(1));
          expect(pack['unexaminedRelatedCandidateCount'], 6);
          final options = pack['availableReads'] as List;
          expect(options, hasLength(4));
          selectedId = options[1]['eventId'] as String;
          return _requestRead(['read:2']);
        }
        expect(call, 2);
        expect(pack, isNot(contains('availableReads')));
        expect(pack['sources'], hasLength(2));
        expect(
          (pack['sources'] as List).last['content'],
          'Mira returned the brass key.',
        );
        expect((pack['candidates'] as List).last['id'], selectedId);
        expect(pack['unexaminedRelatedCandidateCount'], 5);
        expect(
          pack['unexaminedOpenObligationIds'],
          isNot(contains(selectedId)),
        );
        return _singleEventDraft(pack);
      };
      expect(await _run(harness, 'runner'), isTrue);
      expect(
        (await harness.batch.loadSessionReview(_sessionId))!.modelCallCount,
        2,
      );
      expect(await harness.eventCount(), 18);
      expect(
        await harness.batch.acceptReviewed(
          jobId: job.id,
          isCurrent: _alwaysCurrent,
        ),
        isTrue,
      );
      expect(await harness.eventCount(), 19);
    },
  );

  for (final refs in <List<String>>[
    ['entry:other-session'],
    ['read:1', 'read:1'],
    ['read:5'],
  ]) {
    test(
      'rejects an invalid read selection $refs without another call',
      () async {
        final harness = await _makeHarness();
        final job = await _seedReadCandidates(harness);
        harness.transport.respond = (_, _) async => _requestRead(refs);
        await expectLater(
          _run(harness, 'runner'),
          throwsA(isA<MemoryConsolidationPackageParseFailure>()),
        );
        expect(harness.transport.calls, 1);
        expect((await harness.job(job.id))!.status, 'failed');
      },
    );
  }

  test(
    'failure report contains the exact second request and prohibits another read',
    () async {
      final harness = await _makeHarness();
      final job = await _seedReadCandidates(harness);
      harness.transport.respond = (_, _) async => _requestRead(['read:1']);
      await expectLater(
        _run(harness, 'runner'),
        throwsA(isA<MemoryConsolidationPackageParseFailure>()),
      );
      expect(harness.transport.calls, 2);
      final report =
          jsonDecode((await harness.batch.loadFailureDiagnostics(job.id))!)
              as Map;
      final capture = report['capture'] as Map;
      expect(capture['requestNumber'], 2);
      expect(capture['stage'], 'response_parse');
      expect(capture['rawResponse'], _requestRead(['read:1']));
      expect(capture['requestMessages'], harness.transport.lastMessages);
      expect(await harness.eventCount(), 18);
    },
  );

  test(
    'extra request parameters leave only the normal one-call route',
    () async {
      final harness = await _makeHarness();
      await _seedReadCandidates(harness);
      harness.transport.respond = (_, pack) async {
        expect(pack, isNot(contains('availableReads')));
        return _singleEventDraft(pack);
      };
      final config = _config.copyWith(
        extraRequestParameters: const [
          ExtraRequestParameter(key: 'previous_response_id', value: 'external'),
        ],
      );
      expect(
        await harness.batch.runOnce(
          ownerId: 'runner',
          leaseDurationSeconds: 60,
          settings: const MemoryBookApiSettings(),
          apiResolver: _resolver(config),
          originalStamp: null,
          isCurrent: _alwaysCurrent,
        ),
        isTrue,
      );
      expect(harness.transport.calls, 1);
      expect(
        (await harness.batch.loadSessionReview(_sessionId))!.modelCallCount,
        1,
      );
    },
  );

  for (final exit in ['cancel', 'lease expiry', 'stale source']) {
    test('$exit between requests blocks the follow-up', () async {
      var now = 100;
      final harness = await _makeHarness(clock: () => now);
      final job = await _seedReadCandidates(harness);
      final token = CancelToken();
      harness.transport.respond = (_, _) async {
        switch (exit) {
          case 'cancel':
            token.cancel();
          case 'lease expiry':
            now += 61;
          case 'stale source':
            final book = (await harness.repo.getBySessionId(_sessionId))!;
            await harness.repo.put(
              book.copyWith(entries: [book.entries.first]),
            );
        }
        return _requestRead(['read:1']);
      };
      await expectLater(
        harness.batch.runOnce(
          ownerId: 'runner',
          leaseDurationSeconds: 60,
          settings: const MemoryBookApiSettings(),
          apiResolver: _resolver(),
          originalStamp: null,
          isCurrent: _alwaysCurrent,
          cancelToken: token,
        ),
        throwsStateError,
      );
      expect(harness.transport.calls, 1);
      expect(await harness.batch.loadReview(job.id), isNull);
    });
  }

  test('package makes one network call and reaches explicit review', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final trackers = TrackerRepo(harness.db);
    await trackers.upsertValue(_sessionId, 'world:time', '17:52');
    await trackers.upsertValue(_sessionId, 'world:date', '23.04.2026');
    await trackers.upsertValue(_sessionId, 'world:day', '13');

    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(job.status, 'pending');

    expect(await _run(harness, 'runner-1'), isTrue);
    expect(harness.transport.calls, 1);
    expect(
      harness.transport.lastMessages!.first['content'],
      isNot(contains('23.04.2026')),
    );
    expect(
      harness.transport.lastMessages!.last['content'],
      contains('13.04.2026 · RP_Day 3 · 21:54'),
    );

    final stored = (await harness.job(job.id))!;
    expect(stored.status, 'review_pending');
    expect(stored.packageDraftJson, isNotNull);
    final items = await harness.jobRepo.getItems(job.id);
    expect(items, hasLength(2));
    expect(items.every((item) => item.status == 'review_pending'), isTrue);
    expect(await harness.eventCount(), 0);

    final review = (await harness.batch.loadReview(job.id))!;
    expect(review.response.events, hasLength(2));
    expect(review.response.events.first.semantics!.claims, hasLength(5));
    expect(review.response.links, hasLength(1));
    expect(review.pack.proposedEventIds, hasLength(2));

    expect(
      await harness.batch.acceptReviewed(
        jobId: job.id,
        isCurrent: _alwaysCurrent,
      ),
      isTrue,
    );
    expect(await harness.eventCount(), 2);
    expect(await harness.linkCount(), 1);
    final history =
        (await harness.container.read(chatRepoProvider).getById(_sessionId))!
            .messages;
    final persistedBook = (await harness.repo.getBySessionId(_sessionId))!;
    final annotations = await MemoryEventPromptAnnotationLoader(harness.db)
        .load(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: persistedBook.entries,
          history: history,
        );
    expect(annotations, contains('batch-entry-1'));
    final annotation = annotations['batch-entry-1']!.single;
    final workerCopy = MemoryEventPromptAnnotation.fromJson(
      annotation.toJson(),
    );
    final prompt = formatMemoryItems([
      MemoryInjectionItem(
        entry: book.entries.first,
        text: 'Source excerpt',
        excerpt: false,
        tokenCost: 2,
        originalTokenCost: 2,
        eventAnnotations: [workerCopy],
      ),
    ], includeContextHeader: true);
    expect(prompt, contains('"participant":["Mira"]'));
    expect(prompt, contains('"subject":["brass key"]'));
    expect(prompt, contains('"witness":["Lee"]'));
    expect(prompt, contains('"language":["Elvish"]'));
    expect(prompt, contains('"did_not_understand":["Lee"]'));
    expect(prompt, isNot(contains('"understood"')));
    expect(prompt, contains('Missing facts are unknown'));
    expect(
      (await harness.db.select(harness.db.memoryEventRows).get()).every(
        (event) => event.forkEvidenceJson != null,
      ),
      isTrue,
    );
    expect(
      (await harness.db.select(harness.db.memoryEventLinkRows).get())
          .single
          .forkEvidenceJson,
      isNotNull,
    );
    expect((await harness.job(job.id))!.status, 'completed');
    expect(
      (await harness.jobRepo.getItems(
        job.id,
      )).every((item) => item.status == 'accepted'),
      isTrue,
    );

    // The accepted package is gone from the review flow.
    expect(await harness.batch.loadReview(job.id), isNull);
  });

  test(
    'invalid response is recoverable with an explicit retry or rescan',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final job = await harness.batch.enqueue(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      Future<MemoryConsolidationScanPlan> scan() => harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      harness.transport.responseOverride = 'invalid response';
      expect(
        await _run(harness, 'first', continueAfterPackageFailure: true),
        isTrue,
      );
      final failed = (await harness.job(job.id))!;
      expect(failed.lastError, 'package_response_invalid');
      expect((await scan()).packages, isEmpty);
      expect(await _run(harness, 'next'), isFalse);
      expect(
        await harness.jobRepo.cancel(job.id, expectedVersion: failed.version),
        isTrue,
      );
      final plan = await scan();
      expect(plan.eligibleCount, book.entries.length);
      final requeued = await harness.batch.enqueueScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        plan: plan,
      );
      expect(requeued.single.id, job.id);
      harness.transport.responseOverride = null;
      expect(await _run(harness, 'retry'), isTrue);
      expect((await harness.job(job.id))!.status, 'review_pending');
      expect(await harness.eventCount(), 0);
    },
  );

  test('re-enqueueing the same sources returns the existing job', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);

    final first = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    final second = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(second.id, first.id);
    final jobs = await harness.db
        .select(harness.db.memoryConsolidationJobRows)
        .get();
    expect(jobs, hasLength(1));
  });

  test('expired lease crash recovery resumes the package run', () async {
    var now = 1000;
    final harness = await _makeHarness(clock: () => now);
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );

    // Simulate a crashed worker: it claimed the job and died mid-run.
    final crashed = await harness.jobRepo.claimNext(
      ownerId: 'crashed-runner',
      leaseDurationSeconds: 60,
    );
    expect(crashed!.id, job.id);
    now += 61;

    expect(await _run(harness, 'runner-2'), isTrue);
    expect(harness.transport.calls, 1);
    final stored = (await harness.job(job.id))!;
    expect(stored.status, 'review_pending');
    expect(stored.leaseOwnerId, isNull);
  });

  test('stale source blocks acceptance and rolls the package back', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(await _run(harness, 'runner-1'), isTrue);
    expect(await harness.eventCount(), 0);

    // The reviewed entry changes while the draft sits in review.
    final stored = (await harness.repo.getBySessionId(_sessionId))!;
    final changed = stored.entries.first;
    await harness.repo.reviseEntry(
      sessionId: _sessionId,
      expected: changed,
      proposed: changed.copyWith(content: 'The promise was rewritten.'),
    );

    expect(
      await harness.batch.acceptReviewed(
        jobId: job.id,
        isCurrent: _alwaysCurrent,
      ),
      isFalse,
    );
    expect(await harness.eventCount(), 0);
    expect(await harness.linkCount(), 0);
    expect((await harness.job(job.id))!.status, 'cancelled');
    expect((await harness.job(job.id))!.lastError, 'source_context_changed');
    expect(
      (await harness.jobRepo.getItems(
        job.id,
      )).every((item) => item.status == 'cancelled'),
      isTrue,
    );
  });

  test(
    'rejecting a reviewed package cancels it without registry writes',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final job = await harness.batch.enqueue(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      expect(await _run(harness, 'runner-1'), isTrue);

      expect(await harness.batch.reject(job.id), isTrue);
      expect((await harness.job(job.id))!.status, 'cancelled');
      expect(await harness.eventCount(), 0);
      expect(await harness.batch.loadReview(job.id), isNull);
    },
  );

  test(
    'failed generation marks the package retryable and retry succeeds',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final job = await harness.batch.enqueue(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );

      harness.transport.failNext = true;
      await expectLater(_run(harness, 'runner-1'), throwsException);
      final failed = (await harness.job(job.id))!;
      expect(failed.status, 'failed');
      expect(failed.packageDraftJson, contains('"sources"'));
      final report = await harness.batch.loadFailureDiagnostics(job.id);
      final capture = (jsonDecode(report!) as Map)['capture'] as Map;
      expect(capture['stage'], 'request');
      expect(capture['requestNumber'], 1);
      expect(capture['requestMessages'], harness.transport.lastMessages);
      expect(capture.containsKey('rawResponse'), isFalse);
      expect(
        (await harness.jobRepo.getItems(
          job.id,
        )).every((item) => item.status == 'failed'),
        isTrue,
      );

      expect(await harness.jobRepo.retryFailed(job.id), isTrue);
      expect(await _run(harness, 'runner-2'), isTrue);
      expect(harness.transport.calls, 2);
      expect((await harness.job(job.id))!.status, 'review_pending');
    },
  );

  test(
    'persists the rejected response and exact request for diagnostics',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final job = await harness.batch.enqueue(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      harness.transport.responseOverride = '{"contract":"wrong"}';

      await expectLater(
        _run(harness, 'runner-1'),
        throwsA(isA<MemoryConsolidationPackageParseFailure>()),
      );

      final failed = (await harness.job(job.id))!;
      expect(failed.status, 'failed');
      final report = await harness.batch.loadFailureDiagnostics(job.id);
      expect(report, contains('memory_consolidation_package_failure'));
      expect(report, contains('response_parse'));
      expect(report, contains('requestMessages'));
      expect(report, contains('requestParameters'));
      expect(report, contains('test-model'));
      expect(report, contains('rawResponse'));
      expect(report, contains(r'{\"contract\":\"wrong\"}'));
      expect(report, contains('FormatException'));
    },
  );

  test('stale gate aborts the run before any network call', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );

    await expectLater(
      harness.batch.runOnce(
        ownerId: 'runner-1',
        leaseDurationSeconds: 60,
        settings: const MemoryBookApiSettings(),
        apiResolver: _resolver(),
        originalStamp: null,
        isCurrent: () => false,
      ),
      throwsStateError,
    );
    expect(harness.transport.calls, 0);
    final stored = (await harness.job(job.id))!;
    expect(stored.status, 'failed');
    expect(stored.packageDraftJson, isNull);
    expect(
      (await harness.jobRepo.getItems(
        job.id,
      )).every((item) => item.status == 'failed'),
      isTrue,
    );
  });

  test('source guard runs after claim and before transport', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );

    var guardCalls = 0;
    await expectLater(
      harness.batch.runOnce(
        ownerId: 'runner-1',
        leaseDurationSeconds: 60,
        settings: const MemoryBookApiSettings(),
        apiResolver: _resolver(),
        originalStamp: null,
        isCurrent: _alwaysCurrent,
        beforeRequest: () async {
          guardCalls++;
          return false;
        },
      ),
      throwsStateError,
    );

    expect(guardCalls, 1);
    expect(harness.transport.calls, 0);
    expect((await harness.job(job.id))!.status, 'failed');
  });

  test('source guard rechecks immediately before transport', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );

    var guardCalls = 0;
    await expectLater(
      harness.batch.runOnce(
        ownerId: 'runner-1',
        leaseDurationSeconds: 60,
        settings: const MemoryBookApiSettings(),
        apiResolver: _resolver(),
        originalStamp: null,
        isCurrent: _alwaysCurrent,
        beforeRequest: () async => ++guardCalls == 1,
      ),
      throwsStateError,
    );

    expect(guardCalls, 2);
    expect(harness.transport.calls, 0);
    expect((await harness.job(job.id))!.status, 'failed');
  });

  test('enqueuePending is gated by threshold and covered sources', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);

    // Below the threshold nothing is enqueued.
    expect(
      await harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        minCount: 3,
      ),
      isNull,
    );

    // At the threshold the eligible uncovered entries form one package.
    final job = await harness.batch.enqueuePending(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
      minCount: 2,
    );
    expect(job, isNotNull);
    expect(job!.status, 'pending');
    expect(await harness.jobRepo.getItems(job.id), hasLength(2));

    expect(await _run(harness, 'runner-1'), isTrue);
    expect(
      await harness.batch.acceptReviewed(
        jobId: job.id,
        isCurrent: _alwaysCurrent,
      ),
      isTrue,
    );
    expect(
      await harness.batch.coveredEntryIds(
        sessionId: _sessionId,
        branchId: _sessionId,
      ),
      {'batch-entry-1', 'batch-entry-2'},
    );

    // Both sources are covered now, so no new package is pending.
    expect(
      await harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        minCount: 1,
      ),
      isNull,
    );
  });

  test('accepted registry coverage needs no local completed job', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(await _run(harness, 'runner-1'), isTrue);
    expect(
      await harness.batch.acceptReviewed(
        jobId: job.id,
        isCurrent: _alwaysCurrent,
      ),
      isTrue,
    );

    // Cloud registry sync carries accepted facts, not device-local job rows.
    await (harness.db.delete(
      harness.db.memoryConsolidationJobItemRows,
    )..where((row) => row.jobId.equals(job.id))).go();
    await (harness.db.delete(
      harness.db.memoryConsolidationJobRows,
    )..where((row) => row.id.equals(job.id))).go();

    expect(
      await harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        minCount: 1,
      ),
      isNull,
    );
  });

  test('sync reconciliation retires superseded local package work', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(await _run(harness, 'runner-1'), isTrue);
    expect(
      await harness.batch.acceptReviewed(
        jobId: job.id,
        isCurrent: _alwaysCurrent,
      ),
      isTrue,
    );

    // The accepted graph came from cloud while this device still had the same
    // deterministic package in review.
    await (harness.db.update(
      harness.db.memoryConsolidationJobRows,
    )..where((row) => row.id.equals(job.id))).write(
      const MemoryConsolidationJobRowsCompanion(
        status: Value('review_pending'),
      ),
    );
    await (harness.db.update(
      harness.db.memoryConsolidationJobItemRows,
    )..where((row) => row.jobId.equals(job.id))).write(
      const MemoryConsolidationJobItemRowsCompanion(
        status: Value('review_pending'),
      ),
    );

    await harness.jobRepo.reconcileAfterSync(
      _sessionId,
      sourceContextChanged: false,
      registryChanged: true,
    );

    expect((await harness.job(job.id))!.status, 'completed');
    expect(
      (await harness.jobRepo.getItems(
        job.id,
      )).every((item) => item.status == 'accepted'),
      isTrue,
    );

    final contextHarness = await _makeHarness();
    final contextBook = await _seedBook(contextHarness);
    final stale = await contextHarness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: contextBook.entries,
    );
    expect(await _run(contextHarness, 'runner-2'), isTrue);
    final messages =
        (jsonDecode(
                  (await (contextHarness.db.select(
                            contextHarness.db.chatSessions,
                          )..where((row) => row.sessionId.equals(_sessionId)))
                          .getSingle())
                      .messagesJson,
                )
                as List)
            .map((item) => Map<String, dynamic>.from(item as Map))
            .toList();
    messages.add(
      const ChatMessage(
        id: 'unrelated-message',
        role: 'user',
        content: 'An unrelated synced append.',
      ).toJson(),
    );
    await (contextHarness.db.update(
      contextHarness.db.chatSessions,
    )..where((row) => row.sessionId.equals(_sessionId))).write(
      ChatSessionsCompanion(messagesJson: Value(jsonEncode(messages))),
    );
    await contextHarness.jobRepo.reconcileAfterSync(
      _sessionId,
      sourceContextChanged: true,
      registryChanged: false,
    );
    expect((await contextHarness.job(stale.id))!.status, 'review_pending');

    messages.first['content'] = 'The synced source message changed.';
    await (contextHarness.db.update(
      contextHarness.db.chatSessions,
    )..where((row) => row.sessionId.equals(_sessionId))).write(
      ChatSessionsCompanion(messagesJson: Value(jsonEncode(messages))),
    );
    await contextHarness.jobRepo.reconcileAfterSync(
      _sessionId,
      sourceContextChanged: true,
      registryChanged: false,
    );
    expect((await contextHarness.job(stale.id))!.status, 'cancelled');
    expect(
      (await contextHarness.job(stale.id))!.lastError,
      'source_context_changed',
    );
  });

  test(
    'unrelated swipe and book metadata preserve accepted and queued work',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final registry = MemoryEventRegistryRepo(harness.db);
      await _acceptSeedEvent(registry, 'accepted-first', [book.entries.first]);
      final job = await harness.batch.enqueue(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: [book.entries.last],
      );

      await harness.repo.deleteSwipeAndShift(
        sessionId: _sessionId,
        messageId: 'unrelated-message',
        removedSwipeId: 0,
      );
      final after = (await harness.repo.getBySessionId(_sessionId))!;
      expect(after.entries, book.entries);
      await harness.repo.put(
        after.copyWith(
          entries: [
            for (final entry in after.entries) entry.copyWith(locked: true),
          ],
        ),
      );

      expect((await harness.job(job.id))!.status, 'pending');
      expect(
        await registry.getInvalidations(
          sessionId: _sessionId,
          branchId: _sessionId,
        ),
        isEmpty,
      );
    },
  );

  test('editing a source retires only packages that use it', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    Future<MemoryConsolidationJobRow> enqueue(MemoryEntry entry) => harness
        .batch
        .enqueue(sessionId: _sessionId, branchId: _sessionId, entries: [entry]);
    final affected = await enqueue(book.entries.first);
    final unaffected = await enqueue(book.entries.last);

    await harness.repo.reviseEntry(
      sessionId: _sessionId,
      expected: book.entries.first,
      proposed: book.entries.first.copyWith(content: 'Updated source.'),
    );

    expect((await harness.job(affected.id))!.status, 'cancelled');
    expect(
      (await harness.job(affected.id))!.lastError,
      'source_context_changed',
    );
    expect(await harness.job(unaffected.id), unaffected);
  });

  test('enqueuePending drops sources without eligible provenance', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final foreign = _foreignEntry();
    await harness.repo.put(book.copyWith(entries: [...book.entries, foreign]));

    final job = await harness.batch.enqueuePending(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: [...book.entries, foreign],
    );

    expect(job, isNotNull);
    final items = await harness.jobRepo.getItems(job!.id);
    expect(items, hasLength(2));
    expect(
      items.map((item) => item.memoryEntryId),
      isNot(contains(foreign.id)),
    );
  });

  test('isEligibleSource mirrors the single-entry provenance bar', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);

    expect(
      MemoryConsolidationBatchService.isEligibleSource(
        book.entries.first,
        _sessionId,
      ),
      isTrue,
    );
    expect(
      MemoryConsolidationBatchService.isEligibleSource(
        _foreignEntry(),
        _sessionId,
      ),
      isFalse,
    );
    expect(
      MemoryConsolidationBatchService.isEligibleSource(
        book.entries.first.copyWith(activeRevisionId: 'missing-revision'),
        _sessionId,
      ),
      isFalse,
    );
  });

  test('re-enqueuing a cancelled package revives it for redraft', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);

    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(await _run(harness, 'runner-1'), isTrue);
    expect(await harness.batch.reject(job.id), isTrue);
    expect((await harness.job(job.id))!.status, 'cancelled');

    final revived = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(revived.id, job.id);
    expect(revived.status, 'pending');
    expect(revived.packageDraftJson, isNull);
    expect(
      (await harness.jobRepo.getItems(
        job.id,
      )).every((item) => item.status == 'pending'),
      isTrue,
    );

    // The revived package redrafts and reaches review again.
    expect(await _run(harness, 'runner-2'), isTrue);
    expect((await harness.job(job.id))!.status, 'review_pending');
  });

  test(
    'automatic enqueue does not revive a rejected package or call transport',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      final job = await harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      expect(await _run(harness, 'runner-1'), isTrue);
      expect(harness.transport.calls, 1);
      expect(await harness.batch.reject(job!.id), isTrue);

      expect(
        await harness.batch.enqueuePending(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: book.entries,
        ),
        isNull,
      );
      expect(await _run(harness, 'runner-2'), isFalse);
      expect(harness.transport.calls, 1);
      expect((await harness.job(job.id))!.status, 'cancelled');
    },
  );

  test('planScan slices eligible sources into bounded packages', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 5);

    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
      maxEntriesPerPackage: 2,
    );

    expect(plan.eligibleCount, 5);
    expect(plan.coveredCount, 0);
    expect(plan.ineligibleCount, 0);
    expect(plan.packages, hasLength(3));
    expect(plan.packages.map((p) => p.entries.map((e) => e.id).toList()), [
      ['batch-entry-1', 'batch-entry-2'],
      ['batch-entry-3', 'batch-entry-4'],
      ['batch-entry-5'],
    ]);
    expect(plan.packages.every((p) => p.estimatedChars > 0), isTrue);
  });

  test(
    'planScan respects the character budget without dropping sources',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness, count: 3, contentSize: 3000);

      final plan = await harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        maxPackageChars: 5000,
      );

      expect(plan.packages, hasLength(3));
      expect(
        plan.packages.every((package) => package.entries.length == 1),
        isTrue,
      );
      expect(
        plan.packages
            .expand((package) => package.entries)
            .map((entry) => entry.id)
            .toSet(),
        {'batch-entry-1', 'batch-entry-2', 'batch-entry-3'},
      );
    },
  );

  test(
    'threshold and scan share deterministic oldest-first boundaries',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness, count: 5);
      final firstPairTokens = book.entries
          .take(2)
          .map(MemoryConsolidationBatchPlanner.estimatedEntryTokens)
          .fold<int>(0, (sum, tokens) => sum + tokens);
      final budget = MemoryConsolidationRequestBudget(
        contextTokens:
            firstPairTokens + kMemoryConsolidationFramingReserveTokens + 4096,
        outputReserveTokens: 4096,
      );
      final scan = await harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries.reversed.toList(),
        budget: budget,
      );
      expect(
        scan.packages.map(
          (package) => package.entries.map((e) => e.id).toList(),
        ),
        [
          ['batch-entry-1', 'batch-entry-2'],
          ['batch-entry-3', 'batch-entry-4'],
          ['batch-entry-5'],
        ],
      );

      await harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries.reversed.toList(),
        budget: budget,
      );
      final jobs = (await harness.jobRepo.getSessionJobs(_sessionId)).reversed;
      final actual = <List<String>>[];
      for (final job in jobs) {
        actual.add(
          (await harness.jobRepo.getItems(
            job.id,
          )).map((item) => item.memoryEntryId).toList(),
        );
      }
      expect(actual, [
        ['batch-entry-1', 'batch-entry-2'],
        ['batch-entry-3', 'batch-entry-4'],
        ['batch-entry-5'],
      ]);
    },
  );

  test(
    'API budget reserves output and custom endpoints use bounded fallback',
    () {
      final selected = MemoryConsolidationRequestBudget.forApi(
        settings: const MemoryBookApiSettings(),
        config: _config.copyWith(contextSize: 10000, maxTokens: 2000),
      );
      expect(selected.contextTokens, 10000);
      expect(selected.outputReserveTokens, 2000);
      expect(selected.packTokenLimit, 6976);

      final custom = MemoryConsolidationRequestBudget.forApi(
        settings: const MemoryBookApiSettings(
          generationSource: 'custom',
          generationMaxTokens: 3000,
        ),
        config: null,
      );
      expect(custom.contextTokens, kMemoryConsolidationCustomContextFallback);
      expect(custom.packTokenLimit, 12360);
    },
  );

  test('oversized source fails durably before transport', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 1, contentSize: 12000);
    await harness.container
        .read(chatRepoProvider)
        .put(
          ChatSession(
            id: _sessionId,
            characterId: _characterId,
            sessionIndex: 0,
            messages: [
              ChatMessage(
                id: 'batch-message-1',
                role: 'assistant',
                content: book.entries.single.content,
                swipeId: 1,
                agentSwipeId: 2,
                time: '13.04.2026 · RP_Day 3 · 21:54',
              ),
            ],
          ),
        );
    final job = await harness.batch.enqueuePending(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    final constrained = _config.copyWith(contextSize: 2048, maxTokens: 1024);

    await expectLater(
      harness.batch.runOnce(
        ownerId: 'runner-oversized',
        leaseDurationSeconds: 60,
        settings: const MemoryBookApiSettings(),
        apiResolver: _resolver(constrained),
        originalStamp: null,
        isCurrent: _alwaysCurrent,
      ),
      throwsA(isA<MemoryConsolidationPackTooLargeException>()),
    );
    expect(harness.transport.calls, 0);
    final stored = (await harness.job(job!.id))!;
    expect(stored.status, 'failed');
    expect(stored.lastError, 'source_pack_exceeds_context_budget');
    expect(
      (await harness.jobRepo.getItems(job.id)).single.lastError,
      'source_pack_exceeds_context_budget',
    );
  });

  test('planScan treats accepted sources as covered', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);

    final job = await harness.batch.enqueue(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(await _run(harness, 'runner-1'), isTrue);
    expect(
      await harness.batch.acceptReviewed(
        jobId: job.id,
        isCurrent: _alwaysCurrent,
      ),
      isTrue,
    );

    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );

    expect(plan.eligibleCount, 0);
    expect(plan.coveredCount, 2);
    expect(plan.packages, isEmpty);
  });

  test(
    'scan skips unverifiable sources even if they changed after preview',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness);
      Future<MemoryConsolidationScanPlan> plan() => harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      final preview = await plan();
      expect(preview.eligibleCount, 2);

      await _changeSecondSourceTime(harness, book);

      final current = await plan();
      expect(current.ineligibleCount, 1);
      expect(current.packages.single.entries.map((entry) => entry.id), [
        book.entries.first.id,
      ]);
      expect(
        await harness.batch.enqueuePending(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: book.entries,
          minCount: 2,
        ),
        isNull,
      );
      final queued = await harness.batch.enqueueScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        plan: preview,
      );
      final items = await harness.jobRepo.getItems(queued.single.id);
      expect(items.single.memoryEntryId, book.entries.first.id);
      expect(harness.transport.calls, 0);
    },
  );

  test('explicit scan queues verified inherited entries only', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, originSessionId: 'parent');
    await _changeSecondSourceTime(harness, book);
    expect(
      await harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        minCount: 1,
      ),
      isNull,
    );
    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(plan.eligibleCount, 1);
    expect(plan.ineligibleCount, 1);
    final queued = await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: plan,
    );
    final item = (await harness.jobRepo.getItems(queued.single.id)).single;
    expect(item.memoryEntryId, book.entries.first.id);
    final pack = await harness.batch.packBuilder.build(
      sessionId: _sessionId,
      branchId: _sessionId,
      proposedEventId: item.proposedEventId,
      memoryEntryIds: [item.memoryEntryId],
    );
    expect(pack!.sources.single.sourceManifest.originSessionId, 'parent');
  });

  test(
    'verified inherited scan reaches review and accepts in this branch',
    () async {
      final harness = await _makeHarness();
      final book = await _seedBook(harness, originSessionId: 'parent');
      Future<MemoryConsolidationScanPlan> plan() => harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      );
      final queued = await harness.batch.enqueueScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        plan: await plan(),
      );
      final job = queued.single;
      expect(await _run(harness, 'inherited-scan'), isTrue);
      expect(harness.transport.calls, 1);
      expect((await harness.job(job.id))!.status, 'review_pending');
      expect(
        await harness.batch.acceptReviewed(
          jobId: job.id,
          isCurrent: _alwaysCurrent,
        ),
        isTrue,
      );
      final events = await harness.db.select(harness.db.memoryEventRows).get();
      expect(events, hasLength(2));
      expect(
        events.every(
          (event) =>
              event.sessionId == _sessionId && event.branchId == _sessionId,
        ),
        isTrue,
      );
      final after = await plan();
      expect(after.eligibleCount, 0);
      expect(after.coveredCount, 2);
    },
  );

  for (final cancelFirst in [false, true]) {
    test(
      'source-failure retry retains the exact subset (cancelled: $cancelFirst)',
      () async {
        final harness = await _makeHarness();
        final book = await _seedBook(harness);
        final job = await harness.batch.enqueue(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: book.entries,
        );
        final original = await harness.jobRepo.getItems(job.id);
        await _changeSecondSourceTime(harness, book);
        await expectLater(_run(harness, 'runner-old'), throwsStateError);
        final failed = (await harness.job(job.id))!;
        expect(failed.lastError, 'package_source_unavailable');
        expect(harness.transport.calls, 0);
        if (cancelFirst) {
          expect(
            await harness.jobRepo.cancel(
              job.id,
              expectedVersion: failed.version,
            ),
            isTrue,
          );
        }
        final displayed = (await harness.job(job.id))!;

        expect(
          await harness.batch.retryPackage(displayed),
          MemoryConsolidationRetryResult.queuedSubset,
        );
        expect(
          await harness.batch.retryPackage(displayed),
          MemoryConsolidationRetryResult.changed,
        );
        final jobs = await harness.jobRepo.getSessionJobs(_sessionId);
        final replacement = jobs.singleWhere((job) => job.status == 'pending');
        expect(replacement.id, isNot(job.id));
        final retained = (await harness.jobRepo.getItems(
          replacement.id,
        )).single;
        expect(retained.memoryEntryId, original.first.memoryEntryId);
        expect(retained.revisionId, original.first.revisionId);
        expect(retained.fingerprint, original.first.fingerprint);
        expect(retained.proposedEventId, original.first.proposedEventId);
        expect((await harness.job(job.id))?.status, 'cancelled');
        expect(await harness.jobRepo.getItems(job.id), hasLength(2));
        expect(await harness.eventCount(), 0);
      },
    );
  }

  test('enqueueScan is idempotent and revives cancelled packages', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 4);

    Future<MemoryConsolidationScanPlan> plan() => harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
      maxEntriesPerPackage: 2,
    );

    final rows = await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: await plan(),
    );
    expect(rows, hasLength(2));
    expect(rows.every((row) => row.status == 'pending'), isTrue);

    final again = await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: await plan(),
    );
    // The existing queue owns these snapshots; the repeated scan adds no jobs.
    expect(again, isEmpty);
    expect(await harness.jobRepo.getSessionJobs(_sessionId), hasLength(2));

    // A rejected package is revived by the next scan of the same sources.
    expect(await harness.batch.reject(rows.first.id), isTrue);
    final revived = await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: await plan(),
    );
    expect(revived.first.id, rows.first.id);
    expect(revived.first.status, 'pending');
    expect(await harness.jobRepo.getSessionJobs(_sessionId), hasLength(2));
  });

  test('changed fingerprint gets a new package and event id', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 1);
    final original = book.entries.single;
    final originalPlan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: [original],
    );
    final oldJob = (await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: originalPlan,
    )).single;
    final oldItem = (await harness.jobRepo.getItems(oldJob.id)).single;
    expect(
      await harness.jobRepo.cancel(oldJob.id, reason: 'source_context_changed'),
      isTrue,
    );

    final previousRevision = original.revisions.single;
    final currentRevision = previousRevision.copyWith(
      content: '${previousRevision.content} Updated.',
      createdAt: 2,
    );
    final changed = original.copyWith(
      content: currentRevision.content,
      activeRevisionId: currentRevision.id,
      revisions: [currentRevision],
    );
    await (harness.db.update(
      harness.db.memoryBookRows,
    )..where((row) => row.sessionId.equals(_sessionId))).write(
      MemoryBookRowsCompanion(
        entriesJson: Value(jsonEncode([changed.toJson()])),
      ),
    );
    final currentPlan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: [changed],
    );
    final rebuilt = (await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: currentPlan,
    )).single;

    expect(rebuilt.id, isNot(oldJob.id));
    expect(rebuilt.status, 'pending');
    final rebuiltItem = (await harness.jobRepo.getItems(rebuilt.id)).single;
    expect(rebuiltItem.revisionId, currentRevision.id);
    expect(rebuiltItem.fingerprint, isNot(oldItem.fingerprint));
    expect(rebuiltItem.proposedEventId, isNot(oldItem.proposedEventId));
    final jobs = await harness.jobRepo.getSessionJobs(_sessionId);
    expect(jobs, hasLength(2));
    expect(jobs.singleWhere((job) => job.id == oldJob.id).status, 'cancelled');
  });

  test('threshold counts only sources not already queued', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 4);
    Future<MemoryConsolidationJobRow?> enqueue(int count) =>
        harness.batch.enqueuePending(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: book.entries.take(count).toList(),
          minCount: 2,
        );

    final first = await enqueue(2);
    expect(first, isNotNull);
    expect(await enqueue(3), isNull);
    final second = await enqueue(4);
    expect(second, isNotNull);
    expect(second!.id, isNot(first!.id));
    expect(
      (await harness.jobRepo.getItems(
        second.id,
      )).map((item) => item.memoryEntryId),
      ['batch-entry-3', 'batch-entry-4'],
    );
    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    expect(plan.reservedCount, 4);
    expect(plan.eligibleCount, 0);
    expect(plan.packages, isEmpty);
  });

  test('stale scan drops only snapshots reserved after its dry run', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 4);
    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
      maxEntriesPerPackage: 2,
    );
    await harness.batch.enqueuePending(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries.take(3).toList(),
    );
    final rows = await harness.batch.enqueueScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      plan: plan,
    );
    expect(rows, hasLength(1));
    expect(
      (await harness.jobRepo.getItems(rows.single.id)).single.memoryEntryId,
      'batch-entry-4',
    );
    expect(
      await harness.batch.enqueueScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        plan: plan,
      ),
      isEmpty,
    );
    expect(await harness.jobRepo.getSessionJobs(_sessionId), hasLength(2));
  });

  test('concurrent threshold and scan reserve each snapshot once', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness, count: 4);
    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
      maxEntriesPerPackage: 2,
    );
    await Future.wait<Object?>([
      harness.batch.enqueuePending(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
      ),
      harness.batch.enqueueScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        plan: plan,
      ),
    ]);
    final items = <MemoryConsolidationJobItemRow>[];
    for (final job in await harness.jobRepo.getSessionJobs(_sessionId)) {
      items.addAll(await harness.jobRepo.getItems(job.id));
    }
    expect(items, hasLength(4));
    expect(items.map((item) => item.memoryEntryId).toSet(), hasLength(4));
  });

  test('stale scan rechecks coverage after reviewed acceptance', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);
    final plan = await harness.batch.planScan(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    final job = await harness.batch.enqueuePending(
      sessionId: _sessionId,
      branchId: _sessionId,
      entries: book.entries,
    );
    await _run(harness, 'runner-1');
    await harness.batch.acceptReviewed(
      jobId: job!.id,
      isCurrent: _alwaysCurrent,
    );
    expect(
      await harness.batch.enqueueScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        plan: plan,
      ),
      isEmpty,
    );
    expect(await harness.jobRepo.getSessionJobs(_sessionId), hasLength(1));
  });

  for (final status in ['running', 'review_pending', 'failed']) {
    test(
      '$status sources are not automatically revived after cancellation',
      () async {
        final harness = await _makeHarness();
        final book = await _seedBook(harness);
        final job = await harness.batch.enqueuePending(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: book.entries,
        );
        if (status == 'running') {
          await harness.jobRepo.claimNext(
            ownerId: 'runner-1',
            leaseDurationSeconds: 60,
          );
        } else if (status == 'failed') {
          harness.transport.failNext = true;
          await expectLater(_run(harness, 'runner-1'), throwsException);
        } else {
          await _run(harness, 'runner-1');
        }
        expect((await harness.job(job!.id))!.status, status);
        expect(
          await harness.batch.enqueuePending(
            sessionId: _sessionId,
            branchId: _sessionId,
            entries: book.entries,
          ),
          isNull,
        );
        expect(
          (await harness.batch.planScan(
            sessionId: _sessionId,
            branchId: _sessionId,
            entries: book.entries,
          )).reservedCount,
          2,
        );
        await harness.batch.reject(job.id);
        final automatic = await harness.batch.enqueuePending(
          sessionId: _sessionId,
          branchId: _sessionId,
          entries: book.entries,
        );
        expect(automatic, isNull);
        expect((await harness.job(job.id))!.status, 'cancelled');
      },
    );
  }

  test('planScan validates its bounds', () async {
    final harness = await _makeHarness();
    final book = await _seedBook(harness);

    await expectLater(
      harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        maxEntriesPerPackage: 0,
      ),
      throwsArgumentError,
    );
    await expectLater(
      harness.batch.planScan(
        sessionId: _sessionId,
        branchId: _sessionId,
        entries: book.entries,
        maxPackageChars: 999,
      ),
      throwsArgumentError,
    );
  });
}
