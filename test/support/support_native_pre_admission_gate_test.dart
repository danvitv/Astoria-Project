import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/models/support_models.dart';
import 'package:glaze_flutter/features/settings/app_settings_provider.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_scope.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_data_consent_admission.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_privacy_group.dart';
import 'package:glaze_flutter/shared/widgets/glaze_switch.dart';

import 'helpers/support_native_fixture.dart';
import 'helpers/support_native_widget_fixture.dart';

// Current native UI and legacy controller admission use real encrypted policies.
const _replacement = 'synthetic-replacement-support';
const _newMessage = 'synthetic-replacement-message';
const _access = SupportPermission.readApplicationData;
const _changes = ['session', 'scope', 'lifetime ABA'];

GlazeSwitch _switch(WidgetTester tester) => tester.widget<GlazeSwitch>(
  find.descendant(
    of: find.byKey(const ValueKey('support_application_data_switch')),
    matching: find.byType(GlazeSwitch),
  ),
);

Future<void> _pump(WidgetTester tester, NativeFixture fixture) async {
  await tester.runAsync(() async {
    expect(
      await fixture.database.a.initializeGlobalFromNative(
        NativeFixture.id,
        isCurrent: () => true,
      ),
      isNotNull,
    );
    expect(await fixture.runtime.refresh(), true);
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...nativeWidgetOverrides(fixture),
        appSettingsProvider.overrideWith(NativeWidgetAppSettings.new),
      ],
      child: localizedNativeWidget(
        ListView(children: const [SupportPrivacyGroup()]),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<SupportPermissionPreferences> _policy(NativeFixture fixture) async =>
    (await fixture.database.b.readForNative(
      fixture.runtime.sessionId,
    )).preferences!;

// Include the original legacy row, the replacement/global row, and all other
// data. A stale intent must not rewrite a policy even if grants remain empty.
Future<Map<String, List<Object?>>> _rows(NativeFixture fixture) async => {
  ...await fixture.database.preserved(),
  'original policy': [await fixture.database.row()],
};

bool _available(NativeFixture fixture, SupportPermission right) => fixture
    .controller
    .view
    .rights
    .firstWhere((r) => r.right == right)
    .available;

void _expectNoRecipientAccess(NativeFixture fixture) {
  expect(fixture.runtime.pending, 0);
  expect(fixture.runtime.recipientConfirmed, false);
  expect(fixture.settingsReads, 0);
  expect(fixture.api.ids, isEmpty);
  expect(fixture.selectedLoads, 0);
  expect(fixture.api.bulkReads, 0);
}

Future<void> _change(NativeFixture fixture, String change) async {
  final originalOwner = fixture.runtime.writeOwner;
  final originalLifetime = fixture.runtime.lifetime;
  final original = await _policy(fixture);
  switch (change) {
    case 'session':
      fixture.runtime.selectSession(_replacement);
    case 'scope':
      await fixture.database.repoB.appendMessage(
        const SupportMessage(
          id: 'synthetic-new-range-message',
          sessionId: NativeFixture.id,
          role: 'user',
          body: 'STATIC_GATE_NEW_RANGE_BODY',
          cardsJson: '[]',
          createdAt: 5,
        ),
      );
      expect(
        await fixture.database.b.selectScopeFromNative(
          NativeFixture.id,
          SupportPermissionScope(
            selectionRevision: original.scope!.selectionRevision + 1,
            supportHistory: SupportMessageSelection([
              'synthetic-new-range-message',
            ]),
            safeCategories: [SupportSafeCategory.connections],
          ),
          isCurrent: () => true,
        ),
        isNotNull,
      );
    case 'lifetime ABA':
      fixture.runtime.selectSession(_replacement);
      fixture.runtime.selectSession(NativeFixture.id);
  }
  expect(await fixture.runtime.refresh(), true);
  expect(fixture.runtime.writeOwner, isNot(originalOwner));
  expect(
    fixture.runtime.sessionId,
    change == 'session' ? _replacement : NativeFixture.id,
  );
  if (change == 'scope') {
    expect(fixture.runtime.lifetime, originalLifetime);
    expect((await _policy(fixture)).scope!.sameAs(original.scope), false);
  } else {
    expect(fixture.runtime.lifetime, isNot(originalLifetime));
  }
  if (change == 'lifetime ABA') {
    final restored = await _policy(fixture);
    expect(restored.policyIdentity, original.policyIdentity);
    expect(restored.revision, original.revision);
    expect(restored.scope!.sameAs(original.scope), true);
  }
}

Future<void> _seedReplacement(NativeFixture fixture) async {
  await fixture.database.repoB.createSession(
    const SupportSession(
      id: _replacement,
      title: 'Synthetic replacement',
      createdAt: 1,
      updatedAt: 1,
    ),
  );
  await fixture.database.repoB.appendMessage(
    const SupportMessage(
      id: _newMessage,
      sessionId: _replacement,
      role: 'user',
      body: 'STATIC_GATE_REPLACEMENT_BODY',
      cardsJson: '[]',
      createdAt: 2,
    ),
  );
  await fixture.database.b.selectScopeFromNative(
    _replacement,
    SupportPermissionScope(
      selectionRevision: 1,
      supportHistory: SupportMessageSelection([_newMessage]),
      safeCategories: [SupportSafeCategory.connections],
    ),
    isCurrent: () => true,
  );
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    await initializeNativeWidgetLocalization();
  });
  late NativeFixture fixture;
  setUp(() async {
    fixture = NativeFixture();
    await fixture.seed();
    await _seedReplacement(fixture);
  });
  tearDown(() => fixture.close());

  for (final change in _changes) {
    testWidgets('displayed global switch rejects pre-admission $change', (
      tester,
    ) async {
      await _pump(tester, fixture);
      final displayed = _switch(tester);
      final oldHandler = displayed.onChanged;
      expect(oldHandler, isNotNull);
      expect(displayed.value, false);
      expect(_available(fixture, _access), true);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SupportPrivacyGroup)),
        listen: false,
      );
      expect(container.read(supportDataConsentAdmissionProvider), false);

      // The old switch must still be displayed when the new target is ready.
      // Do not pump a frame between changing the target and invoking it.
      await tester.runAsync(() => _change(fixture, change));
      expect(identical(_switch(tester), displayed), true);
      expect(_available(fixture, _access), true);
      final before = await tester.runAsync(() => _rows(fixture));
      expect((await tester.runAsync(() => _policy(fixture)))!.grants, isEmpty);

      oldHandler!(true);
      expect(identical(_switch(tester), displayed), true);
      expect(container.read(supportDataConsentAdmissionProvider), false);
      await tester.pumpAndSettle();
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect((await tester.runAsync(() => _policy(fixture)))!.grants, isEmpty);
      expect(await tester.runAsync(() => _rows(fixture)), before);
      _expectNoRecipientAccess(fixture);
      expect(tester.takeException(), isNull);
    });
  }

  // The fine-grained rights no longer have switches in global settings. Drive
  // their existing public admission API with the actual emitted view intent.
  for (final right in [
    SupportPermission.readSafeSettings,
    SupportPermission.reportSupportHistory,
  ]) {
    test(
      'gate control: current legacy ${right.name} grants without model consent',
      () async {
        final view = fixture.controller.view;
        expect(_available(fixture, right), true);
        expect((await _policy(fixture)).grants, isEmpty);
        final review = await fixture.controller.prepareReview(
          displayedIntent: view.displayedIntent,
          resolveRecipient: false,
        );
        expect(review, isNotNull);
        expect(await fixture.controller.setGrant(review!, right, true), true);
        expect((await _policy(fixture)).grants, {right});
        _expectNoRecipientAccess(fixture);
      },
    );

    for (final change in _changes) {
      test(
        'legacy ${right.name} rejects displayed intent after $change',
        () async {
          final view = fixture.controller.view;
          final displayedRight = view.rights.firstWhere(
            (r) => r.right == right,
          );
          expect(view.displayedIntent, isNotNull);
          expect(displayedRight.enabled, false);
          expect(displayedRight.available, true);
          expect(fixture.runtime.recipientConfirmed, false);
          await _change(fixture, change);
          expect(_available(fixture, right), true);
          expect((await _policy(fixture)).grants, isEmpty);
          final before = await _rows(fixture);

          final review = await fixture.controller.prepareReview(
            displayedIntent: view.displayedIntent,
            resolveRecipient: false,
          );
          expect(
            review,
            isNull,
            reason:
                'Old displayed intent must not admit the fresh $change target',
          );
          expect((await _policy(fixture)).grants, isEmpty);
          expect(await _rows(fixture), before);
          _expectNoRecipientAccess(fixture);
        },
      );
    }
  }
}
