import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/models/support_consent_selection.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_scope.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_native_consent_controller.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_native_provider.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_guidance_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_permission_help_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_session_scope_sheet.dart';
import 'package:glaze_flutter/shared/widgets/glaze_action_button.dart';
import 'package:glaze_flutter/shared/widgets/glaze_switch.dart';

import 'support_guidance_screen_fixture.dart';

final _access = find.byKey(const ValueKey('support_application_data_switch'));
final _knob = find.descendant(of: _access, matching: find.byType(GlazeSwitch));
final _consent = find.byType(SupportApplicationDataConsentSheet);
const _acceptKey = 'support_application_data_consent_accept';
const _declineKey = 'support_application_data_consent_decline';

Future<void> _openGuidance(
  WidgetTester tester,
  GuidanceScreenFixture f,
  SupportPermission right,
) async {
  f.observe();
  await f.tapKey(tester, 'support_guidance_${right.name}');
  await f.idle(tester);
  expect(find.byType(SupportGuidanceSheet), findsOneWidget);
  expect(tester.widget<GlazeSwitch>(_knob).value, isFalse);
  expect(_consent, findsNothing);
  expect(find.byType(SupportSessionScopeSheet), findsNothing);
  _expectNoWork(f);
}

Future<void> _consentReady(WidgetTester tester, GuidanceScreenFixture f) =>
    f.turns.until(
      tester,
      () => _consent.evaluate().isNotEmpty,
      label: 'application-data consent confirmation',
    );

void _expectNoWork(GuidanceScreenFixture f) {
  expect(f.sql.reads, isEmpty);
  expect(f.sql.writes, 0);
  expect(f.crypto, isEmpty);
  f.noRecipientResolver();
}

void _expectNoGrant(SupportPermissionPreferences policy) {
  expect(policy.grants, isEmpty);
  expect(policy.recipient, isNull);
}

Future<SupportNativeReview> _review(
  SupportNativeConsentController controller,
) async => (await controller.prepareReview(resolveRecipient: false))!;

void main() {
  for (final hitKnob in [false, true]) {
    guidanceScreenTest(
      'global data ${hitKnob ? 'knob' : 'row'} needs a second gesture to grant',
      (tester, f) async {
        await _openGuidance(tester, f, SupportPermission.readGameData);
        final before = await f.saved(tester);
        f.observe();
        await f.tap(
          tester,
          hitKnob
              ? _knob
              : find.descendant(
                  of: _access,
                  matching: find.text('Доступ к данным приложения'),
                ),
        );
        await _consentReady(tester, f);
        expect(f.sql.writes, 0);
        expect(find.byType(SupportSessionScopeSheet), findsNothing);
        expect(f.controller.view.rights.every((right) => !right.enabled), true);
        final pending = await f.saved(tester);
        expect(pending.revision, before.revision);
        expect(pending.scope, isNull);
        _expectNoGrant(pending);
        f.noRecipientResolver();

        await f.tapKey(tester, _acceptKey);
        await f.turns.until(
          tester,
          () =>
              _knob.evaluate().isNotEmpty &&
              tester.widget<GlazeSwitch>(_knob).value,
          label: 'durable global switch publication',
        );
        await f.idle(tester);
        for (final id in [
          GuidanceScreenFixture.session,
          GuidanceScreenFixture.other,
        ]) {
          final saved = await f.saved(tester, id);
          expect(saved.isGlobal, isTrue);
          expect(saved.grants, {SupportPermission.readApplicationData});
          expect(saved.scope, isNull);
          expect(saved.recipient, isNull);
        }
        f.noRecipientResolver();
        await f.closeTop(tester);
      },
      screen: false,
    );
  }

  // The retired per-right controls do not exist on a guidance route. Exercise
  // their still-supported exact prerequisites through the native controller.
  for (final right in [
    SupportPermission.readGameData,
    SupportPermission.reportGameHistory,
    SupportPermission.reportSupportHistory,
    SupportPermission.modelSupportHistory,
    SupportPermission.modelGameHistory,
  ]) {
    guidanceScreenTest(
      'legacy ${right.name} scopes exactly without autogrant or resolution',
      (tester, f) async {
        await _openGuidance(tester, f, right);
        final supportHistory =
            right == SupportPermission.reportSupportHistory ||
            right == SupportPermission.modelSupportHistory;
        final source = supportHistory
            ? SupportConsentSelectionSource.support
            : SupportConsentSelectionSource.roleplay;
        expect(
          SupportPermissionHelp.forRight(
            right,
            await f.saved(tester),
            needsRecipientConfirmation: true,
          ),
          supportHistory
              ? SupportPermissionHelp.supportHistory
              : SupportPermissionHelp.gameHistory,
        );
        final id = supportHistory
            ? GuidanceScreenFixture.session
            : right == SupportPermission.readGameData
            ? GuidanceScreenFixture.older
            : GuidanceScreenFixture.newest;
        final controller = f.controller;
        await f.action(tester, () async {
          final review = await _review(controller);
          expect(await controller.setGrant(review, right, true), isFalse);
          final choice = (await controller.prepareSessionHistory(
            review,
            source,
            id,
          ))!;
          expect(choice.source, source);
          expect(choice.sessionId, id);
          expect(
            f.sql.reads.where((read) => read.exactSessionMetadata).single.args,
            contains(id),
          );
          expect(f.sql.writes, 0);
          f.noRecipientResolver();
          expect(await controller.selectSessionHistory(choice), isTrue);
          expect(await controller.setGrant(review, right, true), isFalse);
        });
        final scoped = await f.saved(tester);
        final scope = scoped.scope!;
        expect(scope.gameSessionId, supportHistory ? null : id);
        expect(scope.hasSupportHistory, supportHistory);
        expect(scope.hasGameHistory, !supportHistory);
        expect(
          supportHistory ? scope.supportHistoryExtent : scope.gameHistoryExtent,
          SupportHistoryExtent.wholeSession,
        );
        expect(scope.selectedData, isEmpty);
        _expectNoGrant(scoped);
        expect(controller.view.rights.every((right) => !right.enabled), true);
        if (right == SupportPermission.readGameData) {
          // A separate fresh review and grant, never a continuation of selection.
          expect(
            await f.action(
              tester,
              () async =>
                  controller.setGrant(await _review(controller), right, true),
            ),
            isTrue,
          );
          expect((await f.saved(tester)).grants, {right});
        } else if (right == SupportPermission.modelSupportHistory ||
            right == SupportPermission.modelGameHistory) {
          expect(
            SupportPermissionHelp.forRight(
              right,
              scoped,
              needsRecipientConfirmation: true,
            ),
            SupportPermissionHelp.recipient,
          );
          expect(
            await f.action(
              tester,
              () async =>
                  controller.setGrant(await _review(controller), right, true),
            ),
            isFalse,
          );
          _expectNoGrant(await f.saved(tester));
        }
        f.noRecipientResolver();
        await f.closeTop(tester);
      },
      screen: false,
    );
  }

  guidanceScreenTest(
    'legacy safe settings selects theme; model settings requires connections',
    (tester, f) async {
      await _openGuidance(tester, f, SupportPermission.readSafeSettings);
      final controller = f.controller;
      final before = await f.saved(tester);
      expect(
        SupportPermissionHelp.forRight(
          SupportPermission.readSafeSettings,
          before,
          needsRecipientConfirmation: true,
        ),
        SupportPermissionHelp.safeSettings,
      );
      final cancelled = await f.action(tester, () => _review(controller));
      expect(f.sql.writes, 0);
      f.noRecipientResolver();
      await f.action(tester, () async => controller.cancelReview());
      f.observe();
      await f.action(tester, () async {
        expect(await controller.selectTheme(cancelled, true), isFalse);
        expect(await controller.selectTheme(cancelled, true), isFalse);
      });
      _expectNoWork(f);
      expect(
        await f.action(
          tester,
          () async => controller.selectTheme(await _review(controller), true),
        ),
        isTrue,
      );
      final themeOnly = await f.saved(tester);
      expect(themeOnly.scope!.safeCategories, {SupportSafeCategory.theme});
      _expectNoGrant(themeOnly);
      expect(
        await f.action(
          tester,
          () async => controller.setGrant(
            await _review(controller),
            SupportPermission.readSafeSettings,
            true,
          ),
        ),
        isTrue,
      );
      final themeGranted = await f.saved(tester);
      expect(themeGranted.grants, {SupportPermission.readSafeSettings});
      f.noRecipientResolver();

      await f.closeTop(tester);
      // The global switch remains off after the native legacy grant.
      await _openGuidance(
        tester,
        f,
        SupportPermission.modelSafeSettingsDiagnostics,
      );
      expect(
        SupportPermissionHelp.forRight(
          SupportPermission.modelSafeSettingsDiagnostics,
          themeGranted,
          needsRecipientConfirmation: true,
        ),
        SupportPermissionHelp.connections,
      );
      expect(
        await f.action(
          tester,
          () async =>
              controller.selectConnections(await _review(controller), true),
        ),
        isTrue,
      );
      final saved = await f.saved(tester);
      expect(saved.scope!.safeCategories, {
        SupportSafeCategory.theme,
        SupportSafeCategory.connections,
      });
      _expectNoGrant(saved);
      f.noRecipientResolver();
      await f.closeTop(tester);
    },
    screen: false,
  );

  guidanceScreenTest(
    'legacy structured diagnostics denies native grant before SQL or crypto',
    (tester, f) async {
      const right = SupportPermission.readDiagnostics;
      await _openGuidance(tester, f, right);
      final before = await f.saved(tester);
      final controller = f.controller;
      final review = await f.action(tester, () => _review(controller));
      expect(f.sql.writes, 0);
      f.noRecipientResolver();
      final help = SupportPermissionHelp.forRight(
        right,
        before,
        needsRecipientConfirmation: true,
      );
      expect(help, SupportPermissionHelp.diagnosticsUnavailable);
      expect(
        help.description,
        'Сбор структурированной диагностики пока не подключён. Разрешение не включено.',
      );
      f.observe();
      expect(
        await f.action(tester, () => controller.setGrant(review, right, true)),
        isFalse,
      );
      _expectNoWork(f);
      final after = await f.saved(tester);
      expect(after.revision, before.revision);
      expect(after.scope, isNull);
      _expectNoGrant(after);
      await f.closeTop(tester);
    },
    screen: false,
  );

  guidanceScreenTest(
    'closed global consent rejects both replays of the original confirm',
    (tester, f) async {
      await _openGuidance(tester, f, SupportPermission.readSafeSettings);
      final before = await f.saved(tester);
      f.observe();
      await f.tap(tester, _knob);
      await _consentReady(tester, f);
      expect(f.sql.writes, 0);
      f.noRecipientResolver();
      final retained = tester
          .widget<GlazeActionButton>(find.byKey(const ValueKey(_acceptKey)))
          .onTap!;
      f.observe();
      await f.tapKey(tester, _declineKey);
      await f.idle(tester);
      await f.turns.real(tester, () async {
        retained();
        retained();
      });
      await tester.pump();
      await f.idle(tester);
      _expectNoWork(f);
      expect(_consent, findsNothing);
      expect(tester.widget<GlazeSwitch>(_knob).value, isFalse);
      final saved = await f.saved(tester);
      expect(saved.revision, before.revision);
      expect(saved.scope, isNull);
      _expectNoGrant(saved);
      await f.closeTop(tester);
    },
    screen: false,
  );

  for (final right in [
    SupportPermission.readGameData,
    SupportPermission.readDiagnostics,
  ]) {
    for (final retirement in [
      'session-aba',
      'controller',
      'closed-ui',
      'busy',
    ]) {
      guidanceScreenTest(
        '${right.name} guidance: retained global row and knob deny $retirement',
        (tester, f) async {
          await _openGuidance(tester, f, right);
          final before = await f.saved(tester);
          final rowTap = tester
              .widget<InkWell>(
                find.descendant(of: _access, matching: find.byType(InkWell)),
              )
              .onTap!;
          final knobChange = tester
              .widget<Switch>(
                find.descendant(of: _knob, matching: find.byType(Switch)),
              )
              .onChanged!;
          VoidCallback? settle;
          switch (retirement) {
            case 'session-aba':
              await f.action(tester, () async {
                f.workspace.selectSession(GuidanceScreenFixture.other);
                await f.workspace.refresh();
                f.workspace.selectSession(GuidanceScreenFixture.session);
                await f.workspace.refresh();
              });
            case 'controller':
              final original = f.controller;
              await f.turns.real(tester, () async {
                f.container.invalidate(supportNativeConsentControllerProvider);
                expect(f.controller, isNot(same(original)));
              });
            case 'closed-ui':
              await f.closeTop(tester);
            case 'busy':
              settle = f.runtime.beginSettingsChange();
          }
          try {
            await tester.pump();
            if (retirement != 'busy') await f.idle(tester);
            f.observe();
            await f.turns.real(tester, () async {
              rowTap();
              knobChange(true);
            });
            await tester.pump();
            expect(_consent, findsNothing);
            expect(find.byType(SupportSessionScopeSheet), findsNothing);
            _expectNoWork(f);
          } finally {
            settle?.call();
          }
          await f.idle(tester);
          _expectNoWork(f);
          final after = await f.saved(tester);
          expect(after.revision, before.revision);
          expect(after.scope, isNull);
          _expectNoGrant(after);
          if (find.byType(SupportGuidanceSheet).evaluate().isNotEmpty) {
            await f.closeTop(tester);
          }
        },
        screen: false,
      );
    }
  }
}
