import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/repositories/llm_request_capture_repo.dart';
import 'package:glaze_flutter/core/llm/diagnostics/generation_runtime_call_facts.dart';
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
  for (final exactCapture in [false, true]) {
    backupLoopTest(
      'ordinary Astoria Send reads Recall decisions (exact capture: $exactCapture)',
      (tester, f) async {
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
            recall: null,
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
          const context = LlmCaptureContext(
            stage: 'main',
            sessionId: 'PRIVATE_RECALL_SESSION',
            pipelineRunId: 'turn:v2:$run',
            callId: 'call:main:v2:$run',
            attempt: 1,
          );
          final repo = LlmRequestCaptureRepo(f.native.db);
          if (exactCapture) {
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
                  'recallText': resolution.content!,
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
                (
                  'catalog',
                  'astoria_sources_list',
                  <String, Object?>{'domain': 'applicationData'},
                ),
              ],
              2 => [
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
                        'recordedRawRecallFragments',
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
          text: 'Why did a Raw Recall fragment make it into the context?',
        );
        final finished = await f.finish(tester);
        if (scriptError case final error?) {
          Error.throwWithStackTrace(error, scriptTrace!);
        }
        expect(finished.status, 'complete', reason: finished.body);
        expect(f.wire, hasLength(5));
        final outgoing = jsonEncode(f.wire);
        for (final private in [
          'PRIVATE_PACKED_TEXT',
          'PRIVATE_VISIBLE_TEXT',
          'PRIVATE_MESSAGE_ID',
          'PRIVATE_VISIBLE_ID',
          'PRIVATE_RECALL_',
          'captureBlockDigest',
        ]) {
          expect(outgoing, isNot(contains(private)));
        }
      },
    );
  }
}
