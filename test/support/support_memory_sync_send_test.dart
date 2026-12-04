import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/repositories/memory_consolidation_job_repo.dart';
import 'package:glaze_flutter/core/support/cloud_sync_observation.dart';

import 'helpers/support_automatic_sources_fixture.dart';

void main() {
  for (final (granted, target) in [
    (true, 'queue'),
    (true, 'registry'),
    (true, 'sync'),
    (false, 'sync'),
  ]) {
    test(
      'ordinary Send reads $target only with consent: $granted',
      () async {
        var observations = 0;
        await automaticSourcesTest(
          (f) async {
            final db = f.native.db;
            await db.customStatement(
              "INSERT INTO characters(char_id,name,hidden) VALUES('sync-card','Card',0)",
            );
            await db.customStatement('''INSERT INTO chat_sessions
          (session_id,character_id,session_index,messages_json)
          VALUES('sync-session','sync-card',0,'[]')''');
            await MemoryConsolidationJobRepo(db).createOrGet(
              sessionId: 'sync-session',
              branchId: 'sync-session',
              requestKey: 'PRIVATE_JOB_KEY',
              items: [
                MemoryConsolidationJobItemInput(
                  memoryEntryId: 'PRIVATE_ENTRY',
                  revisionId: 'PRIVATE_REVISION',
                  fingerprint: 'a' * 64,
                  proposedEventId: 'PRIVATE_PROPOSED_EVENT',
                ),
              ],
            );
            await db.customStatement(
              '''INSERT INTO memory_event_rows
          (id,session_id,branch_id,kind,description,state,status,revision,
           accepted_at,accepted_by,created_at)
          VALUES('PRIVATE_EVENT_ID','sync-session','sync-session','promise',
                 'PRIVATE_MEMORY_PROSE','open','active',2,1700000000,'user',1700000000)''',
            );

            await db.customStatement(
              '''INSERT INTO memory_event_source_rows
              (id,event_id,session_id,branch_id,memory_entry_id,revision_id,
               fingerprint,source_manifest_json,message_ids_json)
              VALUES('PRIVATE_SOURCE','PRIVATE_EVENT_ID','sync-session','sync-session',
                     'PRIVATE_ENTRY','PRIVATE_REVISION',?,?,?)''',
              [
                'a' * 64,
                jsonEncode({
                  'version': 1,
                  'originSessionId': 'sync-session',
                  'messages': [
                    {
                      'messageId': 'PRIVATE_MESSAGE',
                      'swipeId': 0,
                      'agentSwipeId': 0,
                      'contentHash': 'c' * 64,
                    },
                  ],
                  'invalidated': false,
                }),
                '["PRIVATE_MESSAGE"]',
              ],
            );

            final targets = const [
              (
                'queue',
                'Maintenance status: cleanup, cursors, leases and Memory consolidation',
                'Saved Memory consolidation packages',
              ),
              (
                'registry',
                'Accepted Memory event registry sync metadata (no Memory prose)',
                'Accepted event sync participation',
              ),
              (
                'sync',
                'Cloud sync local status (no remote verification)',
                null,
              ),
            ].where((entry) => entry.$1 == target).toList();
            final expectedObservations = granted && target == 'sync' ? 1 : 0;
            final handles = <String, String>{};
            var stage = 0;
            var catalogId = 'catalog';
            f.script = (round) {
              if (round == 1) {
                return AutomaticSourcesFixture.calls([
                  (
                    'catalog',
                    'astoria_sources_list',
                    {'domain': 'applicationData'},
                  ),
                ]);
              }
              if (!granted) {
                expect(round, 2);
                expect(f.result('catalog')['ok'], isFalse);
                expect(observations, 0);
                return AutomaticSourcesFixture.answer();
              }
              switch (stage) {
                case 0:
                  final catalog = f.result(catalogId)['data'] as Map;
                  for (final (id, label, _) in targets) {
                    for (final piece in catalog['pieces'] as List) {
                      if (piece['label'] == label) {
                        handles[id] = piece['source'] as String;
                      }
                    }
                  }
                  if (handles.length != targets.length &&
                      catalog['nextCursor'] != null) {
                    catalogId = 'catalog-$round';
                    return AutomaticSourcesFixture.calls([
                      (
                        catalogId,
                        'astoria_sources_list',
                        {
                          'domain': 'applicationData',
                          'cursor': catalog['nextCursor'],
                        },
                      ),
                    ]);
                  }
                  expect(handles, hasLength(targets.length));
                  expect(observations, 0);
                  stage++;
                  return AutomaticSourcesFixture.calls([
                    for (final (id, _, _) in targets)
                      (
                        '$id-sections',
                        'astoria_source_contents',
                        {'source': handles[id]},
                      ),
                  ]);
                case 1:
                  expect(observations, expectedObservations);
                  stage++;
                  return AutomaticSourcesFixture.calls([
                    for (final (id, _, title) in targets)
                      (
                        '$id-rows',
                        'astoria_source_contents',
                        {
                          'source': handles[id],
                          'section': (f.body('$id-sections')['pieces'] as List)
                              .singleWhere(
                                (p) =>
                                    title == null ||
                                    jsonEncode(p).contains(title),
                              )['selector'],
                        },
                      ),
                  ]);
                case 2:
                  stage++;
                  return AutomaticSourcesFixture.calls([
                    for (final (id, _, _) in targets)
                      (
                        '$id-read',
                        'astoria_source_read',
                        {
                          'source': handles[id],
                          'selector': (f.body('$id-rows')['pieces'] as List)
                              .single['selector'],
                        },
                      ),
                  ]);
                default:
                  expect(stage, 3);
                  expect(observations, expectedObservations);
                  final body = jsonEncode(f.body('$target-read'));
                  switch (target) {
                    case 'queue':
                      expect(body, contains('attemptCount'));
                    case 'registry':
                      expect(body, contains('promise'));
                    case 'sync':
                      expect(body, contains('local_sync_service_only'));
                      expect(body, contains('unknown_not_checked'));
                  }
                  stage++;
                  return AutomaticSourcesFixture.answer();
              }
            };
            final result = await (await f.start(
              text: 'Read local sync and Memory status.',
            )).finished.timeout(const Duration(seconds: 30));
            if (f.scriptError case final error?) {
              Error.throwWithStackTrace(error, f.scriptStack!);
            }
            expect(
              stage,
              granted ? 4 : 0,
              reason:
                  '${result.reason}; posts=${f.wire.length}; '
                  '${f.activity.map((a) => a.detail).toList()}',
            );
            expect(observations, expectedObservations);
            if (granted) {
              expect(result.message?.status, 'complete');
            } else {
              expect(f.wire, hasLength(2));
              expect(
                jsonEncode(f.wire.last),
                isNot(contains('local_sync_service_only')),
              );
            }
            expect(jsonEncode(f.wire), isNot(contains('PRIVATE_')));
          },
          grant: granted,
          observeCloudSync: () {
            observations++;
            return CloudSyncObservation((
              backend: CloudSyncBackend.gdrive,
              phase: CloudSyncPhase.idle,
              connected: false,
              hasConflicts: false,
              lastSyncEpochMilliseconds: null,
            ), () => true);
          },
        );
      },
      skip: !Platform.isWindows,
    );
  }
}
