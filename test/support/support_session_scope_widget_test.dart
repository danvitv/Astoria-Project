import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/state/chat_source_mutation_provider.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_native_provider.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_session_scope_sheet.dart';
import 'package:glaze_flutter/shared/widgets/glaze_action_button.dart';

import 'support_guidance_screen_fixture.dart';
import 'support_session_scope_widget_fixture.dart';
import 'support_session_scope_widget_sql.dart';

final _scopeSheet = find.byType(SupportSessionScopeSheet);
final _confirm = find.byKey(const ValueKey('support_session_scope_confirm'));
final _proposal = find.byKey(const ValueKey('support_session_scope_proposal'));
const _olderLabel = 'Synthetic metadata parent · Native variant · Session 1';

Future<void> _ready(WidgetTester tester, GuidanceScreenFixture f) =>
    f.turns.until(
      tester,
      () =>
          _confirm.evaluate().isNotEmpty &&
          _proposal.evaluate().isNotEmpty &&
          find.byType(LinearProgressIndicator).evaluate().isEmpty,
      label: 'original native session proposal',
    );

Iterable<SessionScopeWidgetRead> _exactReads(GuidanceScreenFixture f) => f
    .sql
    .reads
    .where((read) => read.roleplayMetadata && read.exactSessionMetadata);

Future<void> _selectOlderWhileNewestIsHeld(
  WidgetTester tester,
  GuidanceScreenFixture f,
) async {
  final gate = f.sql.barrier();
  SessionScopeWidgetRead? held;
  f.sql.afterRead = (read) async {
    if (held == null && read.roleplayMetadata && read.exactSessionMetadata) {
      held = read;
      await gate.wait();
    }
  };
  final invocation = await openRoleplayScopeSheet(tester, f);
  await f.turns.until(
    tester,
    () => gate.entered.isCompleted,
    label: 'newest exact-target selection held',
  );
  final newest = held!;
  expect(newest.args, [GuidanceScreenFixture.newest]);
  expect(newest.settled, isFalse);
  expect(_confirm, findsNothing);
  final older = find.byKey(
    const ValueKey(
      'support_session_scope_option_${GuidanceScreenFixture.older}',
    ),
  );
  await f.turns.until(
    tester,
    () => older.evaluate().isNotEmpty,
    label: 'older catalog row laid out while newest metadata is held',
  );
  await f.tap(tester, older);
  await _ready(tester, f);
  expect(_exactReads(f).last.args, [GuidanceScreenFixture.older]);
  expect(tester.widget<Text>(_proposal).data, _olderLabel);
  expect(newest.settled, isFalse);
  expect(f.sql.writes, 0);
  await f.turns.real(tester, () async {
    f.sql.afterRead = null;
    gate.release.complete();
  });
  await f.idle(tester);
  expect(newest.settled, isTrue);
  await _ready(tester, f);
  expect(tester.widget<Text>(_proposal).data, _olderLabel);
  await f.tapKey(tester, 'support_session_scope_confirm');
  await f.turns.until(
    tester,
    () => invocation.done,
    label: 'confirmed newer choice of the older roleplay session',
  );
  expect(invocation.result(), isTrue);
  expect(_exactReads(f).last.args, [GuidanceScreenFixture.older]);
  f.noRecipientResolver();
}

void main() {
  guidanceScreenTest(
    'older scope wins newest; retained final callbacks cannot write after source/session ABA, replacement or pop',
    (tester, f) async {
      await _selectOlderWhileNewestIsHeld(tester, f);
      await f.idle(tester);
      final before = await f.saved(tester);
      expect(before.scope!.gameSessionId, GuidanceScreenFixture.older);
      for (final retirement in [
        'source-aba',
        'session-aba',
        'controller',
        'modal',
      ]) {
        f.observe();
        final invocation = await openRoleplayScopeSheet(tester, f);
        await _ready(tester, f);
        expect(tester.widget<Text>(_proposal).data, _olderLabel);
        expect(_exactReads(f).single.args, [GuidanceScreenFixture.older]);
        expect(f.sql.writes, 0);
        final original = f.controller;
        final callback = tester.widget<GlazeActionButton>(_confirm).onTap!;
        switch (retirement) {
          case 'source-aba':
            await f.turns.real(tester, () async {
              final settle = f.container
                  .read(chatSourceMutationRegistryProvider)
                  .beginMutation(sessionId: GuidanceScreenFixture.older);
              settle();
            });
          case 'session-aba':
            await f.turns.real(tester, () async {
              f.workspace.selectSession(GuidanceScreenFixture.other);
              f.workspace.selectSession(GuidanceScreenFixture.session);
            });
            await f.idle(tester);
          case 'controller':
            await f.turns.real(tester, () async {
              f.container.invalidate(supportNativeConsentControllerProvider);
              expect(f.controller, isNot(same(original)));
            });
          case 'modal':
            await f.closeTop(tester);
        }
        await f.turns.real(tester, () async {
          callback();
        });
        await tester.pump();
        await f.idle(tester);
        final after = await f.saved(tester);
        expect(after.scope!.sameAs(before.scope), isTrue, reason: retirement);
        expect(after.revision, before.revision);
        expect(after.grants, isEmpty);
        expect(f.sql.writes, 0);
        if (retirement != 'session-aba') f.noRecipientResolver();
        // Workspace rehydration during actual session ABA legitimately reads
        // current settings, but STILL cannot invoke selected API/model readers.
        f.noReadersOrWire();
        if (retirement == 'modal') {
          expect(_scopeSheet, findsNothing);
          expect(find.byType(GuidanceCardHost), findsOneWidget);
        } else {
          expect(invocation.done, isFalse, reason: retirement);
          expect(_scopeSheet, findsOneWidget, reason: retirement);
          await f.closeTop(tester);
        }
        await f.turns.until(
          tester,
          () => invocation.done,
          label: 'dismissed scope review',
        );
        expect(invocation.result(), isNull, reason: retirement);
      }
    },
    screen: false,
  );

  guidanceScreenTest(
    'held real metadata plus source/current-session ABA/controller replacement cannot publish scope or grants',
    (tester, f) async {
      for (final retirement in [
        'source-aba',
        'session-aba',
        'controller',
        'modal',
      ]) {
        final gate = f.sql.barrier();
        SessionScopeWidgetRead? originalRead;
        f.sql.afterRead = (read) async {
          if (originalRead == null &&
              read.roleplayMetadata &&
              read.exactSessionMetadata) {
            originalRead = read;
            await gate.wait();
          }
        };
        final invocation = await openRoleplayScopeSheet(tester, f);
        await f.turns.until(tester, () {
          if (originalRead?.settled == true && !gate.entered.isCompleted) {
            fail('Original metadata job settled before the declared gate.');
          }
          return gate.entered.isCompleted;
        }, label: 'original exact-target metadata gate');
        expect(originalRead!.args, [GuidanceScreenFixture.newest]);
        expect(originalRead!.settled, isFalse);
        expect(_confirm, findsNothing);
        expect(f.sql.writes, 0);
        final originalController = f.controller;
        switch (retirement) {
          case 'source-aba':
            await f.turns.real(tester, () async {
              final settle = f.container
                  .read(chatSourceMutationRegistryProvider)
                  .beginMutation(sessionId: GuidanceScreenFixture.newest);
              settle(); // Same IDs/metadata, DIFFERENT process-local checkpoint.
            });
          case 'session-aba':
            await f.turns.real(tester, () async {
              f.workspace.selectSession(GuidanceScreenFixture.other);
              f.workspace.selectSession(GuidanceScreenFixture.session);
            });
          case 'controller':
            await f.turns.real(tester, () async {
              f.container.invalidate(supportNativeConsentControllerProvider);
              expect(f.controller, isNot(same(originalController)));
            });
          case 'modal':
            // Do not wait for idle while the original SQL read is deliberately held.
            final sheet = tester.widget<SupportSessionScopeSheet>(_scopeSheet);
            final context = tester.element(_scopeSheet);
            expect(sheet.controller, same(originalController));
            await f.turns.real(tester, () async {
              Navigator.of(context).pop();
            });
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 350));
        }
        // Release and drain the ORIGINAL job, even when its UI owner has gone.
        await f.turns.real(tester, () async {
          f.sql.afterRead = null;
          gate.release.complete();
        });
        await f.turns.until(
          tester,
          () => originalRead!.settled,
          label: 'original held metadata completion after retirement',
        );
        await f.idle(tester);
        await tester.pump();
        expect(
          _confirm,
          findsNothing,
          reason:
              '$retirement never promotes old metadata into a new native choice.',
        );
        final saved = await f.saved(tester);
        expect(saved.scope, isNull);
        expect(saved.grants, isEmpty);
        expect(saved.recipient, isNull);
        expect(
          (await f.saved(tester, GuidanceScreenFixture.other)).scope,
          isNull,
        );
        expect(f.sql.writes, 0);
        if (retirement != 'session-aba') f.noRecipientResolver();
        f.noReadersOrWire();
        if (retirement == 'modal') {
          expect(_scopeSheet, findsNothing);
        } else {
          expect(invocation.done, isFalse, reason: retirement);
          expect(_scopeSheet, findsOneWidget, reason: retirement);
          await f.closeTop(tester);
        }
        await f.turns.until(
          tester,
          () => invocation.done,
          label: 'dismissed scope review',
        );
        expect(invocation.result(), isNull, reason: retirement);
        f.observe();
      }
      expect(await f.messageCount(tester), 0);
    },
    screen: false,
  );
}
