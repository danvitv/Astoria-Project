import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/models/api_config.dart';
import 'package:glaze_flutter/core/models/support_consent_selection.dart';
import 'package:glaze_flutter/features/settings/app_settings_provider.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_native_view.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_recipient_resolution.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_native_consent_controller.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_permission_codec.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_data_consent_admission.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_native_provider.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_history_selection_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_privacy_group.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_privacy_review_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_session_scope_sheet.dart';
import 'package:glaze_flutter/shared/widgets/glaze_action_button.dart';
import 'package:glaze_flutter/shared/widgets/glaze_switch.dart';
import 'package:glaze_flutter/shared/widgets/menu_group.dart';

import 'helpers/support_native_fixture.dart';
import 'helpers/support_native_widget_fixture.dart';
import 'helpers/support_permission_database_fixture.dart';
import 'helpers/support_permission_test_fixtures.dart';

final class _ForgedIntent implements SupportNativeDisplayedIntent {}

const _read = SupportPermission.readApplicationData;
const _recoveryLabel = 'Сбросить повреждённое согласие';

final class _FrozenView extends SupportNativeViewNotifier {
  _FrozenView(this.snapshot);
  final SupportNativeView snapshot;
  @override
  SupportNativeView build() => snapshot;
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  NativeFixture f, {
  SupportNativeView? oldSnapshot,
  bool legacy = false,
}) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...nativeWidgetOverrides(f),
        appSettingsProvider.overrideWith(NativeWidgetAppSettings.new),
        if (oldSnapshot != null)
          supportNativeViewProvider.overrideWith(
            () => _FrozenView(oldSnapshot),
          ),
      ],
      child: localizedNativeWidget(
        legacy
            ? const _LegacyReviewDriver()
            : ListView(children: const [SupportPrivacyGroup()]),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return ProviderScope.containerOf(
    tester.element(
      legacy
          ? find.byType(_LegacyReviewDriver)
          : find.byType(SupportPrivacyGroup),
    ),
  );
}

GlazeSwitch _globalSwitch(WidgetTester tester) => tester.widget<GlazeSwitch>(
  find.descendant(
    of: find.byKey(const ValueKey('support_application_data_switch')),
    matching: find.byType(GlazeSwitch),
  ),
);

GlazeActionButton _button(WidgetTester tester, String id) =>
    tester.widget<GlazeActionButton>(find.byKey(ValueKey(id)));

Future<void> _initializeGlobal(NativeFixture f) async {
  expect(
    await f.database.a.initializeGlobalFromNative(
      NativeFixture.id,
      isCurrent: () => true,
    ),
    isNotNull,
  );
  expect(await f.runtime.refresh(), true);
}

Future<SupportContextBlockRow?> _globalRow(NativeFixture f) {
  final db = f.database.db;
  return (db.select(db.supportContextBlocks)
        ..where((t) => t.id.equals(SupportPermissionCodec.globalId)))
      .getSingleOrNull();
}

Future<void> _corruptGlobal(NativeFixture f) async {
  await _initializeGlobal(f);
  await f.database.repoB.mutateAssistantPermissions(
    currentSessionId: NativeFixture.id,
    mutate: (block) => block.copyWith(protectedFactsJson: '{}'),
    isCurrent: () => true,
  );
  expect(await f.runtime.refresh(), true);
  expect(
    f.runtime.snapshot.availability,
    SupportPermissionAvailability.corrupt,
  );
}

Future<void> _settleWithoutPump(WidgetTester tester) =>
    tester.runAsync(() async {
      for (var i = 0; i < 100; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    });

Future<void> _pumpUntil(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; i < 100 && !ready(); i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 10));
  }
  expect(
    ready(),
    true,
    reason: 'Synthetic native operation reached checkpoint',
  );
}

enum _LegacyAction { connections, game, support, recipient }

/// Explicit compatibility caller for the old scoped reviews. These controls
/// are no longer part of the production Privacy group.
class _LegacyReviewDriver extends ConsumerStatefulWidget {
  const _LegacyReviewDriver();

  @override
  ConsumerState<_LegacyReviewDriver> createState() =>
      _LegacyReviewDriverState();
}

class _LegacyReviewDriverState extends ConsumerState<_LegacyReviewDriver> {
  String? _failure;
  late Future<void> lastInvocation;

  @override
  void initState() {
    super.initState();
    // Value overrides do not run the real provider's onDispose callback.
    ref.listenManual(supportNativeConsentControllerProvider, (before, after) {
      if (!identical(before, after)) before?.invalidateDisplayedIntents();
    });
  }

  Future<void> _invoke(
    SupportNativeConsentController controller,
    SupportNativeDisplayedIntent? intent,
    _LegacyAction action,
  ) async {
    if (!mounted ||
        !identical(
          controller,
          ref.read(supportNativeConsentControllerProvider),
        ) ||
        !controller.isDisplayedIntentCurrent(intent)) {
      return;
    }
    final runtime = controller.runtime;
    final session = runtime.sessionId, lifetime = runtime.lifetime;
    final selectors = ref.read(supportConsentSelectionRepoProvider);
    bool ownsFeedback() =>
        mounted &&
        controller.ownsDisplayedIssuer(intent) &&
        runtime.sessionId == session &&
        runtime.lifetime == lifetime;
    void fail() {
      if (ownsFeedback()) setState(() => _failure = 'support_privacy_failure');
    }

    try {
      final review = await controller.prepareReview(
        displayedIntent: intent,
        resolveRecipient: action == _LegacyAction.recipient,
      );
      if (!ownsFeedback()) return;
      if (review == null) {
        fail();
        return;
      }
      final owner = runtime.writeOwner;
      final configuration = runtime.configurationRevision();
      bool current() =>
          ownsFeedback() &&
          runtime.writeOwner == owner &&
          runtime.configurationRevision() == configuration &&
          runtime.configurationStable() &&
          runtime.pending == 0 &&
          runtime.settingsPending == 0;
      if (!current()) return;
      switch (action) {
        case _LegacyAction.connections:
          if (!await controller.selectConnections(review, false)) fail();
        case _LegacyAction.recipient:
          if (review.view.recipient is! SupportResolvedRecipient) {
            fail();
            return;
          }
          final accepted = await showModalBottomSheet<bool>(
            context: context,
            useRootNavigator: true,
            isScrollControlled: true,
            backgroundColor: Colors.transparent,
            builder: (_) => SupportPrivacyReviewSheet(
              controller: controller,
              review: review,
              isCurrent: current,
            ),
          );
          if (!current() || accepted != true) return;
          if (!await controller.confirmRecipient(review)) fail();
        case _LegacyAction.game:
        case _LegacyAction.support:
          final choice = await showModalBottomSheet<SupportNativeSessionChoice>(
            context: context,
            useRootNavigator: true,
            isScrollControlled: true,
            backgroundColor: Colors.transparent,
            builder: (_) => SupportSessionScopeSheet(
              controller: controller,
              review: review,
              repo: selectors,
              source: action == _LegacyAction.game
                  ? SupportConsentSelectionSource.roleplay
                  : SupportConsentSelectionSource.support,
              isCurrent: current,
            ),
          );
          if (!current() || choice == null) return;
          if (!await controller.selectSessionHistory(choice)) fail();
      }
    } catch (_) {
      fail();
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(supportNativeConsentControllerProvider);
    final intent = ref.watch(supportNativeViewProvider).displayedIntent;
    return ListView(
      children: [
        for (final action in _LegacyAction.values)
          GlazeActionButton(
            key: ValueKey('legacy_${action.name}'),
            label: 'Legacy ${action.name} review',
            icon: Icons.verified_user_outlined,
            onTap: () {
              lastInvocation = _invoke(controller, intent, action);
              unawaited(lastInvocation);
            },
          ),
        if (_failure case final failure?) Text(failure.tr()),
      ],
    );
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initializeNativeWidgetLocalization();
  });
  late NativeFixture f;
  setUp(() async {
    f = NativeFixture();
    await f.seed();
  });
  tearDown(() => f.close());

  test(
    'only the original native issuer validates a displayed anchor',
    () async {
      final anchor = f.controller.view.displayedIntent;
      expect(anchor, isNotNull);
      expect(f.controller.isDisplayedIntentCurrent(anchor), true);
      final other = SupportNativeConsentController(
        runtime: f.runtime,
        readMessages: f.controller.readMessages,
      );
      expect(other.isDisplayedIntentCurrent(anchor), false);
      expect(f.controller.isDisplayedIntentCurrent(_ForgedIntent()), false);
      expect(f.controller.isDisplayedIntentCurrent(null), false);
      expect(await other.prepareReview(displayedIntent: anchor), isNull);
      expect(
        await f.controller.prepareReview(displayedIntent: _ForgedIntent()),
        isNull,
      );
      expect(f.settingsReads, 0);
      expect(f.api.ids, isEmpty);
      expect(anchor.toString(), isNot(contains(NativeFixture.id)));
    },
  );

  test(
    'displayed anchor does not lock unrelated grant revision or lease epoch',
    () async {
      final anchor = f.controller.view.displayedIntent;
      final epoch = f.runtime.epoch, owner = f.runtime.writeOwner;
      await f.database.b.setGrantFromNative(
        NativeFixture.id,
        SupportPermission.confirmedSettingsChanges,
        true,
        isCurrent: () => true,
      );
      await f.runtime.refresh();
      expect(f.runtime.epoch, greaterThan(epoch));
      expect(f.runtime.writeOwner, owner);
      expect(f.controller.isDisplayedIntentCurrent(anchor), true);
      final review = (await f.controller.prepareReview(
        displayedIntent: anchor,
      ))!;
      expect(
        await f.controller.setGrant(
          review,
          SupportPermission.readSafeSettings,
          true,
        ),
        true,
      );
      expect(
        (await f.database.b.readForNative(
          NativeFixture.id,
        )).preferences!.grants,
        {
          SupportPermission.confirmedSettingsChanges,
          SupportPermission.readSafeSettings,
        },
      );
      expect(f.runtime.recipientConfirmed, false);
    },
  );

  test(
    'retired UI issuer invalidates both emitted anchor and prepared review',
    () async {
      final anchor = f.controller.view.displayedIntent;
      final review = (await f.controller.prepareReview(
        displayedIntent: anchor,
      ))!;
      final row = await f.database.row();
      f.controller.invalidateDisplayedIntents();
      expect(f.controller.isDisplayedIntentCurrent(anchor), false);
      expect(
        await f.controller.setGrant(
          review,
          SupportPermission.readSafeSettings,
          true,
        ),
        false,
      );
      expect(await f.database.row(), row);
    },
  );

  for (final replacement in [
    'identity',
    'recipient',
    'configuration',
    'dispose',
  ]) {
    testWidgets(
      'old rendered global switch rejects $replacement before any preparation',
      (tester) async {
        await tester.runAsync(() => _initializeGlobal(f));
        final container = await _pump(tester, f);
        final displayed = _globalSwitch(tester);
        expect(displayed.value, false);
        await tester.runAsync(() async {
          switch (replacement) {
            case 'identity':
              final p = (await f.database.b.readForNative(
                NativeFixture.id,
              )).preferences!;
              expect(
                await f.database.repoB.mutateAssistantPermissions(
                  currentSessionId: NativeFixture.id,
                  mutate: (block) =>
                      PermissionDatabaseFixture.codec.encodeGlobal(
                        SupportPermissionPreferences(
                          supportSessionId: p.supportSessionId,
                          policyIdentity: 'synthetic-new-identity',
                          revision: 1,
                          scope: p.scope,
                          recipient: p.recipient,
                        ),
                        block.createdAt,
                      ),
                  isCurrent: () => true,
                ),
                isNotNull,
              );
              await f.runtime.refresh();
            case 'recipient':
              expect(
                await f.database.b.selectRecipientFromNative(
                  NativeFixture.id,
                  permissionRecipient(model: 'synthetic-replacement-model'),
                  isCurrent: () => true,
                ),
                isNotNull,
              );
              await f.runtime.refresh();
            case 'configuration':
              final settle = f.revisions.beginMutation();
              settle();
            case 'dispose':
              f.runtime.dispose();
          }
        });
        final row = await tester.runAsync(() => _globalRow(f));
        expect(row, isNotNull);
        final reads = f.settingsReads, apiReads = f.api.ids.length;
        var decrypts = 0;
        f.database.primitive.beforeDecrypt = (_) async => decrypts++;
        displayed.onChanged!(true);
        expect(container.read(supportDataConsentAdmissionProvider), false);
        expect(f.runtime.pending, 0);
        expect(f.settingsReads, reads);
        expect(f.api.ids.length, apiReads);
        await _settleWithoutPump(tester);
        expect(decrypts, 0);
        expect(await tester.runAsync(() => _globalRow(f)), row);
        expect(_globalSwitch(tester), same(displayed));
        expect(f.selectedLoads, 0);
        await tester.pumpAndSettle();
        expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'old emitted snapshot cannot bind to newer runtime even during build',
    (tester) async {
      await tester.runAsync(() => _initializeGlobal(f));
      final old = f.controller.view;
      await tester.runAsync(() async {
        f.runtime.selectSession('synthetic-away');
        f.runtime.selectSession(NativeFixture.id);
        await f.runtime.refresh();
      });
      final container = await _pump(tester, f, oldSnapshot: old);
      final row = await tester.runAsync(() => _globalRow(f));
      expect(row, isNotNull);
      final reads = f.settingsReads;
      _globalSwitch(tester).onChanged!(true);
      expect(container.read(supportDataConsentAdmissionProvider), false);
      expect(f.settingsReads, reads);
      await _settleWithoutPump(tester);
      expect(await tester.runAsync(() => _globalRow(f)), row);
      expect(f.runtime.recipientConfirmed, false);
      await tester.pumpAndSettle();
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'old control rejects actual provider controller replacement without pump',
    (tester) async {
      await tester.runAsync(() => _initializeGlobal(f));
      final container = await _pump(tester, f);
      final displayed = _globalSwitch(tester);
      final replacement = SupportNativeConsentController(
        runtime: f.runtime,
        readMessages: f.controller.readMessages,
      );
      container.updateOverrides([
        ...nativeWidgetOverrides(f, controller: replacement),
        appSettingsProvider.overrideWith(NativeWidgetAppSettings.new),
      ]);
      expect(
        container.read(supportNativeConsentControllerProvider),
        same(replacement),
      );
      final row = await tester.runAsync(() => _globalRow(f));
      expect(row, isNotNull);
      final reads = f.settingsReads;
      displayed.onChanged!(true);
      expect(container.read(supportDataConsentAdmissionProvider), false);
      expect(f.settingsReads, reads);
      await _settleWithoutPump(tester);
      expect(await tester.runAsync(() => _globalRow(f)), row);
      expect(_globalSwitch(tester), same(displayed));
      await tester.pumpAndSettle();
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'controller replacement fences recipient write after its own binding admission',
    (tester) async {
      final container = await _pump(tester, f, legacy: true);
      await tester.runAsync(() async {
        _button(tester, 'legacy_recipient').onTap!();
      });
      await _pumpUntil(
        tester,
        () => find.byType(SupportPrivacyReviewSheet).evaluate().isNotEmpty,
      );
      await tester.pumpAndSettle();
      expect(find.byType(SupportPrivacyReviewSheet), findsOneWidget);
      final row = await tester.runAsync(f.database.row);
      expect(row, isNotNull);
      final owner = f.runtime.writeOwner;
      f.database.repoA.pauseAdmission();
      _button(tester, 'support_privacy_review_confirm').onTap!();
      await _pumpUntil(tester, () => f.database.repoA.entered!.isCompleted);
      expect(f.runtime.pending, 1);
      expect(f.runtime.writeOwner, greaterThan(owner));
      final admittedOwner = f.runtime.writeOwner;
      final originalIntent = f.controller.view.displayedIntent;
      expect(f.controller.ownsDisplayedIssuer(originalIntent), true);
      final replacement = SupportNativeConsentController(
        runtime: f.runtime,
        readMessages: f.controller.readMessages,
      );
      container.updateOverrides([
        ...nativeWidgetOverrides(f, controller: replacement),
        appSettingsProvider.overrideWith(NativeWidgetAppSettings.new),
      ]);
      expect(
        container.read(supportNativeConsentControllerProvider),
        same(replacement),
      );
      expect(f.controller.ownsDisplayedIssuer(originalIntent), false);
      expect(f.runtime.writeOwner, admittedOwner);
      final driver = tester.state<_LegacyReviewDriverState>(
        find.byType(_LegacyReviewDriver),
      );
      var completed = false;
      unawaited(driver.lastInvocation.then((_) => completed = true));
      f.database.repoA.release!.complete();
      await _pumpUntil(tester, () => completed);
      expect(f.runtime.pending, 0);
      await tester.pumpAndSettle();
      expect(await tester.runAsync(f.database.row), row);
      expect(f.runtime.recipientConfirmed, false);
      expect(
        find.textContaining('Не удалось применить нативный выбор'),
        findsNothing,
      );
      expect(
        replacement.isDisplayedIntentCurrent(replacement.view.displayedIntent),
        true,
      );
      expect(tester.takeException(), isNull);
    },
  );

  for (final control in [
    'connections',
    'game',
    'support',
    'recipient',
    'recovery',
  ]) {
    testWidgets(
      'rendered $control rejects pre-admission lifetime ABA, not a fresh target',
      (tester) async {
        final recovery = control == 'recovery';
        if (recovery) await tester.runAsync(() => _corruptGlobal(f));
        final container = await _pump(tester, f, legacy: !recovery);
        final onTap = recovery
            ? tester
                  .widget<MenuItem>(
                    find.ancestor(
                      of: find.text(_recoveryLabel),
                      matching: find.byType(MenuItem),
                    ),
                  )
                  .onTap
            : _button(tester, 'legacy_$control').onTap;
        expect(onTap, isNotNull);
        await tester.runAsync(() async {
          f.runtime.selectSession('synthetic-away');
          f.runtime.selectSession(NativeFixture.id);
          await f.runtime.refresh();
        });
        Future<SupportContextBlockRow?> rowForControl() =>
            recovery ? _globalRow(f) : f.database.row();
        final row = await tester.runAsync(rowForControl);
        expect(row, isNotNull);
        final reads = f.settingsReads, apiReads = f.api.ids.length;
        var decrypts = 0;
        f.database.primitive.beforeDecrypt = (_) async => decrypts++;
        onTap!();
        if (recovery) {
          expect(container.read(supportDataConsentAdmissionProvider), false);
        }
        expect(f.runtime.pending, 0);
        expect(f.settingsReads, reads);
        expect(f.api.ids.length, apiReads);
        await _settleWithoutPump(tester);
        expect(decrypts, 0);
        expect(await tester.runAsync(rowForControl), row);
        await tester.pumpAndSettle();
        expect(find.byType(SupportPrivacyReviewSheet), findsNothing);
        expect(find.byType(SupportHistorySelectionSheet), findsNothing);
        expect(find.byType(SupportSessionScopeSheet), findsNothing);
        expect(f.runtime.recipientConfirmed, false);
        expect(f.selectedLoads, 0);
        expect(f.api.bulkReads, 0);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'same-binding rendered global switch merges an independent edit without repump',
    (tester) async {
      await tester.runAsync(() => _initializeGlobal(f));
      await _pump(tester, f);
      final displayed = _globalSwitch(tester);
      await tester.runAsync(() async {
        expect(
          await f.database.b.setGrantFromNative(
            NativeFixture.id,
            SupportPermission.reportSupportHistory,
            true,
            isCurrent: () => true,
          ),
          isNotNull,
        );
        await f.runtime.refresh();
      });
      expect(_globalSwitch(tester), same(displayed));
      await tester.runAsync(() async {
        displayed.onChanged!(true);
      });
      await _pumpUntil(
        tester,
        () => find
            .byType(SupportApplicationDataConsentSheet)
            .evaluate()
            .isNotEmpty,
      );
      await tester.pumpAndSettle();
      _button(tester, 'support_application_data_consent_accept').onTap!();
      await _pumpUntil(
        tester,
        () => f.runtime.snapshot.preferences?.allows(_read) == true,
      );
      final policy = (await tester.runAsync(
        () => f.database.b.readForNative(NativeFixture.id),
      ))!;
      expect(policy.preferences!.grants, {
        _read,
        SupportPermission.reportSupportHistory,
      });
      expect(f.runtime.recipientConfirmed, false);
      expect(f.settingsReads, 0);
      expect(f.api.ids, isEmpty);
      expect(f.selectedLoads, 0);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'late preparation failure is not painted into replacement session',
    (tester) async {
      await _pump(tester, f, legacy: true);
      final entered = Completer<void>(), release = Completer<void>();
      f.api.afterRead = () async {
        if (!entered.isCompleted) {
          entered.complete();
          await release.future;
          throw StateError('Synthetic late resolver failure');
        }
      };
      await tester.runAsync(() async {
        _button(tester, 'legacy_recipient').onTap!();
        for (var i = 0; i < 100 && !entered.isCompleted; i++) {
          await Future<void>.delayed(Duration.zero);
        }
      });
      expect(
        entered.isCompleted,
        true,
        reason: 'Actual native resolver reached its synthetic pause',
      );
      final driver = tester.state<_LegacyReviewDriverState>(
        find.byType(_LegacyReviewDriver),
      );
      var completed = false;
      unawaited(driver.lastInvocation.then((_) => completed = true));
      f.runtime.selectSession('synthetic-replacement');
      release.complete();
      await _pumpUntil(tester, () => completed);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Не удалось применить нативный выбор'),
        findsNothing,
      );
      expect(f.runtime.error, isNull);
      expect(find.byType(SupportPrivacyReviewSheet), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'configuration host change before invocation never manufactures a fresh review',
    (tester) async {
      await _pump(tester, f, legacy: true);
      final button = _button(tester, 'legacy_recipient');
      await tester.runAsync(
        () => f.api.put(
          const ApiConfig(
            id: 'synthetic-connection',
            name: 'Synthetic selected connection',
            endpoint: 'http://replacement.invalid:8080/v1/chat/completions',
            apiKey: NativeFixture.canary,
            model: 'stored-model',
          ),
        ),
      );
      final reads = f.settingsReads;
      button.onTap!();
      expect(f.settingsReads, reads);
      await _settleWithoutPump(tester);
      await tester.pumpAndSettle();
      expect(find.byType(SupportPrivacyReviewSheet), findsNothing);
      expect(f.runtime.recipientConfirmed, false);
      expect(tester.takeException(), isNull);
    },
  );
}
