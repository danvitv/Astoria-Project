import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/game_time.dart';
import 'package:glaze_flutter/core/llm/ledger/ledger_reconciliation_committer.dart';
import 'package:glaze_flutter/core/llm/ledger/ledger_scene_focus.dart';
import 'package:glaze_flutter/core/llm/studio_ledger_export_parser.dart';
import 'package:glaze_flutter/core/llm/studio_ledger_prompt.dart';
import 'package:glaze_flutter/core/llm/studio_ledger_reconciliation.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/models/studio_ledger_export.dart';
import 'package:glaze_flutter/core/models/tracker.dart';

import 'fixtures/ledger_clock_persistence_fixture.dart';

const focus = 'scene.focus_npc';
const roster = 'scene.present_entities';
const line = 'Mira asks you to explain.';
const decision = {'op': 'set', 'key': focus, 'value': 'Mira', 'evidence': line};
const end = ChatMessage(id: 'a', role: 'assistant', content: line);
const plan = LedgerReconciliationPlan(
  messages: [end],
  endMessage: end,
  rangeHash: 'test',
);
const base = [
  Tracker(sessionId: 's', name: roster, value: 'Ann; Mira; Player'),
  Tracker(sessionId: 's', name: focus, value: 'Ann'),
  Tracker(sessionId: 's', name: 'scene.speaker', value: 'Ann'),
];

String raw(List<Object> ops) =>
    '<glaze_memory_export>${jsonEncode({'ops': ops, 'knowledgeFacts': <Object>[]})}</glaze_memory_export>';

StudioLedgerExport parsed(List<Object> ops) => const StudioLedgerExportParser()
    .parse(raw(ops), focalUserName: 'Player')
    .export!;

void main() {
  test(
    'both builders extend installed preset text with endpoint requirements',
    () {
      for (final prompt in [
        const StudioLedgerPrompt().build(
          systemPrompt: 'Installed',
          finalAssistantText: line,
          recentHistoryText: '',
          currentTrackers: base,
          recentMemoryEntries: const [],
        ),
        const StudioLedgerReconciliationPrompt().build(
          systemPrompt: 'Installed',
          plan: plan,
          trackers: base,
          focalUserName: 'Player',
        ),
      ]) {
        expect(prompt, startsWith('Installed'));
        expect(prompt, contains('"focus_npc"'));
        expect(prompt, contains('one clearly evidenced present NPC'));
        expect(prompt, contains('Never infer focus from order, mere presence'));
        expect(prompt, contains('delete scene.focus_npc'));
      }
    },
  );

  test(
    'requires one named present non-player and literal endpoint evidence',
    () {
      expect(
        projectSceneFocus(parsed([decision]), base, line).ops.single.value,
        'Mira',
      );
      for (final (ops, text) in <(List<Object>, String)>[
        ([decision, decision], line),
        (
          [
            {...decision, 'value': 'Ann, Mira'},
          ],
          line,
        ),
        (
          [
            {...decision, 'evidence': ''},
          ],
          line,
        ),
        (
          [
            {...decision, 'value': 'Ann', 'evidence': 'Anna answers.'},
          ],
          'Anna answers.',
        ),
        (
          [
            {...decision, 'value': 'Player', 'evidence': 'Player asks.'},
          ],
          'Player asks.',
        ),
        ([decision], 'Outside. <ooc>$line</ooc>'),
        ([decision], 'A different swipe.'),
        (
          [
            decision,
            {'op': 'set', 'key': roster, 'value': 'Ann'},
          ],
          line,
        ),
        (
          [
            {'op': 'delete', 'key': focus},
          ],
          line,
        ),
      ]) {
        final result = projectSceneFocus(parsed(ops), base, text);
        expect(
          result.ops.singleWhere((op) => op.key == focus).op,
          'delete',
          reason: '$ops',
        );
        expect(result.ops.any((op) => op.key == 'scene.speaker'), isFalse);
      }
      expect(
        projectSceneFocus(const StudioLedgerExport(), base, line).ops.single.op,
        'delete',
      );
    },
  );

  test(
    'accepted snapshots keep historical focus; omission clears current only',
    () async {
      final fixture = LedgerClockPersistenceFixture();
      addTearDown(fixture.db.close);
      await fixture.seed(
        const GameTimeState(time: '10:00', date: '01.01.2026', day: 0),
      );
      final first = await fixture.prepare(
        raw([
          {...decision, 'value': 'Synthetic', 'evidence': 'Synthetic A1'},
          {'op': 'set', 'key': roster, 'value': 'Ann, Synthetic'},
        ]),
        1,
      );
      await fixture.committer.commit(first.request);
      await fixture.accept(1);
      final second = await fixture.prepare(
        raw([
          {
            'op': 'set',
            'key': 'scene.immediate_thread',
            'value': 'Group discussion',
          },
        ]),
        2,
      );
      expect(
        second.request.promptTrackers.singleWhere((t) => t.name == focus).value,
        'Synthetic',
      );
      await fixture.committer.commit(second.request);
      await fixture.accept(2);
      expect(
        (await fixture.snapshot(
          1,
        ))!.trackers.singleWhere((t) => t.name == focus).value,
        'Synthetic',
      );
      expect(
        (await fixture.snapshot(2))!.trackers.any((t) => t.name == focus),
        isFalse,
      );
      final canon = await fixture.authority.load(
        LedgerClockPersistenceFixture.sessionId,
      );
      expect(
        fixture.authority
            .projectPromptTrackers(canon.context)
            .any((t) => t.name == focus),
        isFalse,
      );

      for (final (export, verb) in [
        (const StudioLedgerExport(), 'delete'),
        (parsed([decision]), 'set'),
      ]) {
        final request = LedgerReconciliationCommitRequest(
          sessionId: 's',
          leaseOwnerId: 'test',
          plan: plan,
          canon: canon,
          promptTrackers: base,
          export: export,
          cleanupOps: const [],
          allowedCleanupFactIds: const {},
          token: CancelToken(),
          isStillCurrent: null,
          replacement: null,
        );
        expect(request.intendedOps, ['tracker:$verb:$focus']);
        expect(
          request.canonicalResult['export'],
          jsonDecode(jsonEncode(request.export)),
        );
      }
    },
  );
}
