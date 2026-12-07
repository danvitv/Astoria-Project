import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/credentials/secret_redactor.dart';
import 'package:glaze_flutter/core/models/support_models.dart' as db;
import 'package:glaze_flutter/features/support_assistant/state/support_workspace_provider.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_native_runtime.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_provider_fields.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_provider_key_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_provider_screen_controller.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_provider_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_settings_focus.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_settings_panel.dart';
import 'package:go_router/go_router.dart';

import 'support_provider_action_fixture.dart' show ProviderActionFixture;
import 'support_provider_screen_fixture.dart';

const _otherSession = 'manual-provider-other-owner';
const _endpoint =
    'https://synthetic-manual-provider.invalid/v1/chat/completions';
const _apiSettings = ValueKey('synthetic-api-settings');

Map<String, Object?> _settings(SupportAssistantSettings s) => {
  'api': s.apiConfigId,
  'model': s.modelId,
  'mode': s.mode,
  'temperature': s.temperature,
  'tokens': s.maxTokens,
  'reasoning': s.reasoningEffort,
  'dcp': s.dcpCompressionEnabled,
};

SupportWorkspaceNotifier _workspace(ProviderScreenFixture f) =>
    f.root.container.read(supportWorkspaceProvider.notifier);

Future<Map<String, Object?>> _saved(
  WidgetTester tester,
  ProviderScreenFixture f, [
  String session = ProviderActionFixture.sessionId,
]) async => _settings(
  await f.join(
    tester,
    () =>
        f.root.container.read(supportSessionStoreProvider).settingsFor(session),
    label: 'original stored Astoria settings',
  ),
);

Future<void> _workspaceIdle(
  WidgetTester tester,
  ProviderScreenFixture f,
) async {
  await tester.pump();
  await f.real(tester, () => Future<void>.delayed(Duration.zero));
  await f.until(tester, () {
    final state = f.root.container.read(supportWorkspaceProvider);
    return !state.isLoading && !state.isBusy;
  }, label: 'actual workspace settings tail');
}

Future<void> _mountPanel(
  WidgetTester tester,
  ProviderScreenFixture f, {
  bool legacyScoped = true,
}) async {
  tester.view.physicalSize = const Size(1100, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await f.mount(tester, legacyScoped: legacyScoped);
  await f.join(tester, () async {
    await f.root.backing.support.createSession(
      const db.SupportSession(
        id: _otherSession,
        title: 'Synthetic second owner',
        createdAt: 1,
        updatedAt: 1,
      ),
    );
    f.root.container.read(supportWorkspaceProvider);
    await f.root.container.pump();
    await _workspace(f).refresh();
    _workspace(f).selectSession(ProviderActionFixture.sessionId);
    await _workspace(f).refresh();
  }, label: 'declared memory workspace initialization');
  final router = GoRouter(
    initialLocation: '/',
    routes: [
      GoRoute(
        path: '/',
        builder: (_, _) => const Scaffold(
          body: SupportSettingsPanel(focus: SupportSettingsFocus.connection),
        ),
      ),
      GoRoute(
        path: '/tools/api',
        builder: (_, _) => const Scaffold(key: _apiSettings),
      ),
    ],
  );
  addTearDown(router.dispose);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: f.root.container,
      child: EasyLocalization(
        supportedLocales: const [Locale('en')],
        path: 'declared-memory-only',
        assetLoader: const ProviderMemoryLoader(),
        startLocale: const Locale('en'),
        saveLocale: false,
        child: Builder(
          builder: (context) => MaterialApp.router(
            locale: context.locale,
            localizationsDelegates: context.localizationDelegates,
            supportedLocales: context.supportedLocales,
            routerConfig: router,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
  await _workspaceIdle(tester, f);
  await f.join(
    tester,
    () => f.root.container.read(supportConnectionMetadataProvider.future),
    label: 'original API picker metadata settled before passive baseline',
  );
  await tester.pump();
  expect(
    find.byKey(const ValueKey('support_connection_selector')),
    findsOneWidget,
  );
}

Future<Finder> _revealUse(WidgetTester tester, ProviderScreenFixture f) async {
  final use = find.byKey(const ValueKey('support_provider_use_astoria'));
  if (use.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      use,
      150,
      scrollable: find
          .descendant(
            of: find.byKey(const ValueKey('support_provider_scroll')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
  }
  await f.reveal(tester, use);
  return use;
}

Future<void> _finishRoute(WidgetTester tester, Finder child) async {
  final route = ModalRoute.of(tester.element(child))!;
  await tester.pump();
  await tester.pump(route.transitionDuration + const Duration(microseconds: 1));
  await tester.pump();
  expect(route.isCurrent, isTrue);
}

Future<void> _openPicker(WidgetTester tester, ProviderScreenFixture f) async {
  final selector = find.byKey(const ValueKey('support_connection_selector'));
  await Scrollable.ensureVisible(tester.element(selector), alignment: 0.5);
  await tester.pump();
  expect(selector.hitTestable(), findsOneWidget);
  await f.real(tester, () => tester.tap(selector));
  await tester.pump();
  await _finishRoute(tester, find.text('Добавить провайдера'));
  expect(find.text('Не выбрано'), findsOneWidget);
  expect(find.text('Добавить провайдера').hitTestable(), findsOneWidget);
}

Future<void> _addFromPicker(
  WidgetTester tester,
  ProviderScreenFixture f,
) async {
  final add = find.text('Добавить провайдера');
  await f.real(tester, () => tester.tap(add));
  await f.until(
    tester,
    () => find.byType(SupportProviderSheet).evaluate().isNotEmpty,
    label: 'existing native provider entry from actual API picker',
  );
  await _finishRoute(tester, find.byType(SupportProviderSheet));
  await f.until(
    tester,
    () => f.controller(tester)?.hasForm == true,
    label: 'direct creation after original native route binding',
  );
  await tester.pump();
  await tester.pump();
  expect(find.text('Добавить провайдера'), findsNothing);
  expect(find.byKey(_apiSettings), findsNothing);
}

Future<SupportProviderScreenController> _create(
  WidgetTester tester,
  ProviderScreenFixture f, {
  bool custom = false,
}) async {
  await _openPicker(tester, f);
  await _addFromPicker(tester, f);
  final c = f.controller(tester)!;
  expect(c.purpose, SupportProviderPurpose.astoria);
  expect(c.connections, isNull);
  expect(
    find.byKey(const ValueKey('support_provider_mode_create')),
    findsNothing,
  );
  for (final field in [
    'purpose',
    'max_tokens',
    'context_size',
    'temperature',
  ]) {
    expect(find.byKey(ValueKey('support_provider_$field')), findsNothing);
  }
  await f.text(tester, 'support_provider_name', 'Synthetic manual provider');
  await f.text(tester, 'support_provider_model', 'synthetic-manual-model');
  if (custom) {
    await f.tap(tester, 'support_provider_custom_endpoint');
    await f.text(tester, 'support_provider_endpoint', _endpoint);
  }
  await f.tap(tester, 'support_provider_review');
  final preview = c.binding.preview(c.review!)!;
  expect(preview.purpose, SupportProviderPurpose.astoria);
  expect(preview.after!.model, 'synthetic-manual-model');
  expect(preview.after!.maxTokens, 512);
  expect(preview.after!.contextSize, 32768);
  expect(preview.after!.temperature, 0.7);
  if (custom) {
    expect(preview.after!.endpoint, _endpoint);
    expect(preview.destinationKind, SupportProviderDestinationKind.customHttps);
    expect(
      tester
          .widget<SupportProviderButton>(
            find.byKey(const ValueKey('support_provider_confirm')),
          )
          .onTap,
      isNull,
    );
    await f.tap(tester, 'support_provider_custom_confirm');
  }
  expect(f.root.requests, isEmpty);
  await f.tap(tester, 'support_provider_confirm');
  final actual = await f.join(
    tester,
    () => c.originalJob!,
    label: 'original keyless native creation fact',
  );
  expect(actual.code, SupportProviderActionCode.applied);
  expect(actual.applied!.purpose, SupportProviderPurpose.astoria);
  await _revealUse(tester, f);
  return c;
}

Future<void> _submitKey(WidgetTester tester, ProviderScreenFixture f) async {
  final c = f.controller(tester)!;
  await f.tap(tester, 'support_provider_result_key_open');
  final target = c.keyEntry!;
  expect(target.requiresCustomConfirmation, isTrue);
  final field = find.byKey(const ValueKey('support_provider_key_input'));
  expect(field, findsNothing);
  expect(target.destinations, [_endpoint]);
  await f.tap(tester, 'support_provider_key_custom_confirm');
  await f.until(
    tester,
    () => target.readyForInput && field.evaluate().isNotEmpty,
    label: 'separate exact native key destination confirmation',
  );
  await f.text(
    tester,
    'support_provider_key_input',
    ProviderActionFixture.secret,
  );
  final input = tester.widget<TextField>(field);
  expect(input.obscureText, isTrue);
  await f.tap(tester, 'support_provider_key_submit', waits: false);
  expect(input.controller!.text, isEmpty);
  expect(
    f.root.backing.redaction.redactor.redactText(ProviderActionFixture.secret),
    SecretRedactor.removed,
  );
}

void main() {
  for (final migratedGrants in [false, true]) {
    final policy = migratedGrants
        ? 'global with migrated grants'
        : 'default-OFF';
    providerScreenTest(
      'empty API picker Add pushes /tools/api passively with $policy',
      (tester, f) async {
        await _mountPanel(tester, f, legacyScoped: false);
        expect(
          await f.join(
            tester,
            f.root.api.getConfigIds,
            label: 'empty API profiles',
          ),
          isEmpty,
        );
        await _openPicker(tester, f);
        final runtime = f.root.controller.runtime;
        final preferences = runtime.localPermissionSnapshot.preferences!;
        expect(preferences.isGlobal, isTrue);
        expect(preferences.grants, {
          if (migratedGrants) ...{
            SupportPermission.readSafeSettings,
            SupportPermission.confirmedSettingsChanges,
          },
        });
        expect(
          preferences.allows(SupportPermission.readSafeSettings),
          migratedGrants,
        );
        final vault = List.of(f.root.backing.storage.operations);
        final database = List.of(f.root.backing.events);
        final add = find.text('Добавить провайдера');
        final picker = ModalRoute.of(tester.element(add))!;
        await f.real(tester, () => tester.tap(add));
        final destination = find.byKey(_apiSettings);
        await f.until(
          tester,
          () => destination.evaluate().isNotEmpty,
          label: 'normal API settings route from actual API picker',
        );
        await _finishRoute(tester, destination);
        await tester.pump(picker.reverseTransitionDuration);
        expect(GoRouter.of(tester.element(destination)).canPop(), isTrue);
        expect(find.text('Добавить провайдера'), findsNothing);
        expect(
          find.byType(SupportProviderSheet, skipOffstage: false),
          findsNothing,
        );
        for (final key in ['form', 'permissions_open', 'use_astoria']) {
          expect(find.byKey(ValueKey('support_provider_$key')), findsNothing);
        }
        expect(f.root.backing.storage.operations, vault);
        expect(f.root.backing.events, database);
        expect(f.root.requests, isEmpty);
        expect(runtime.localPermissionSnapshot.preferences, same(preferences));
      },
      permissions: migratedGrants,
    );
  }

  providerScreenTest(
    'first key registration retires the old manual sheet before vault admission',
    (tester, f) async {
      await _mountPanel(tester, f);
      final before = await _saved(tester, f);
      final c = await _create(tester, f, custom: true);
      final id = c.actualResult!.applied!.value!.connectionId;
      final consentOwner = f.root.controller;
      final mutations = f.root.native.mutations;
      final stamp = mutations.observe()!;
      final storage = f.root.backing.storage;
      final operationCount = storage.operations.length;
      expect(
        f.root.backing.redaction.redactor.isKnownSecretFree(
          ProviderActionFixture.secret,
        ),
        isTrue,
      );

      await _submitKey(tester, f);
      final keySheet = find.byType(SupportProviderKeySheet);
      await f.until(
        tester,
        () => !c.current && keySheet.evaluate().isEmpty,
        label: 'original manual owner retired on first redaction registration',
      );
      expect(f.root.controller, isNot(same(consentOwner)));
      expect(mutations.isCurrent(stamp), isTrue);
      expect(storage.operations.skip(operationCount), isNot(contains('write')));
      expect(
        find.byKey(const ValueKey('support_provider_use_astoria')),
        findsNothing,
      );
      expect(
        find.text(ProviderActionFixture.secret, findRichText: true),
        findsNothing,
      );
      final facts = await f.join(
        tester,
        () => f.root.native.credentialReader.readConfiguration(
          connectionId: id,
          isCurrent: () => mutations.isCurrent(stamp),
        ),
        label: 'retired submission leaves the original credential unconfigured',
      );
      expect(facts.nativeManaged, isTrue);
      expect(facts.metadata?.configured, isFalse);
      expect(await _saved(tester, f), before);
      expect(mutations.isCurrent(stamp), isTrue);
      expect(storage.operations.skip(operationCount), isNot(contains('write')));
      expect(f.root.requests, isEmpty);
    },
  );

  providerScreenTest(
    'manual custom URL -> exact review -> keyless create -> trusted key -> explicit Use only',
    (tester, f) async {
      await _mountPanel(tester, f);
      // Exercise a live sheet with an already-known synthetic value. The
      // first-registration test above covers replacement of the consent owner.
      f.root.backing.redaction.registerSecret(ProviderActionFixture.secret);
      await _workspaceIdle(tester, f);
      final before = await _saved(tester, f);
      final c = await _create(tester, f, custom: true);
      final applied = c.actualResult!.applied!;
      final id = applied.value!.connectionId;
      final row = await f.join(
        tester,
        () => f.root.api.getById(id),
        label: 'actual blank-key native provider row',
      );
      expect(row!.apiKey, isEmpty);
      expect(row.embeddingApiKey, isEmpty);
      expect(await _saved(tester, f), before); // Creation never selects it.
      expect(
        _settings(f.root.container.read(supportWorkspaceProvider).settings),
        before,
      );
      final mutations = f.root.native.mutations;
      final stamp = mutations.observe()!;
      await _submitKey(tester, f);
      await f.until(
        tester,
        () => !mutations.isCurrent(stamp) && mutations.observe() != null,
        label: 'original native key mutation fence settled',
      );
      await f.until(
        tester,
        () => find
            .descendant(
              of: find.byType(SupportProviderKeySheet),
              matching: find.text(
                'Key saved (${ProviderActionFixture.secret.runes.length})',
              ),
            )
            .evaluate()
            .isNotEmpty,
        label: 'original trusted native key submission settled',
      );
      expect(c.current, isTrue); // Its own config/key fences do not revoke it.
      expect(applied.value, isNotNull);
      final readiness = await f.join(
        tester,
        () => c.binding.readiness(applied),
        label: 'durable credential metadata from the original profile',
      );
      expect(readiness?.credentialConfigured, isTrue);
      expect(
        readiness?.characterCount,
        ProviderActionFixture.secret.runes.length,
      );
      final stored = await f.join(
        tester,
        () => f.root.api.getById(id),
        label: 'provider row remains keyless after native storage',
      );
      expect(stored!.apiKey, isEmpty);
      expect(stored.embeddingApiKey, isEmpty);
      expect(await _saved(tester, f), before); // Key entry is not assignment.
      final use = tester
          .widget<SupportProviderButton>(await _revealUse(tester, f))
          .onTap!;
      await f.tap(tester, 'support_provider_use_astoria', waits: false);
      await _workspaceIdle(tester, f);
      final expected = {
        ...before,
        'api': id,
        'model': 'synthetic-manual-model',
      };
      expect(await _saved(tester, f), expected);
      expect(
        _settings(f.root.container.read(supportWorkspaceProvider).settings),
        expected,
      );
      await f.real(tester, () async => use()); // Retained gesture cannot retry.
      await tester.pump();
      await _workspaceIdle(tester, f);
      expect(await _saved(tester, f), expected);
      expect(
        f.root.container.read(supportWorkspaceProvider).activeMessages,
        isEmpty,
      );
      expect(f.root.requests, isEmpty); // No catalog, probe or generation send.
      expect(find.text(ProviderActionFixture.secret), findsNothing);
    },
  );

  for (final owner in ['closed', 'B', 'A-B-A']) {
    providerScreenTest('retained original manual Use denied after $owner', (
      tester,
      f,
    ) async {
      await _mountPanel(tester, f);
      final a = await _saved(tester, f);
      final b = await _saved(tester, f, _otherSession);
      final c = await _create(tester, f);
      final retained = tester
          .widget<SupportProviderButton>(
            find.byKey(const ValueKey('support_provider_use_astoria')),
          )
          .onTap!;
      if (owner == 'closed') {
        await f.tap(tester, 'support_provider_cancel', waits: false);
      } else {
        await f.join(tester, () async {
          _workspace(f).selectSession(_otherSession);
          await _workspace(f).refresh();
          if (owner == 'A-B-A') {
            _workspace(f).selectSession(ProviderActionFixture.sessionId);
            await _workspace(f).refresh();
          }
        }, label: 'actual workspace owner replacement');
      }
      await f.real(tester, () async => retained());
      await tester.pump();
      await _workspaceIdle(tester, f);
      expect(c.current, isFalse);
      expect(await _saved(tester, f), a);
      expect(await _saved(tester, f, _otherSession), b);
      expect(f.root.requests, isEmpty);
    });
  }

  providerScreenTest(
    'manual Use callback rejects a foreign original applied handle',
    (tester, f) async {
      await _mountPanel(tester, f);
      final before = await _saved(tester, f);
      final c = await _create(tester, f);
      final use = tester
          .widget<SupportProviderSheet>(find.byType(SupportProviderSheet))
          .onUseConnection!;
      final foreign = f.root.bind();
      final other = await f.join(tester, () async {
        final review = (await foreign.prepare(
          const SupportProviderSetupInput(
            purpose: SupportProviderPurpose.astoria,
            name: 'Synthetic foreign provider',
            protocol: 'openai',
            endpoint: 'https://api.openai.com/v1/chat/completions',
            model: 'synthetic-foreign-model',
            maxTokens: 512,
            contextSize: 32768,
            temperature: 0.7,
          ),
        ))!;
        return foreign.confirm(review)!;
      }, label: 'foreign actual native creation');
      expect(other.applied!.value, isNotNull);
      expect(c.current, isTrue);
      expect(use(other.applied!), isFalse);
      await tester.pump();
      await _workspaceIdle(tester, f);
      expect(await _saved(tester, f), before);
      expect(f.root.requests, isEmpty);
    },
  );

  providerScreenTest(
    'manual Add retains settings intent from before the API picker',
    (tester, f) async {
      await _mountPanel(tester, f);
      await _openPicker(tester, f);
      final add = find
          .ancestor(
            of: find.text('Добавить провайдера'),
            matching: find.byType(GestureDetector),
          )
          .first;
      final retained = tester.widget<GestureDetector>(add).onTap!;
      await f.join(tester, () async {
        _workspace(f).selectSession(_otherSession);
        await _workspace(f).refresh();
        _workspace(f).selectSession(ProviderActionFixture.sessionId);
        await _workspace(f).refresh();
      }, label: 'A-B-A before manual Add');
      await f.real(tester, () async => retained());
      await tester.pump();
      await tester.pump();
      expect(find.byType(SupportProviderSheet), findsNothing);
      expect(find.byKey(_apiSettings), findsNothing);
      expect(f.root.requests, isEmpty);
    },
  );
}
