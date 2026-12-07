import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_model_provider.dart';
import 'package:glaze_flutter/shared/widgets/glaze_action_button.dart';

import 'support_app_domain_loop_fixture.dart';

void main() {
  domainLoopTest(
    'actual tool-effect answer regenerates without readvertising or replaying an action',
    (tester, f) async {
      final core = f.screen.core;
      const question = 'Change the preferences.';
      const answer = 'The delegated preference was saved.';
      core.replies.addAll([
        core.call('astoria_preferences_update', {'hideTooltips': true}),
        core.answer(answer),
        // The text-only regeneration receives an unsolicited JSON tool call.
        // It must fail closed and leave the delegated preference untouched.
        core.call('astoria_preferences_update', {'hideTooltips': false}),
      ]);
      expect(core.prefs.getBool('hideTooltips'), isNot(isTrue));
      await f.start(tester, confirmation: false, instruction: question);
      final row = await f.finish(tester);
      await f.screen.terminal(tester);
      expect(core.bridge.view.reason, SupportModelRefusal.none);
      expect(core.bridge.view.status, PrivateTextStatus.complete);
      expect(row.status, 'complete');
      expect(row.body, answer);
      expect(core.wire, hasLength(2));
      expect(
        core.wire.first['tools'].toString(),
        contains('astoria_preferences_update'),
      );
      expect(core.prefs.getBool('hideTooltips'), isTrue);
      await f.screen.revealReply(tester, answer);
      final before = await configurationAction(
        tester,
        () => core.native.db.select(core.native.db.supportMessages).get(),
      );
      final button = find.byKey(ValueKey('support_regenerate_${row.id}'));
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      expect(button.hitTestable(), findsOneWidget);
      final callback = tester.widget<GlazeActionButton>(button).onTap!;
      // The service also emits a settled phase before the bridge publishes the
      // result. Only the released bridge owns the final status and saved flag.
      final settled = Completer<SupportModelRunView>();
      final stop = core.bridge.listen(() {
        final view = core.bridge.view;
        if (view.phase == SupportModelPhase.settled &&
            !view.busy &&
            !settled.isCompleted) {
          settled.complete(view);
        }
      });
      try {
        await configurationAction(tester, () {
          callback();
          callback();
        });
        final result = await f.screen.join(tester, settled.future);
        expect(
          result.saved,
          isTrue,
          reason:
              '${result.reason.name}, ${result.status?.name}, '
              '${core.wire.length} POSTs',
        );
      } finally {
        stop();
      }
      await tester.pumpAndSettle();
      expect(core.wire, hasLength(3));
      expect(core.wire.last.containsKey('tools'), isFalse);
      final messages = (core.wire.last['messages'] as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(messages.where((m) => m['content'] == question), hasLength(1));
      expect(messages.any((m) => m['content'] == answer), isFalse);
      expect(messages.any((m) => m['role'] == 'tool'), isFalse);
      expect(core.prefs.getBool('hideTooltips'), isTrue);
      final after = await configurationAction(
        tester,
        () => core.native.db.select(core.native.db.supportMessages).get(),
      );
      expect(after, hasLength(before.length));
      for (final user in before.where((m) => m.role == 'user')) {
        expect(after.singleWhere((m) => m.id == user.id), user);
      }
      final latest = after.singleWhere((m) => m.id == row.id);
      expect(latest.createdAt, row.createdAt);
      expect(latest.runId, isNot(row.runId));
      expect(latest.status, 'error');
    },
  );
}
