import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/repositories/llm_request_capture_repo.dart';
import 'package:glaze_flutter/core/llm/diagnostics/generation_runtime_call_facts.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_memory_entries.dart';
import 'package:glaze_flutter/core/models/memory_book.dart';
import 'package:glaze_flutter/core/models/memory_entry_revisions.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_recall_facts.dart';
import 'package:glaze_flutter/core/llm/diagnostics/recorded_recall_fragment_decisions.dart';
import 'package:glaze_flutter/core/llm/prompt/recalled_message_chunk.dart';
import 'package:glaze_flutter/core/llm/prompt/recalled_messages_resolver.dart';
import 'package:glaze_flutter/core/llm/transport/chat_transport_request.dart';
import 'package:glaze_flutter/core/llm/transport/llm_call_event.dart';
import 'package:glaze_flutter/core/llm/transport/llm_capture_context.dart';
import 'package:glaze_flutter/core/llm/transport/llm_request_capture.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';

import '../helpers/support_automatic_sources_fixture.dart';
import '../support_app_backup_loop_fixture.dart';

void main() {
  test('ranking trace refuses inconsistent final retrieval positions', () {
    const first = {
      'candidatePosition': 1,
      'retrievalDecision': 'semantic',
      'rankedPosition': 1,
    };
    const second = {
      'candidatePosition': 2,
      'retrievalDecision': 'lexical',
      'rankedPosition': 2,
    };
    Map<String, Object?> facts(List<Map<String, Object?>> rows) =>
        RecordedRecallFacts.fromPacking(
          recall: {
            'reason': 'success',
            'candidateCount': 2,
            'retrievalDecisions': {'consideredCount': 2, 'candidates': rows},
          },
          packing: const {
            'reason': 'empty',
            'candidates': 2,
            'visibleRejected': 2,
            'duplicates': 0,
            'selected': <Object?>[],
          },
          originalBlock: null,
          finalBlock: null,
          requestMessageIndex: null,
        )!;
    expect(facts([first, second]), contains('retrievalDecisions'));
    expect(
      facts([
        first,
        {...second, 'retrievalDecision': 'continuity_pair'},
      ]),
      isNot(contains('retrievalDecisions')),
    );
    expect(
      facts([
        first,
        {'candidatePosition': 2, 'retrievalDecision': 'continuity_overlap'},
      ]),
      isNot(contains('retrievalDecisions')),
    );
  });

  test('invalid ranking details are dropped without dropping packing', () {
    final packing = RecordedRecallFacts.fromPacking(
      recall: const {'reason': 'belowThreshold', 'candidateCount': 0},
      packing: const {
        'reason': 'empty',
        'candidates': 0,
        'visibleRejected': 0,
        'duplicates': 0,
        'selected': <Object?>[],
      },
      originalBlock: null,
      finalBlock: null,
      requestMessageIndex: null,
    )!;
    for (final row in [
      {'candidatePosition': 2, 'retrievalDecision': 'below_threshold'},
      {'candidatePosition': 1, 'retrievalDecision': 'PRIVATE_QUERY'},
      {
        'candidatePosition': 1,
        'retrievalDecision': 'below_threshold',
        'text': 'PRIVATE_TEXT',
      },
      {
        'candidatePosition': 1,
        'retrievalDecision': 'semantic',
        'rankedPosition': 1,
      },
    ]) {
      expect(
        RecordedRecallFacts.validate({
          ...packing,
          'retrievalDecisions': {
            'consideredCount': 1,
            'candidates': [row],
          },
        }),
        packing,
      );
    }
  });

  for (final (exactCapture, readRetrieval, diagnosis) in [
    (false, false, false),
    (true, false, false),
    (false, true, false),
    (true, true, true),
    (false, false, true),
    (false, true, true),
  ]) {
    backupLoopTest('ordinary Astoria Send reads Recall decisions '
        '(exact capture: $exactCapture, retrieval: $readRetrieval, diagnosis: $diagnosis)', (
      tester,
      f,
    ) async {
      final join = diagnosis && readRetrieval;
      final entry = MemoryEntryRevisions.initialize(
        const MemoryEntry(
          id: 'PRIVATE_ENTRY_ID',
          title: 'Synthetic pine',
          content: 'PRIVATE_STORY',
        ),
      );
      final digest = RecordedMemoryEntries.fingerprint(
        'PRIVATE_RECALL_SESSION',
        entry,
      )!;
      await backupLoopReal(tester, () async {
        await f.native.permissions.initializeGlobalFromNative(
          f.native.session,
          isCurrent: () => f.native.rootCurrent,
        );
        await f.native.permissions.setGrantFromNative(
          f.native.session,
          SupportPermission.readApplicationData,
          true,
          isCurrent: () => f.native.rootCurrent,
        );
        final resolution = const RecalledMessagesResolver()
            .resolveWithDiagnostics(
              chunks: const [
                RecalledMessageChunk(
                  text: 'PRIVATE_PACKED_TEXT',
                  messageIds: ['PRIVATE_MESSAGE_ID'],
                ),
                RecalledMessageChunk(
                  text: 'PRIVATE_VISIBLE_TEXT',
                  messageIds: ['PRIVATE_VISIBLE_ID'],
                ),
              ],
              visibleMessageIds: const {'PRIVATE_VISIBLE_ID'},
            );
        final packing = RecordedRecallFacts.fromPacking(
          memoryDecisions: diagnosis && readRetrieval
              ? {
                  'viewpoint': 'manual',
                  'subjects': 1,
                  'deniedEvents': 1,
                  'deniedSpeech': 1,
                  'invalidEvents': 0,
                  'excludedEntries': 1,
                  'restrictedSourceIds': 2,
                  'historyRemoved': 1,
                  'recallSourceFence': true,
                  'scored': 4,
                  'sourceWindowExcluded': 1,
                  'packedEntries': 1,
                  'budgetUnits': 256,
                  'budgetTrimmed': true,
                  'memoryMacroMissing': false,
                  'mode': 'ordinary',
                  'entryDecisions': [
                    {
                      'digest': digest,
                      'decision': 'packed',
                      'keywordMatch': true,
                      'positiveVectorScore': false,
                    },
                  ],
                }
              : null,
          recall: readRetrieval
              ? {
                  'reason': 'success',
                  'candidateCount': 1,
                  'query': 'PRIVATE_RECALL_QUERY',
                  'retrievalDecisions': {
                    'consideredCount': 2,
                    'candidates': [
                      {
                        'candidatePosition': 1,
                        'retrievalDecision': 'below_threshold',
                      },
                      {
                        'candidatePosition': 2,
                        'retrievalDecision': 'semantic',
                        'rankedPosition': 1,
                      },
                    ],
                  },
                }
              : null,
          packing: resolution.diagnostics,
          originalBlock: resolution.content,
          finalBlock: resolution.content,
          requestMessageIndex: 0,
          fragmentDecisions: {
            ...resolution.fragmentDecisions,
            if (exactCapture)
              RecordedRecallFragmentDecisions.captureDigestField:
                  RecordedRecallFragmentDecisions.captureDigest(
                    resolution.content!,
                  ),
          },
        );
        expect(packing, isNotNull);
        final request = ChatTransportRequest(
          endpoint: 'https://example.invalid',
          apiKey: '',
          model: 'fixture',
          maxTokens: 100,
          temperature: 0,
          topP: 1,
          messages: [
            {'role': 'system', 'content': resolution.content!},
          ],
        );
        await f.native.db.customStatement(
          "INSERT INTO characters(char_id,name) VALUES('recall-fixture-character','Recall fixture')",
        );
        await f.native.db.customStatement(
          'INSERT INTO chat_sessions(session_id,character_id,session_index,messages_json) VALUES(?,?,0,?)',
          ['PRIVATE_RECALL_SESSION', 'recall-fixture-character', '[]'],
        );
        const run = '0123456789abcdef0123456789abcdef';
        if (join) {
          final saved = exactCapture
              ? entry
              : MemoryEntryRevisions.prepare(
                  entry.copyWith(content: 'PRIVATE_CHANGED'),
                  entry,
                );
          await f.native.db.customStatement(
            'INSERT INTO memory_book_rows(session_id, entries_json, settings_json, pending_drafts_json, last_processed_message_count, updated_at) VALUES(?,?,?, ?,0,1)',
            [
              'PRIVATE_RECALL_SESSION',
              jsonEncode([saved]),
              '{}',
              '[]',
            ],
          );
        }
        const context = LlmCaptureContext(
          stage: 'main',
          sessionId: 'PRIVATE_RECALL_SESSION',
          pipelineRunId: 'turn:v2:$run',
          callId: 'call:main:v2:$run',
          attempt: 1,
        );
        final repo = LlmRequestCaptureRepo(f.native.db);
        if (exactCapture || (diagnosis && readRetrieval)) {
          await repo.record(
            LlmRequestCaptureEvent(
              sequence: 1,
              createdAt: DateTime.now(),
              protocol: 'protected_recall',
              context: context,
              truncated: false,
              request: {
                'protectedRecallCaptureVersion': 1,
                'recallMessageIndex': 0,
                'exactRecallMessageIndex': 0,
                'recallText': exactCapture
                    ? resolution.content!
                    : 'PRIVATE_OTHER_CAPTURE',
              },
            ),
          );
        }
        await repo.recordCallEvent(
          LlmCallEvent(
            id: 'PRIVATE_RECALL_EVENT',
            createdAt: DateTime.now(),
            context: context,
            kind: 'transport_succeeded',
            status: 'ok',
            statusCode: 200,
            payload: GenerationRuntimeCallFacts.payload(
              request: GenerationRuntimeCallFacts.constructedRequest(request),
              elapsedMs: 3,
              chunkCount: 1,
              firstChunkMs: 1,
              maxChunkGapMs: 0,
              contentOffset: 3,
              reasoningOffset: 0,
              completionReason: 'complete',
              recallPacking: packing,
            ),
          ),
        );
        await f.native.runtime.refresh(resolve: true);
      });
      f.replies.addAll(
        List.generate(5, (_) => AutomaticSourcesFixture.answer()),
      );
      Map<String, dynamic> result(String id) =>
          jsonDecode(
                (f.wire.last['messages'] as List).lastWhere(
                      (m) => m['role'] == 'tool' && m['tool_call_id'] == id,
                    )['content']
                    as String,
              )
              as Map<String, dynamic>;
      List<dynamic> pieces(String id) =>
          (jsonDecode(result(id)['data']['sourceText'] as String)
                  as Map)['pieces']
              as List;
      Object? scriptError;
      StackTrace? scriptTrace;
      late String source;

      f.onFetch = (round) async {
        try {
          final calls = switch (round) {
            1 => [
              if (join)
                (
                  'books',
                  'astoria_sources_list',
                  <String, Object?>{'domain': 'memory'},
                ),
              (
                'catalog',
                'astoria_sources_list',
                <String, Object?>{'domain': 'applicationData'},
              ),
            ],
            2 => [
              if (join)
                (
                  'match',
                  'astoria_source_search',
                  <String, Object?>{
                    'source': (result('books')['data']['pieces'] as List)
                        .single['source'],
                    'literal': 'Synthetic pine',
                  },
                ),
              (
                'roots',
                'astoria_source_contents',
                <String, Object?>{
                  'source': source =
                      (result('catalog')['data']['pieces'] as List).singleWhere(
                            (p) =>
                                p['label'] ==
                                'Retained transport requests and call diagnostics',
                          )['source']
                          as String,
                },
              ),
            ],
            3 => [
              (
                'entries',
                'astoria_source_contents',
                <String, Object?>{
                  'source': source,
                  'section': pieces('roots').singleWhere(
                    (p) =>
                        p['label'] == 'Raw Recall evidence and captured text',
                  )['selector'],
                },
              ),
            ],
            4 => [
              (
                'details',
                'astoria_source_read',
                <String, Object?>{
                  'source': source,
                  'selector': pieces('entries').singleWhere(
                    (p) => (p['label'] as String).endsWith(
                      diagnosis
                          ? 'recordedMemoryDiagnosis'
                          : readRetrieval
                          ? 'recordedRawRecallRetrieval'
                          : 'recordedRawRecallFragments',
                    ),
                  )['selector'],
                },
              ),
            ],
            5 => null,
            _ => throw TestFailure('Extra model round: $round'),
          };
          if (calls != null) {
            f.replies[round - 1] = AutomaticSourcesFixture.calls(calls);
          } else {
            final payload =
                pieces('details').single['payload'] as Map<String, dynamic>;
            if (diagnosis) {
              expect(payload['mode'], 'ordinary');
              expect(
                jsonEncode(payload),
                isNot(matches('ledger|canon|stateRouting')),
              );
              expect(
                payload['exactRecallCandidatePositions'],
                exactCapture ? [1] : isEmpty,
              );
              expect(
                payload['unknown'],
                contains('subject_and_secret_identity'),
              );
              if (!readRetrieval) {
                expect(
                  payload['unknown'],
                  contains('memory_decisions_unavailable'),
                );
                expect(payload, isNot(contains('observations')));
                expect(payload['hypotheses'], isEmpty);
              } else {
                final hit = pieces(
                  'match',
                ).singleWhere((p) => p['kind'] == 'memoryEntry');
                final ref = (payload['entryDecisions'] as List)
                    .single['revisionReference'];
                expect(ref, matches(r'^[a-f0-9]{32}$'));
                expect(hit['label'], startsWith('revisionReference '));
                expect(hit['label'] == 'revisionReference $ref', exactCapture);
                expect(payload['observations']['deniedSpeech'], 1);
                expect(
                  payload['hypotheses'],
                  containsAll([
                    'memory_budget_pressure',
                    'viewpoint_filter_may_explain_omission',
                  ]),
                );
                expect(
                  payload['alternatives'],
                  contains('independent_retelling'),
                );
                expect(
                  payload['nextCheck'],
                  exactCapture
                      ? 'compare_same_record_fragment_offsets_with_captured_text'
                      : 'verify_turn_and_retained_request_coverage',
                );
              }
              return;
            }
            if (readRetrieval) {
              expect(payload, {
                'consideredCount': 2,
                'omittedCount': 0,
                'candidates': [
                  {
                    'candidatePosition': 1,
                    'retrievalDecision': 'below_threshold',
                  },
                  {
                    'candidatePosition': 2,
                    'retrievalDecision': 'semantic',
                    'rankedPosition': 1,
                  },
                ],
              });
              return;
            }
            final fragments = (payload['fragments'] as List)
                .cast<Map<String, dynamic>>();
            expect(fragments.map((row) => row['packingDecision']), [
              'packed',
              'already_visible',
            ]);
            expect(
              fragments.first['assemblyStatus'],
              'assembled_before_transport',
            );
            if (exactCapture) {
              expect(fragments.first['captureStart'], isA<int>());
              expect(
                (fragments.first['captureEnd'] as int) -
                    (fragments.first['captureStart'] as int),
                'PRIVATE_PACKED_TEXT'.length,
              );
            } else {
              expect(fragments.first, isNot(contains('captureStart')));
            }
            expect(fragments.last, isNot(contains('captureStart')));
            expect(payload['omittedCount'], 0);
          }
        } catch (error, trace) {
          scriptError = error;
          scriptTrace = trace;
          rethrow;
        }
      };
      await f.start(
        tester,
        picker: false,
        text: diagnosis
            ? 'Why did Karl know the secret? Why was memory omitted?'
            : 'Why did a Raw Recall fragment make it into the context?',
      );
      final finished = await f.finish(tester);
      if (scriptError case final error?) {
        Error.throwWithStackTrace(error, scriptTrace!);
      }
      expect(finished.status, 'complete', reason: finished.body);
      expect(f.wire, hasLength(5));
      final outgoing = jsonEncode(f.wire);
      for (final private in [
        digest,
        'PRIVATE_ENTRY_ID',
        'PRIVATE_STORY',
        'PRIVATE_CHANGED',
        'PRIVATE_PACKED_TEXT',
        'PRIVATE_OTHER_CAPTURE',
        'PRIVATE_VISIBLE_TEXT',
        'PRIVATE_MESSAGE_ID',
        'PRIVATE_VISIBLE_ID',
        'PRIVATE_RECALL_',
        'captureBlockDigest',
      ]) {
        expect(outgoing, isNot(contains(private)));
      }
    });
  }
}
