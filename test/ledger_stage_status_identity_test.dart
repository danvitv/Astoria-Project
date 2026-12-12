import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/llm/studio_ledger_reconciliation.dart';
import 'package:glaze_flutter/core/llm/studio_ledger_service.dart';
import 'package:glaze_flutter/core/llm/studio_turn_config_snapshot.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/pipeline_settings.dart';
import 'package:glaze_flutter/core/models/studio_config.dart';
import 'package:glaze_flutter/core/models/tracker.dart';
import 'package:glaze_flutter/core/state/character_provider.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/core/state/memory_agent_providers.dart';
import 'package:glaze_flutter/core/state/persona_resolution.dart';
import 'package:glaze_flutter/features/chat/abort_handler.dart';
import 'package:glaze_flutter/features/chat/chat_state.dart';
import 'package:glaze_flutter/features/chat/services/stages/ledger_stage.dart';
import 'package:glaze_flutter/features/chat/services/stages/stage_context.dart';
import 'package:glaze_flutter/features/chat/state/post_gen_status_provider.dart';

class _PendingLedger extends Fake implements StudioLedgerService {
  final calls = <Completer<LedgerRunResult>>[];
  final started = List.generate(4, (_) => Completer<void>());
  final manualFlags = <bool>[];
  final invocations = <Map<Symbol, dynamic>>[];
  int reconciliationCalls = 0;

  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName == #run) {
      invocations.add(invocation.namedArguments);
      manualFlags.add(invocation.namedArguments[#isManualRerun] as bool);
      final result = Completer<LedgerRunResult>();
      calls.add(result);
      started[calls.length - 1].complete();
      return result.future;
    }
    if (invocation.memberName == #reconcile) {
      reconciliationCalls++;
      return Future.value(LedgerRunResult(status: 'error'));
    }
    return super.noSuchMethod(invocation);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Ledger keeps run ownership and stamps only a successful regenerated swipe',
    () async {
      SharedPreferences.setMockInitialValues({});
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final service = _PendingLedger();
      final container = ProviderContainer(
        overrides: [
          appDbProvider.overrideWithValue(db),
          studioLedgerServiceProvider.overrideWithValue(service),
          characterByIdProvider('c').overrideWith((ref) => null),
          effectivePersonaForChatProvider((
            charId: 'c',
            sessionId: 's',
          )).overrideWith((ref) => null),
        ],
      );
      addTearDown(db.close);
      addTearDown(container.dispose);

      const assistant = ChatMessage(
        id: 'a',
        role: 'assistant',
        content: 'reply',
      );
      const session = ChatSession(
        id: 's',
        characterId: 'c',
        sessionIndex: 0,
        messages: [assistant],
      );
      await container.read(chatRepoProvider).put(session);
      late AsyncValue<ChatState> state = const AsyncData(
        ChatState(session: session),
      );
      final stageProvider = Provider<LedgerStage>((ref) {
        final abort = AbortHandler(
          ref: ref,
          charId: 'c',
          setState: (next) => state = next,
          getState: () => state,
          mutateSession: (_, _) async => null,
          loadSession: (_) async => null,
        );
        return LedgerStage(
          StageContext(
            ref: ref,
            charId: 'c',
            abortHandler: abort,
            setState: (next) => state = next,
            getState: () => state,
          ),
        );
      });
      final stage = container.read(stageProvider);
      final config = StudioTurnConfigSnapshot(
        config: const StudioConfig(sessionId: 's', enabled: true),
        preset: const StudioPreset(id: 'p'),
        pipelineSettings: const PipelineSettings(),
        apiConfigs: const [],
        activeApiConfig: const ApiConfig(
          id: 'api',
          endpoint: 'https://example.invalid/v1/chat/completions',
          model: 'test',
        ),
      );
      Future<void> run({bool isRegeneration = false}) => stage.run(
        sessionId: 's',
        messages: session.messages,
        genId: 1,
        finalAssistantText: assistant.content,
        targetMessage: assistant,
        isManualRerun: true,
        isRegeneration: isRegeneration,
        studioTurnConfig: config,
      );

      await run(isRegeneration: true);
      expect(service.calls, isEmpty);
      final old = run();
      await service.started[0].future;
      final oldStatus = container.read(postGenStatusProvider);
      final newer = run();
      await service.started[1].future;
      expect(service.manualFlags, [true, true]);
      expect(service.invocations[1][#isRegeneration], isFalse);
      final newStatus = container.read(postGenStatusProvider);
      expect(newStatus.isSameRun(oldStatus), isFalse);

      service.calls[0].complete(LedgerRunResult(status: 'aborted'));
      await old;
      expect(container.read(postGenStatusProvider), same(newStatus));
      expect(container.read(postGenStatusProvider).isActive, isTrue);

      service.calls[1].complete(LedgerRunResult(status: 'aborted'));
      await newer;
      expect(
        container.read(postGenStatusProvider).phase,
        PostGenTaskPhase.idle,
      );

      final regenerated = assistant.copyWith(
        content: 'new reply',
        swipes: ['reply', 'new reply'],
        swipeId: 1,
        agentSwipeId: 0,
      );
      final regeneratedSession = session.copyWith(
        messages: [
          assistant.copyWith(id: 'opening'),
          for (var i = 1; i <= 5; i++) ...[
            ChatMessage(id: 'u$i', role: 'user', content: 'Continue.'),
            assistant.copyWith(id: 'a$i'),
          ],
          const ChatMessage(id: 'u6', role: 'user', content: 'Continue.'),
          regenerated,
        ],
      );
      expect(
        const LedgerReconciliationPlanner().plan(
          messages: regeneratedSession.messages,
          currentAssistantMessageId: regenerated.id,
        ),
        isNotNull,
      );
      final chatRepo = container.read(chatRepoProvider);
      await chatRepo.put(regeneratedSession);
      state = AsyncData(ChatState(session: regeneratedSession));
      List<Tracker> clock(String time) => [
        for (final (name, value) in [
          ('world:time', time),
          ('world:date', '01.01.2026'),
          ('world:day', '0'),
        ])
          Tracker(sessionId: 's', name: name, value: value, scope: 'ledger'),
      ];
      await container
          .read(trackerRepoProvider)
          .replaceLedgerState('s', clock('12:00'));
      Future<void> runFreshSwipe() => stage.run(
        sessionId: 's',
        messages: regeneratedSession.messages,
        genId: 0,
        finalAssistantText: regenerated.content,
        targetMessage: regenerated,
        isRegeneration: true,
        studioTurnConfig: config,
      );

      final failure = runFreshSwipe();
      await service.started[2].future;
      expect(service.invocations[2][#isRegeneration], isTrue);
      expect(service.invocations[2][#swipeId], 1);
      expect(service.invocations[2][#agentSwipeId], 0);
      expect(service.invocations[2][#finalAssistantText], 'new reply');
      expect((await chatRepo.getById('s'))?.messages.last.time, isNull);
      service.calls[2].complete(LedgerRunResult(status: 'error'));
      await failure;
      expect((await chatRepo.getById('s'))?.messages.last.time, isNull);

      final success = runFreshSwipe();
      await service.started[3].future;
      await container
          .read(trackerSnapshotRepoProvider)
          .upsertTrackers(
            sessionId: 's',
            messageId: 'a',
            swipeId: 1,
            agentSwipeId: 0,
            trackers: clock('09:00'),
          );
      service.calls[3].complete(LedgerRunResult(status: 'ok'));
      await success;
      final stamped = (await chatRepo.getById('s'))!.messages.last;
      expect(stamped.time, '01.01.2026 · RP_Day 0 · 09:00');
      expect(stamped.swipesMeta[0]['time'], isNull);
      expect(service.reconciliationCalls, 0);
    },
  );
}
