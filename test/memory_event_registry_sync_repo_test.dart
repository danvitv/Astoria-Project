import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/memory_event_registry_sync_repo.dart';

void main() {
  late AppDatabase source;
  late AppDatabase target;
  late MemoryEventRegistrySyncRepo sourceSync;
  late MemoryEventRegistrySyncRepo targetSync;

  setUp(() async {
    source = AppDatabase.forTesting(NativeDatabase.memory());
    target = AppDatabase.forTesting(NativeDatabase.memory());
    sourceSync = MemoryEventRegistrySyncRepo(source);
    targetSync = MemoryEventRegistrySyncRepo(target);
    await _seedChat(source);
    await _seedChat(target);
  });

  tearDown(() async {
    await source.close();
    await target.close();
  });

  test(
    'exports accepted facts deterministically without private drafts',
    () async {
      await sourceSync.mergeBySessionId('session', _payload('event-b'));
      await sourceSync.mergeBySessionId('session', _payload('event-a'));
      await source.customStatement(
        'INSERT INTO memory_consolidation_job_rows '
        '(id, session_id, branch_id, request_key, package_draft_json, '
        'created_at, updated_at) VALUES (?, ?, ?, ?, ?, 1, 1)',
        [
          'private-job',
          'session',
          'session',
          'request',
          'private Memory Book text',
        ],
      );

      final first = (await sourceSync.getBySessionId('session'))!;
      final second = (await sourceSync.getBySessionId('session'))!;

      expect(first, second);
      expect(
        (first['events'] as List).cast<Map<String, dynamic>>().map(
          (row) => row['id'],
        ),
        ['event-a', 'event-b'],
      );
      expect(jsonEncode(first), isNot(contains('private Memory Book text')));
      expect(first.keys, {
        '__memoryEventRegistry',
        'schemaVersion',
        'sessionId',
        'events',
        'sources',
        'links',
        'invalidations',
      });
    },
  );

  test('imports idempotently and unions independent accepted facts', () async {
    await sourceSync.mergeBySessionId('session', _payload('source-event'));
    await targetSync.mergeBySessionId('session', _payload('target-event'));

    final merged = await targetSync.mergeBySessionId(
      'session',
      (await sourceSync.getBySessionId('session'))!,
    );
    final repeated = await targetSync.mergeBySessionId(
      'session',
      (await sourceSync.getBySessionId('session'))!,
    );

    expect(repeated, merged);
    expect((merged['events'] as List), hasLength(2));
    expect((merged['sources'] as List), hasLength(2));
  });

  test(
    'structured evidence negotiates sync and survives legacy collisions',
    () async {
      final payload = _payload('event');
      (payload['events'] as List).single['semanticsJson'] = jsonEncode({
        'version': 1,
        'claims': [
          {
            'kind': 'witness',
            'value': 'Ari',
            'sourceFingerprint': 'a' * 64,
            'quote': 'Ari witnessed the event.',
          },
        ],
      });
      await expectLater(
        sourceSync.mergeBySessionId('session', payload),
        throwsFormatException,
      );
      payload['schemaVersion'] = 3;
      final structured = await sourceSync.mergeBySessionId('session', payload);
      expect(structured['schemaVersion'], 3);
      expect(
        await targetSync.mergeBySessionId('session', structured),
        structured,
      );

      final merged = await targetSync.mergeBySessionId(
        'session',
        _payload('event'),
      );
      expect(merged['schemaVersion'], 3);
      final events = (merged['events'] as List).cast<Map<String, dynamic>>();
      expect(events, hasLength(2));
      expect(
        events.where((event) => event['semanticsJson'] != null),
        hasLength(1),
      );
      expect(await targetSync.mergeBySessionId('session', merged), merged);
    },
  );

  test(
    'schema v1 proof omission loses lineage without restoring it on merge',
    () async {
      final withProof = _payload('event', extraEvents: [_event('anchor')]);
      (withProof['sources'] as List).add(_source('anchor'));
      (withProof['events'] as List).first['forkEvidenceJson'] = '{"version":2}';
      withProof['links'] = [
        _link('event', 'anchor', acceptedAt: 10)
          ..['forkEvidenceJson'] = '{"version":2}',
      ];
      await sourceSync.mergeBySessionId('session', withProof);
      final wire = (await sourceSync.getBySessionId('session'))!;
      expect(wire['schemaVersion'], 1);
      // A v1 client understands the fact/link rows but drops unknown columns.
      final olderWire = _clone(wire);
      for (final collection in ['events', 'links']) {
        for (final row in olderWire[collection] as List) {
          (row as Map).remove('forkEvidenceJson');
        }
      }
      expect(
        await sourceSync.mergeBySessionId('session', olderWire),
        olderWire,
      );
      expect(await sourceSync.mergeBySessionId('session', wire), olderWire);
    },
  );

  test('legacy event collision preserves both accepted variants', () async {
    await targetSync.mergeBySessionId('session', _payload('collision'));
    final incoming = _payload('new-event', extraEvents: [_event('collision')]);
    final incomingEvents = (incoming['events'] as List)
        .cast<Map<String, dynamic>>();
    incomingEvents.last['description'] = 'different immutable content';
    (incoming['sources'] as List).add(_source('collision'));

    final merged = await targetSync.mergeBySessionId('session', incoming);
    final repeated = await targetSync.mergeBySessionId('session', incoming);

    expect(repeated, merged);
    final events = (merged['events'] as List).cast<Map<String, dynamic>>();
    expect(events, hasLength(3));
    expect(
      events.map((event) => event['description']),
      containsAll(['Accepted collision', 'different immutable content']),
    );
    expect(events.where((event) => event['id'] == 'collision'), isEmpty);
  });

  test(
    'legacy event variants converge independently on both devices',
    () async {
      final first = _payload('collision', extraEvents: [_event('anchor')]);
      (first['sources'] as List).add(_source('anchor'));
      first['links'] = [_link('collision', 'anchor', acceptedAt: 10)];
      first['invalidations'] = [_invalidation('collision')];
      final second = _clone(first);
      ((second['events'] as List).first as Map<String, dynamic>)
        ..['description'] = 'A different accepted interpretation'
        ..['kind'] = 'result';
      await sourceSync.mergeBySessionId('session', first);
      await targetSync.mergeBySessionId('session', second);
      final firstSnapshot = (await sourceSync.getBySessionId('session'))!;
      final secondSnapshot = (await targetSync.getBySessionId('session'))!;

      final firstMerged = await sourceSync.mergeBySessionId(
        'session',
        secondSnapshot,
      );
      final secondMerged = await targetSync.mergeBySessionId(
        'session',
        firstSnapshot,
      );

      expect(secondMerged, firstMerged);
      expect((firstMerged['events'] as List), hasLength(3));
      expect((firstMerged['links'] as List), hasLength(2));
      expect((firstMerged['invalidations'] as List), hasLength(2));
      expect(
        (firstMerged['events'] as List).where(
          (event) => (event as Map<String, dynamic>)['id'] == 'collision',
        ),
        isEmpty,
      );
      expect(
        (firstMerged['links'] as List).where(
          (link) =>
              (link as Map<String, dynamic>)['fromEventId'] == 'collision' ||
              link['toEventId'] == 'collision',
        ),
        isEmpty,
      );
      expect(
        (firstMerged['invalidations'] as List).where(
          (item) =>
              (item as Map<String, dynamic>)['targetType'] == 'event' &&
              item['targetId'] == 'collision',
        ),
        isEmpty,
      );
    },
  );

  test('rewritten legacy identities are revalidated atomically', () async {
    final local = _payload('collision');
    final incoming = _payload('collision');
    ((incoming['events'] as List).single as Map<String, dynamic>)
      ..['description'] = 'A different accepted interpretation'
      ..['kind'] = 'result';
    await targetSync.mergeBySessionId('session', local);
    final migrated = await targetSync.mergeBySessionId('session', incoming);
    final derivedIncomingId =
        (migrated['events'] as List).cast<Map<String, dynamic>>().singleWhere(
              (event) =>
                  event['description'] == 'A different accepted interpretation',
            )['id']
            as String;

    await targetSync.deleteBySessionId('session');
    await targetSync.mergeBySessionId('session', local);
    final poisoned = _payload('collision', extraEvents: [_event('anchor')]);
    ((poisoned['events'] as List).first as Map<String, dynamic>)
      ..['description'] = 'A different accepted interpretation'
      ..['kind'] = 'result';
    final overlappingSource = _source('anchor')..['id'] = derivedIncomingId;
    (poisoned['sources'] as List).add(overlappingSource);

    await expectLater(
      targetSync.mergeBySessionId('session', poisoned),
      throwsFormatException,
    );

    final retained = await targetSync.getBySessionId('session');
    expect((retained!['events'] as List), hasLength(1));
    expect(
      ((retained['events'] as List).single as Map<String, dynamic>)['id'],
      'collision',
    );
  });

  test('same event identity converges acceptance metadata', () async {
    final local = _payload('event');
    final localEvent = (local['events'] as List).single as Map<String, dynamic>;
    localEvent['acceptedAt'] = 20;
    localEvent['acceptedBy'] = 'user-z';
    localEvent['createdAt'] = 20;
    await targetSync.mergeBySessionId('session', local);

    final incoming = _payload('event');
    final incomingEvent =
        (incoming['events'] as List).single as Map<String, dynamic>;
    incomingEvent['acceptedAt'] = 10;
    incomingEvent['acceptedBy'] = 'user-a';
    incomingEvent['createdAt'] = 10;
    final merged = await targetSync.mergeBySessionId('session', incoming);
    await targetSync.mergeBySessionId('session', local);

    final event = (merged['events'] as List).single as Map<String, dynamic>;
    expect(event['acceptedAt'], 10);
    expect(event['acceptedBy'], 'user-a');
    expect(event['createdAt'], 10);
    expect(await targetSync.getBySessionId('session'), merged);
  });

  test('same link identity converges acceptance timestamp', () async {
    final local = _payload('event-a', extraEvents: [_event('event-b')]);
    (local['sources'] as List).add(_source('event-b'));
    local['links'] = [_link('event-a', 'event-b', acceptedAt: 20)];
    await targetSync.mergeBySessionId('session', local);

    final incoming = _clone(local);
    (incoming['links'] as List).single['acceptedAt'] = 10;
    final merged = await targetSync.mergeBySessionId('session', incoming);

    expect(
      ((merged['links'] as List).single as Map<String, dynamic>)['acceptedAt'],
      10,
    );
  });

  test(
    'invalidation identity converges timestamp and rejects cause collision',
    () async {
      final payload = _payload('event');
      payload['invalidations'] = [_invalidation('event')];
      await targetSync.mergeBySessionId('session', payload);
      await targetSync.mergeBySessionId('session', payload);

      final conflicting = _clone(payload);
      (conflicting['invalidations'] as List).single['createdAt'] = 99;
      await targetSync.mergeBySessionId('session', conflicting);
      expect(
        ((await targetSync.getBySessionId('session'))!['invalidations'] as List)
            .single['createdAt'],
        10,
      );

      (conflicting['invalidations'] as List).single['causeMemoryEntryId'] =
          'different-memory';
      await expectLater(
        targetSync.mergeBySessionId('session', conflicting),
        throwsStateError,
      );
    },
  );

  test('rejects malformed or foreign rows before writing', () async {
    final foreign = _payload('event');
    (foreign['events'] as List).single['sessionId'] = 'other';
    await expectLater(
      targetSync.mergeBySessionId('session', foreign),
      throwsFormatException,
    );

    final malformed = _payload('event');
    (malformed['sources'] as List).single['fingerprint'] = 'not-sha256';
    await expectLater(
      targetSync.mergeBySessionId('session', malformed),
      throwsFormatException,
    );
    expect(await targetSync.getBySessionId('session'), isNull);
  });

  test(
    'requires an owning chat and deletes the aggregate child-first',
    () async {
      await target.customStatement(
        'DELETE FROM chat_sessions WHERE session_id = ?',
        ['session'],
      );
      await expectLater(
        targetSync.mergeBySessionId('session', _payload('event')),
        throwsStateError,
      );
      await _seedChat(target);
      await targetSync.mergeBySessionId('session', _payload('event'));

      await targetSync.deleteBySessionId('session');

      expect(await targetSync.getBySessionId('session'), isNull);
      expect(await target.select(target.memoryEventSourceRows).get(), isEmpty);
      expect(
        await target.select(target.memoryEventInvalidationRows).get(),
        isEmpty,
      );
    },
  );
}

Future<void> _seedChat(AppDatabase db) => db.customStatement(
  'INSERT INTO chat_sessions '
  '(session_id, character_id, session_index, messages_json) '
  'VALUES (?, ?, 0, ?)',
  ['session', 'character', '[]'],
);

Map<String, dynamic> _payload(
  String eventId, {
  List<Map<String, dynamic>> extraEvents = const [],
}) => {
  '__memoryEventRegistry': true,
  'schemaVersion': 1,
  'sessionId': 'session',
  'events': [_event(eventId), ...extraEvents],
  'sources': [_source(eventId)],
  'links': <Map<String, dynamic>>[],
  'invalidations': <Map<String, dynamic>>[],
};

Map<String, dynamic> _event(String id) => {
  'id': id,
  'sessionId': 'session',
  'branchId': 'session',
  'kind': 'action',
  'description': 'Accepted $id',
  'state': 'completed',
  'status': 'active',
  'boundaryMessageId': null,
  'boundarySwipeId': null,
  'boundaryAgentSwipeId': null,
  'boundaryOrdinal': null,
  'revision': 1,
  'acceptedAt': 10,
  'acceptedBy': 'user',
  'createdAt': 10,
};

Map<String, dynamic> _source(String eventId) => {
  'id': '$eventId-source',
  'eventId': eventId,
  'sessionId': 'session',
  'branchId': 'session',
  'memoryEntryId': 'memory-$eventId',
  'revisionId': 'revision-$eventId',
  'fingerprint': 'a' * 64,
  'sourceManifestJson': jsonEncode({
    'version': 1,
    'originSessionId': 'session',
    'messages': [
      {
        'messageId': 'message-$eventId',
        'swipeId': 0,
        'agentSwipeId': 0,
        'contentHash': 'b' * 64,
      },
    ],
    'invalidated': false,
  }),
  'messageIdsJson': jsonEncode(['message-$eventId']),
  'sourceSwipeId': 0,
  'sourceAgentSwipeId': 0,
};

Map<String, dynamic> _link(
  String fromEventId,
  String toEventId, {
  required int acceptedAt,
}) => {
  'id': '$fromEventId-$toEventId-link',
  'sessionId': 'session',
  'branchId': 'session',
  'fromEventId': fromEventId,
  'toEventId': toEventId,
  'relation': 'continues',
  'status': 'active',
  'revision': 1,
  'acceptedAt': acceptedAt,
};

Map<String, dynamic> _invalidation(String eventId) => {
  'sessionId': 'session',
  'branchId': 'session',
  'targetType': 'event',
  'targetId': eventId,
  'causeMemoryEntryId': 'memory-$eventId',
  'reason': 'source_changed',
  'createdAt': 10,
};

Map<String, dynamic> _clone(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;
