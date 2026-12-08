import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/credentials/api_connection_metadata.dart';
import 'package:glaze_flutter/core/credentials/credential_metadata.dart';
import 'package:glaze_flutter/core/models/support_models.dart' as db;
import 'package:glaze_flutter/features/settings/app_settings_provider.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_permission_store.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_workspace_provider.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_sessions_panel.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_settings_panel.dart';
import 'package:glaze_flutter/shared/widgets/glaze_switch.dart';
import 'package:glaze_flutter/shared/widgets/glaze_tab_bar.dart';

import 'helpers/support_native_fixture.dart';
import 'helpers/support_native_widget_fixture.dart';

const _profile = ApiConnectionMetadata(
  connectionId: 'synthetic-profile',
  displayName: 'Synthetic selectable profile',
  providerId: 'openai',
  protocol: 'openai',
  mode: 'chat',
  endpoint: 'https://synthetic.invalid/v1/chat/completions',
  model: 'synthetic-model',
  llmCredential: CredentialMetadata.absent,
  embeddingCredential: CredentialMetadata.absent,
  embeddingUseSame: false,
  embeddingEnabled: false,
  embeddingEndpoint: '',
  embeddingModel: '',
  embeddingLlmPresetId: '',
);

Future<void> _until(WidgetTester tester, bool Function() ready) async {
  for (var i = 0; !ready() && i < 100; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), true, reason: 'Original synthetic workspace job completed');
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  expect(target, findsOneWidget);
  await tester.runAsync(() => tester.ensureVisible(target));
  await tester.pump(const Duration(milliseconds: 300));
  expect(target.hitTestable(), findsOneWidget);
  await tester.runAsync(() => tester.tap(target));
  await tester.pump();
}

void main() {
  setUpAll(initializeNativeWidgetLocalization);
  for (final empty in [true, false]) {
    testWidgets(
      '${empty ? 'empty history exposes global profile before starting chat' : 'existing session hydrates'}: modes, permissions and profile work',
      (tester) async {
        tester.view.physicalSize = const Size(550, 1100);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final f = (await tester.runAsync(
          () => Future<NativeFixture>.sync(NativeFixture.new),
        ))!;
        if (!empty) {
          await tester.runAsync(
            () => f.database.repoB.createSession(
              const db.SupportSession(
                id: 'synthetic-existing',
                title: 'Existing session',
                createdAt: 1,
                updatedAt: 1,
              ),
            ),
          );
        }
        final container = ProviderContainer(
          overrides: [
            ...nativeWidgetOverrides(f),
            supportSessionStoreProvider.overrideWithValue(f.workspace),
            supportConnectionsProvider.overrideWithValue(const [_profile]),
            appSettingsProvider.overrideWith(NativeWidgetAppSettings.new),
          ],
        );
        SupportWorkspaceState state() =>
            container.read(supportWorkspaceProvider);
        final egress = <String>[];
        Never deny(String action) {
          egress.add(action);
          throw StateError('Unexpected $action');
        }

        try {
          await HttpOverrides.runZoned(
            () => IOOverrides.runZoned(
              () async {
                await tester.pumpWidget(
                  UncontrolledProviderScope(
                    container: container,
                    child: localizedNativeWidget(
                      const Row(
                        children: [
                          SizedBox(
                            width: 56,
                            child: SupportSessionsPanel(collapsed: true),
                          ),
                          Expanded(child: SupportSettingsPanel()),
                        ],
                      ),
                    ),
                  ),
                );
                await _until(
                  tester,
                  () => !state().isLoading && !state().isBusy,
                );
                if (empty) {
                  expect(state().sessions, isEmpty);
                  expect(state().activeSessionId, isEmpty);
                  expect(find.byType(GlazeTabBar), findsOneWidget);
                  expect(
                    find.byKey(const ValueKey('support_connection_selector')),
                    findsOneWidget,
                  );
                  expect(find.text('Общий профиль Астории'), findsOneWidget);
                } else {
                  expect(state().activeSessionId, 'synthetic-existing');
                  expect(f.runtime.snapshot.isAvailable, true);
                  expect(f.runtime.snapshot.preferences!.grants, isEmpty);
                }
                expect(f.runtime.recipientConfirmed, false);
                expect(f.selectedLoads, 0);
                expect(f.settingsReads, 0);

                final strip = find.byKey(
                  const ValueKey('support_settings_mode'),
                );
                expect(
                  tester.widget<GlazeTabBar>(strip).style,
                  GlazeTabBarStyle.underline,
                );
                for (final mode in SupportAssistantMode.values) {
                  final label = find.descendant(
                    of: strip,
                    matching: find.text(mode.shortLabel),
                  );
                  expect(
                    tester.getRect(strip).contains(tester.getCenter(label)),
                    true,
                  );
                  await _tap(tester, label);
                  await _until(
                    tester,
                    () => state().settings.mode == mode && !state().isBusy,
                  );
                  final saved = await tester.runAsync(
                    () => f.workspace.settingsFor(state().activeSessionId),
                  );
                  expect(saved!.mode, mode);
                }

                await _tap(
                  tester,
                  find.byKey(const ValueKey('support_connection_selector')),
                );
                await tester.pump(const Duration(milliseconds: 350));
                await _tap(tester, find.text(_profile.displayName).last);
                await _until(
                  tester,
                  () =>
                      state().settings.apiConfigId == _profile.connectionId &&
                      !state().isBusy,
                );
                final selected = await tester.runAsync(
                  () => f.workspace.settingsFor(state().activeSessionId),
                );
                expect(selected!.apiConfigId, _profile.connectionId);
                expect(selected.modelId, _profile.model);
                expect(f.runtime.recipientConfirmed, false);
                expect(f.selectedLoads, 0);
                expect(f.settingsReads, 0);

                if (empty) {
                  expect(state().sessions, isEmpty);
                  final start = find.byKey(
                    const ValueKey('support_settings_start_session'),
                  );
                  if (start.evaluate().isEmpty) {
                    await tester.scrollUntilVisible(
                      start,
                      250,
                      scrollable: find
                          .descendant(
                            of: find.byKey(
                              const ValueKey('support_settings_scroll'),
                            ),
                            matching: find.byType(Scrollable),
                          )
                          .first,
                    );
                  }
                  expect(
                    find.byType(SupportApplicationDataConsentSheet),
                    findsNothing,
                  );
                  await _tap(tester, start);
                  await _until(
                    tester,
                    () => state().activeSessionId.isNotEmpty && !state().isBusy,
                  );
                  expect(start, findsNothing);
                  expect(
                    find.byType(SupportApplicationDataConsentSheet),
                    findsNothing,
                  );
                }
                final id = state().activeSessionId;
                expect(state().sessions, hasLength(1));
                expect(f.runtime.sessionId, id);
                expect(state().settings.mode, selected.mode);
                expect(state().settings.apiConfigId, selected.apiConfigId);
                expect(state().activeMessages, isEmpty);
                expect(f.runtime.snapshot.isAvailable, true);
                expect(f.runtime.snapshot.preferences!.grants, isEmpty);
                // This fixture uses the legacy-capable store. Perform the same
                // one-time migration as the live runtime before using consent.
                await tester.runAsync(() async {
                  await f.database.a.initializeGlobalFromNative(
                    id,
                    isCurrent: () => f.runtime.sessionId == id,
                  );
                  await f.runtime.refresh();
                });
                await tester.pump();
                final access = find.byKey(
                  const ValueKey('support_application_data_switch'),
                );
                if (access.evaluate().isEmpty) {
                  await tester.scrollUntilVisible(
                    access,
                    250,
                    scrollable: find
                        .descendant(
                          of: find.byKey(
                            const ValueKey('support_settings_scroll'),
                          ),
                          matching: find.byType(Scrollable),
                        )
                        .first,
                  );
                }
                final accessSwitch = find.descendant(
                  of: access,
                  matching: find.byType(GlazeSwitch),
                );
                expect(tester.widget<GlazeSwitch>(accessSwitch).value, isFalse);
                await _tap(tester, access);
                final consent = find.byType(SupportApplicationDataConsentSheet);
                await _until(tester, () => consent.evaluate().isNotEmpty);
                expect(f.runtime.snapshot.preferences!.grants, isEmpty);
                await _tap(
                  tester,
                  find.byKey(
                    const ValueKey('support_application_data_consent_accept'),
                  ),
                );
                await _until(
                  tester,
                  () =>
                      f.runtime.snapshot.preferences?.allows(
                        SupportPermission.readApplicationData,
                      ) ==
                      true,
                );
                await tester.pump(const Duration(milliseconds: 350));
                final policy = (await tester.runAsync(
                  () => f.database.b.readForNative(id),
                ))!.preferences!;
                expect(policy.isGlobal, isTrue);
                expect(policy.grants, {SupportPermission.readApplicationData});
                expect(policy.scope, isNull);
                expect(policy.recipient, isNull);
                expect(tester.widget<GlazeSwitch>(accessSwitch).value, isTrue);
                expect(
                  find.byType(SupportApplicationDataConsentSheet),
                  findsNothing,
                );
                expect(f.runtime.recipientConfirmed, false);
                expect(f.selectedLoads, 0);
                expect(f.settingsReads, 0);
                expect(f.api.ids, isEmpty);
                expect(f.api.bulkReads, 0);
                expect(state().activeMessages, isEmpty);
                await tester.pumpWidget(const SizedBox.shrink());
              },
              createFile: (_) => deny('file/default DB'),
              createDirectory: (_) => deny('directory'),
              socketConnect:
                  (host, port, {sourceAddress, sourcePort = 0, timeout}) =>
                      deny('socket'),
              socketStartConnect:
                  (host, port, {sourceAddress, sourcePort = 0}) =>
                      deny('socket.startConnect'),
            ),
            createHttpClient: (_) => deny('HTTP/model'),
          );
          expect(egress, isEmpty);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.runAsync(f.close);
        }
      },
    );
  }

  test(
    'corrupt permission policy stays denied after workspace hydration',
    () async {
      final f = NativeFixture();
      const id = 'synthetic-corrupt-policy';
      await f.database.repoB.createSession(
        const db.SupportSession(
          id: id,
          title: 'Synthetic session',
          createdAt: 1,
          updatedAt: 1,
        ),
      );
      await f.database.repoB.putContextBlock(
        db.SupportContextBlock(
          id: SupportPermissionStore.codec.idFor(id),
          sessionId: id,
          startMessageId: '',
          endMessageId: '',
          summary: 'workspace-permissions-v1',
          protectedFactsJson: '{"not-a-policy":true}',
          createdAt: 1,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          ...nativeWidgetOverrides(f),
          supportSessionStoreProvider.overrideWithValue(f.workspace),
        ],
      );
      try {
        final ready = container.listen(supportWorkspaceProvider, (_, _) {});
        for (
          var i = 0;
          i < 100 && container.read(supportWorkspaceProvider).isLoading;
          i++
        ) {
          await Future<void>.delayed(Duration.zero);
          await container.pump();
        }
        expect(container.read(supportWorkspaceProvider).activeSessionId, id);
        expect(
          f.runtime.snapshot.availability,
          SupportPermissionAvailability.corrupt,
        );
        expect(f.runtime.snapshot.preferences, isNull);
        expect(f.runtime.recipientConfirmed, false);
        expect(f.selectedLoads, 0);
        expect(f.settingsReads, 0);
        ready.close();
      } finally {
        container.dispose();
        await f.close();
      }
    },
  );
}
