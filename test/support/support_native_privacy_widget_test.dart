import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/models/support_consent_selection.dart';
import 'package:glaze_flutter/core/models/support_models.dart';
import 'package:glaze_flutter/features/settings/app_settings_provider.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_scope.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_native_consent_controller.dart'
    show SupportNativeSelectionIntents;
import 'package:glaze_flutter/features/support_assistant/services/support_permission_codec.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_privacy_group.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_settings_panel.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_history_selection_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_surface_layout.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_workspace_provider.dart';
import 'package:glaze_flutter/shared/widgets/glaze_action_button.dart';
import 'package:glaze_flutter/shared/widgets/glaze_switch.dart';
import 'package:glaze_flutter/shared/widgets/menu_group.dart';
import 'package:glaze_flutter/shared/widgets/sheet_view.dart';

import 'helpers/support_legacy_history_widget_driver.dart';
import 'helpers/support_native_fixture.dart';
import 'helpers/support_native_widget_fixture.dart';
import 'synthetic_consent_selection_fixture.dart';

const _access = 'support_application_data_switch';
const _accept = 'support_application_data_consent_accept';
const _decline = 'support_application_data_consent_decline';
const _recovery = 'Сбросить повреждённое согласие';
const _read = SupportPermission.readApplicationData;

Future<void> _pump(
  WidgetTester tester,
  NativeFixture f, {
  String language = 'ru',
  bool panel = false,
  bool legacyHistory = false,
}) async {
  final privacy = panel
      ? const SupportSettingsPanel()
      : ListView(children: const [SupportPrivacyGroup()]);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        ...nativeWidgetOverrides(f),
        appSettingsProvider.overrideWith(NativeWidgetAppSettings.new),
        if (panel) supportWorkspaceProvider.overrideWith(_PanelWorkspace.new),
        if (panel) supportConnectionsProvider.overrideWithValue(const []),
      ],
      child: localizedNativeWidget(
        legacyHistory
            ? SupportLegacyHistoryWidgetDriver(child: privacy)
            : privacy,
        language: language,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

class _PanelWorkspace extends SupportWorkspaceNotifier {
  @override
  SupportWorkspaceState build() => const SupportWorkspaceState(
    activeSessionId: NativeFixture.id,
    settings: SupportAssistantSettings(
      apiConfigId: 'synthetic-connection',
      modelId: 'synthetic-model',
    ),
    isLoading: false,
  );
}

Future<void> _show(WidgetTester tester, String key) async {
  final finder = find.byKey(ValueKey(key));
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(
      finder,
      250,
      scrollable: find
          .byWidgetPredicate(
            (widget) =>
                widget is Scrollable &&
                widget.axisDirection == AxisDirection.down,
          )
          .last,
    );
  }
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

Future<void> _turns(WidgetTester tester) async {
  for (var i = 0; i < 24; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  await _show(tester, key);
  final finder = find.byKey(ValueKey(key));
  expect(finder.hitTestable(), findsOneWidget);
  await tester.tap(finder);
  await _turns(tester);
}

GlazeSwitch _switch(WidgetTester tester) => tester.widget<GlazeSwitch>(
  find.descendant(
    of: find.byKey(const ValueKey(_access)),
    matching: find.byType(GlazeSwitch),
  ),
);

void _expectNoSourceReads(NativeFixture f) {
  expect(f.settingsReads, 0);
  expect(f.api.ids, isEmpty);
  expect(f.api.bulkReads, 0);
  expect(f.selectedLoads, 0);
  expect(f.runtime.recipientConfirmed, false);
}

Future<void> _initializeGlobal(WidgetTester tester, NativeFixture f) async {
  final policy = await _native(
    tester,
    () => f.database.a.initializeGlobalFromNative(
      NativeFixture.id,
      isCurrent: () => true,
    ),
  );
  expect(policy, isNotNull);
  expect(await _native(tester, () => f.runtime.refresh()), true);
}

Future<SupportContextBlockRow?> _globalRow(
  WidgetTester tester,
  NativeFixture f,
) => _native(tester, () {
  final db = f.database.db;
  return (db.select(db.supportContextBlocks)
        ..where((t) => t.id.equals(SupportPermissionCodec.globalId)))
      .getSingleOrNull();
});

Future<Map<String, List<Object>>> _nonPolicyData(
  WidgetTester tester,
  NativeFixture f,
) => _native(tester, () async {
  final data = await f.database.preserved();
  // The legacy fixture excludes only its per-chat policy row.
  data['others'] = [
    for (final row in data['others']!.cast<SupportContextBlockRow>())
      if (row.id != SupportPermissionCodec.globalId) row,
  ];
  return data;
});

Future<void> _corruptGlobal(WidgetTester tester, NativeFixture f) async {
  await _initializeGlobal(tester, f);
  await _native(tester, () async {
    await f.database.repoB.mutateAssistantPermissions(
      currentSessionId: NativeFixture.id,
      mutate: (block) => block.copyWith(protectedFactsJson: '{}'),
      isCurrent: () => true,
    );
    await f.runtime.refresh();
  });
  expect(
    f.runtime.snapshot.availability,
    SupportPermissionAvailability.corrupt,
  );
}

Future<void> _recover(WidgetTester tester) async {
  final finder = find.text(_recovery);
  expect(finder.hitTestable(), findsOneWidget);
  await tester.tap(finder);
  await _turns(tester);
}

Future<void> _openLegacyHistory(
  WidgetTester tester,
  NativeFixture f,
  SupportConsentSelectionSource source,
) async {
  final settingsReads = f.settingsReads;
  final apiIds = [...f.api.ids];
  _startLegacyHistory(tester, source);
  await _turns(tester);
  expect(find.byType(SupportHistorySelectionSheet), findsOneWidget);
  expect(f.settingsReads, settingsReads);
  expect(f.api.ids, apiIds);
  expect(f.api.bulkReads, 0);
  expect(f.selectedLoads, 0);
  expect(f.runtime.recipientConfirmed, false);
  for (final canary in [
    NativeFixture.canary,
    SyntheticConsentSelectionFixture.bodyCanary,
    SyntheticConsentSelectionFixture.cardCanary,
    SyntheticConsentSelectionFixture.reasoningCanary,
    SyntheticConsentSelectionFixture.pathCanary,
    'SYNTHETIC_PERMISSION_CANARY history',
  ]) {
    expect(find.textContaining(canary), findsNothing);
  }
}

void _startLegacyHistory(
  WidgetTester tester,
  SupportConsentSelectionSource source,
) {
  // This opener exists only in the compatibility driver. Exercise the real
  // picker below with gestures, without relying on the driver's button layout.
  final open = tester
      .widget<GlazeActionButton>(
        find.byKey(ValueKey('support_legacy_history_${source.name}')),
      )
      .onTap;
  expect(open, isNotNull);
  open!();
}

Future<void> _saveLegacyHistory(WidgetTester tester) async {
  final driver = tester.state<SupportLegacyHistoryWidgetDriverState>(
    find.byType(SupportLegacyHistoryWidgetDriver),
  );
  final calls = driver.selectionCalls;
  await _tap(tester, 'support_privacy_select_messages');
  expect(await _native(tester, () => driver.completion!), true);
  expect(driver.selectionCalls, calls + 1);
  expect(find.byType(SupportHistorySelectionSheet), findsNothing);
}

Finder _legacyHistoryBack(WidgetTester tester) {
  final sheet = find.byType(SheetView);
  expect(sheet, findsOneWidget);
  expect(tester.widget<SheetView>(sheet).showBack, false);
  final title = find.descendant(
    of: sheet,
    matching: find.byType(SupportSheetTitle),
  );
  expect(title, findsOneWidget);
  expect(
    find.descendant(
      of: sheet,
      matching: find.text(tester.widget<SupportSheetTitle>(title).title),
    ),
    findsOneWidget,
  );
  final back = find.descendant(
    of: sheet,
    matching: find.widgetWithIcon(IconButton, Icons.arrow_back),
  );
  expect(back, findsOneWidget);
  expect(back.hitTestable(), findsOneWidget);
  expect(tester.widget<IconButton>(back).onPressed, isNotNull);
  expect(tester.getSize(back).width, greaterThanOrEqualTo(48));
  expect(tester.getSize(back).height, greaterThanOrEqualTo(48));
  return back;
}

Future<void> _backLegacyHistory(WidgetTester tester) async {
  await tester.tap(_legacyHistoryBack(tester));
  await tester.pumpAndSettle();
}

Future<T> _native<T>(
  WidgetTester tester,
  Future<T> Function() operation,
) async {
  var done = false;
  T? result;
  Object? error;
  unawaited(
    operation().then(
      (value) {
        result = value;
        done = true;
      },
      onError: (Object e) {
        error = e;
        done = true;
      },
    ),
  );
  // Drive both the widget clock and real SQLite/AEAD callbacks to a measured
  // completion, rather than awaiting a future trapped in the fake widget clock.
  // Keep guarded assertions in the caller: operation may finish during pump.
  for (var i = 0; !done && i < 100; i++) {
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump(const Duration(milliseconds: 10));
  }
  if (error != null) throw error!;
  expect(done, true, reason: 'Synthetic native operation completed');
  return result as T;
}

Future<SupportPermissionPreferences> _policy(
  WidgetTester tester,
  NativeFixture f,
) => _native(
  tester,
  () async => (await f.database.b.readForNative(NativeFixture.id)).preferences!,
);

Future<void> _game(
  NativeFixture f, {
  int count = 4,
  String id = 'game-session',
  bool hidden = false,
}) async {
  final db = f.database.db;
  await db
      .into(db.characters)
      .insert(
        CharactersCompanion.insert(
          charId: '$id-character',
          name: 'Синтетический персонаж ${'длинное имя ' * 15}',
          variantName: const Value('Вариант'),
          hidden: Value(hidden),
        ),
      );
  final rows = List.generate(
    count,
    (i) => SyntheticConsentSelectionFixture.message(
      'game-$i',
      role: i.isEven ? 'user' : 'assistant',
      hidden: i == 1,
    ),
  );
  await db
      .into(db.chatSessions)
      .insert(
        ChatSessionsCompanion.insert(
          sessionId: id,
          characterId: '$id-character',
          sessionIndex: 2,
          messagesJson: jsonEncode(rows),
        ),
      );
}

void main() {
  setUpAll(initializeNativeWidgetLocalization);
  late NativeFixture f;
  setUp(() async {
    f = NativeFixture();
    await f.seed();
  });
  tearDown(() => f.close());

  for (final width in [236.0, 360.0]) {
    testWidgets(
      'actual privacy group fits RU at $width with one opt-in switch',
      (tester) async {
        await tester.binding.setSurfaceSize(Size(width, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await _initializeGlobal(tester, f);
        await _pump(tester, f, panel: true);
        await _show(tester, _access);
        expect(find.text('Данные и приватность'), findsOneWidget);
        expect(_switch(tester).value, false);
        expect(
          find.descendant(
            of: find.byType(SupportPrivacyGroup),
            matching: find.byType(GlazeSwitch),
          ),
          findsOneWidget,
        );
        expect((await _policy(tester, f)).grants, isEmpty);
        expect(tester.takeException(), isNull);
        _expectNoSourceReads(f);
      },
    );
  }

  testWidgets('English legacy picker still uses translated metadata labels', (
    tester,
  ) async {
    await _pump(tester, f, language: 'en', legacyHistory: true);
    await _openLegacyHistory(tester, f, SupportConsentSelectionSource.support);
    await _show(tester, 'support_privacy_message_synthetic-message');
    expect(find.text('Message 1 · user'), findsOneWidget);
    await _backLegacyHistory(tester);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'opening and declining global consent never writes or reads source data',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _initializeGlobal(tester, f);
      await _pump(tester, f);
      final before = await _native(tester, f.database.preserved);
      await _tap(tester, _access);
      expect(find.byType(SupportApplicationDataConsentSheet), findsOneWidget);
      expect(find.text('Synthetic selected connection'), findsNothing);
      expect(find.text('synthetic-model'), findsNothing);
      expect(find.textContaining('https://'), findsNothing);
      expect(find.textContaining(NativeFixture.canary), findsNothing);
      expect(
        find.textContaining(
          'Разработчику ничего автоматически не отправляется.',
        ),
        findsOneWidget,
      );
      _expectNoSourceReads(f);
      await _tap(tester, _decline);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(_switch(tester).value, false);
      expect(await _native(tester, f.database.preserved), before);
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'global consent changes read permission alone, preserving report and change rights',
    (tester) async {
      await _initializeGlobal(tester, f);
      const independent = {
        SupportPermission.reportSupportHistory,
        SupportPermission.confirmedSettingsChanges,
      };
      for (final right in independent) {
        final policy = await _native(
          tester,
          () => f.database.b.setGrantFromNative(
            NativeFixture.id,
            right,
            true,
            isCurrent: () => true,
          ),
        );
        expect(policy, isNotNull);
      }
      await _native(tester, () => f.runtime.refresh());
      await _pump(tester, f);
      final before = await _policy(tester, f);
      final preserved = await _nonPolicyData(tester, f);
      await _tap(tester, _access);
      await _tap(tester, _accept);
      expect(_switch(tester).value, true);
      final granted = await _policy(tester, f);
      expect(granted.grants, {...independent, _read});
      expect(granted.scope!.sameAs(before.scope), true);
      expect(granted.recipient!.sameAs(before.recipient), true);
      await _tap(tester, _access);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(_switch(tester).value, false);
      expect((await _policy(tester, f)).grants, independent);
      expect(await _nonPolicyData(tester, f), preserved);
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'global consent has no separate loader controls or recipient and history pickers',
    (tester) async {
      await _initializeGlobal(tester, f);
      await _pump(tester, f);
      await _tap(tester, _access);
      await _tap(tester, _accept);
      for (final right in SupportPermission.values) {
        expect(
          find.byKey(ValueKey('support_privacy_${right.name}')),
          findsNothing,
        );
      }
      expect(find.byType(SupportHistorySelectionSheet), findsNothing);
      expect(
        find.byKey(const ValueKey('support_privacy_recipient')),
        findsNothing,
      );
      expect((await _policy(tester, f)).grants, {_read});
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'legacy exact-message compatibility preserves native order and omits hidden body data',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await _native(tester, () async {
        await _game(f);
        await _game(f, id: 'hidden-session', hidden: true);
      });
      await _pump(tester, f, legacyHistory: true);
      final before = await _native(tester, f.database.preserved);
      await _openLegacyHistory(
        tester,
        f,
        SupportConsentSelectionSource.roleplay,
      );
      expect(
        find.byKey(const ValueKey('support_privacy_session_hidden-session')),
        findsNothing,
      );
      await _tap(tester, 'support_privacy_session_game-session');
      _legacyHistoryBack(tester);
      expect(tester.getSize(find.byType(SheetView)).height.isFinite, true);
      expect(
        find.textContaining('пропущено скрытых/недоступных: 1'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('support_privacy_message_game-1')),
        findsNothing,
      );
      await _show(tester, 'support_privacy_message_game-0');
      expect(find.text('Сообщение 1 · пользователь'), findsOneWidget);
      await _show(tester, 'support_privacy_message_game-2');
      expect(find.text('Сообщение 3 · пользователь'), findsOneWidget);
      for (final canary in [
        SyntheticConsentSelectionFixture.bodyCanary,
        SyntheticConsentSelectionFixture.cardCanary,
        SyntheticConsentSelectionFixture.reasoningCanary,
      ]) {
        expect(find.textContaining(canary), findsNothing);
      }
      await _tap(tester, 'support_privacy_message_game-3');
      await _tap(tester, 'support_privacy_message_game-0');
      await _saveLegacyHistory(tester);
      final p = await _policy(tester, f);
      expect(p.scope!.gameSessionId, 'game-session');
      expect(p.scope!.gameHistory!.messageIds, ['game-0', 'game-3']);
      expect(p.scope!.gameHistoryExtent, SupportHistoryExtent.selectedMessages);
      expect(p.grants, isEmpty);
      expect(f.runtime.recipientConfirmed, false);
      expect(await _native(tester, f.database.preserved), before);
      expect(f.selectedLoads, 0);
    },
  );

  testWidgets(
    'legacy exact-message pagination replaces checks, never silently unions pages',
    (tester) async {
      await _native(tester, () => _game(f, count: 103));
      await _pump(tester, f, legacyHistory: true);
      await _openLegacyHistory(
        tester,
        f,
        SupportConsentSelectionSource.roleplay,
      );
      await _tap(tester, 'support_privacy_session_game-session');
      await _tap(tester, 'support_privacy_message_game-0');
      await _tap(tester, 'support_privacy_next_messages');
      expect(
        find.textContaining('отметки предыдущей страницы сняты'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('support_privacy_message_game-0')),
        findsNothing,
      );
      await _tap(tester, 'support_privacy_message_game-102');
      await _saveLegacyHistory(tester);
      final p = await _policy(tester, f);
      expect(p.scope!.gameHistory!.messageIds, ['game-102']);
      expect(p.scope!.gameHistoryExtent, SupportHistoryExtent.selectedMessages);
      expect(p.grants, isEmpty);
      expect(f.runtime.recipientConfirmed, false);
      expect(f.selectedLoads, 0);
      expect(f.api.bulkReads, 0);
    },
  );

  testWidgets(
    'legacy exact-message cancel/back grants nothing and empty selection clears only that source',
    (tester) async {
      await _native(tester, () => _game(f));
      await _pump(tester, f, legacyHistory: true);
      final before = await _policy(tester, f);
      await _openLegacyHistory(
        tester,
        f,
        SupportConsentSelectionSource.roleplay,
      );
      await _tap(tester, 'support_privacy_session_game-session');
      await _tap(tester, 'support_privacy_message_game-0');
      await _backLegacyHistory(tester);
      expect(
        find.byKey(const ValueKey('support_privacy_session_game-session')),
        findsOneWidget,
      );
      await _backLegacyHistory(tester);
      final driver = tester.state<SupportLegacyHistoryWidgetDriverState>(
        find.byType(SupportLegacyHistoryWidgetDriver),
      );
      expect(await _native(tester, () => driver.completion!), isNull);
      expect(driver.selectionCalls, 0);
      var p = await _policy(tester, f);
      expect(p.scope!.sameAs(before.scope), true);
      await _openLegacyHistory(
        tester,
        f,
        SupportConsentSelectionSource.support,
      );
      await _show(tester, 'support_privacy_message_synthetic-message');
      final message = find.byKey(
        const ValueKey('support_privacy_message_synthetic-message'),
      );
      final historyScroll = find.descendant(
        of: find.byKey(const ValueKey('support_history_selection_scroll')),
        matching: find.byType(Scrollable),
      );
      expect(historyScroll, findsOneWidget);
      expect(ModalRoute.of(tester.element(message))!.isCurrent, true);
      expect(message.hitTestable(), findsOneWidget);
      final viewport = tester.getRect(historyScroll);
      final row = tester.getRect(message);
      expect(row.top, greaterThanOrEqualTo(viewport.top));
      expect(row.bottom, lessThanOrEqualTo(viewport.bottom));
      expect(
        find.byKey(const ValueKey('support_privacy_message_synthetic-message')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<MenuSwitchItem>(
              find.byKey(
                const ValueKey('support_privacy_message_synthetic-message'),
              ),
            )
            .value,
        false,
      );
      await _saveLegacyHistory(tester);
      p = await _policy(tester, f);
      expect(p.scope!.supportHistory, isNull);
      expect(p.scope!.safeCategories, {SupportSafeCategory.connections});
      expect(p.grants, isEmpty);
      expect(f.runtime.recipientConfirmed, false);
    },
  );

  for (final change in [
    'session ABA',
    'settings ABA',
    'scope',
    'cancel',
    'lifetime',
  ]) {
    testWidgets('global consent rejects stale $change confirmation', (
      tester,
    ) async {
      await _initializeGlobal(tester, f);
      await _pump(tester, f);
      await _tap(tester, _access);
      expect(find.byType(SupportApplicationDataConsentSheet), findsOneWidget);
      switch (change) {
        case 'session ABA':
          f.runtime.selectSession('other');
          f.runtime.selectSession(NativeFixture.id);
        case 'settings ABA':
          final settle = f.runtime.beginSettingsChange();
          settle();
        case 'scope':
          final changed = await _native(tester, () async {
            final review = await f.controller.prepareReview(
              resolveRecipient: false,
            );
            return f.controller.selectConnections(review!, false);
          });
          expect(changed, true);
        case 'cancel':
          f.controller.cancelReview();
        case 'lifetime':
          f.runtime.selectSession(NativeFixture.id, force: true);
      }
      await tester.pumpAndSettle();
      await _show(tester, _accept);
      final button = tester.widget<GlazeActionButton>(
        find.byKey(const ValueKey(_accept)),
      );
      expect(button.onTap, isNull);
      await _tap(tester, _decline);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect((await _policy(tester, f)).grants, isEmpty);
      _expectNoSourceReads(f);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'legacy exact-message preparation after disposal cannot publish or write',
    (tester) async {
      final delayed = Completer<SupportConsentMessagePage>();
      final entered = Completer<void>();
      f.messagesPort = (_, _, _) {
        if (!entered.isCompleted) entered.complete();
        return delayed.future;
      };
      await _pump(tester, f, legacyHistory: true);
      final row = await _native(tester, f.database.row);
      final before = await _native(tester, f.database.preserved);
      // pumpAndSettle cannot finish while the loader's progress indicator runs.
      _startLegacyHistory(tester, SupportConsentSelectionSource.support);
      await _native(tester, () => entered.future);
      expect(find.byType(SupportHistorySelectionSheet), findsOneWidget);
      expect(f.settingsReads, 0);
      expect(f.api.ids, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      delayed.complete(
        SupportConsentMessagePage(
          source: SupportConsentSelectionSource.support,
          sessionId: NativeFixture.id,
          items: [],
          status: SupportConsentSelectionStatus.available,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(f.runtime.recipientConfirmed, false);
      expect(await _native(tester, f.database.row), row);
      expect(await _native(tester, f.database.preserved), before);
      expect(f.selectedLoads, 0);
      expect(f.api.bulkReads, 0);
    },
  );

  testWidgets(
    'legacy exact-message choice initializes missing deny policy without granting rights',
    (tester) async {
      await _native(tester, () async {
        final row = await f.database.row();
        await (f.database.db.delete(
          f.database.db.supportContextBlocks,
        )..where((t) => t.id.equals(row!.id))).go();
        await f.runtime.refresh();
      });
      await _pump(tester, f, legacyHistory: true);
      expect(_switch(tester).value, false);
      expect(await _native(tester, f.database.row), isNull);
      final before = await _native(tester, f.database.preserved);
      await _openLegacyHistory(
        tester,
        f,
        SupportConsentSelectionSource.support,
      );
      expect(await _native(tester, f.database.row), isNull);
      await _tap(tester, 'support_privacy_message_synthetic-message');
      await _saveLegacyHistory(tester);
      final selected = await _policy(tester, f);
      expect(selected.scope!.supportHistory!.messageIds, ['synthetic-message']);
      expect(
        selected.scope!.supportHistoryExtent,
        SupportHistoryExtent.selectedMessages,
      );
      expect(selected.scope!.safeCategories, isEmpty);
      expect(selected.grants, isEmpty);
      expect(f.runtime.recipientConfirmed, false);
      expect(_switch(tester).value, false);
      expect(await _native(tester, f.database.preserved), before);
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'deleted current support session cannot use the surviving global profile',
    (tester) async {
      await _initializeGlobal(tester, f);
      final global = await _globalRow(tester, f);
      expect(global, isNotNull);
      await _native(
        tester,
        () => f.database.repoB.deleteSession(NativeFixture.id),
      );
      await _native(tester, () => f.runtime.refresh());
      await _pump(tester, f);
      expect(
        find.text('Новое согласие сейчас недоступно. Чтение не разрешено.'),
        findsOneWidget,
      );
      expect(find.text(_recovery), findsNothing);
      expect(find.byKey(const ValueKey(_access)).hitTestable(), findsNothing);
      expect(_switch(tester).value, false);
      expect(await _globalRow(tester, f), global);
      expect(
        f.runtime.snapshot.availability,
        SupportPermissionAvailability.unavailable,
      );
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'legacy exact-message locked metadata cannot mint a choice or clear another source',
    (tester) async {
      f.messagesPort = (source, id, offset) async => SupportConsentMessagePage(
        source: source,
        sessionId: id,
        items: [],
        status: SupportConsentSelectionStatus.parentLocked,
      );
      await _pump(tester, f, legacyHistory: true);
      final before = await _policy(tester, f);
      await _openLegacyHistory(
        tester,
        f,
        SupportConsentSelectionSource.support,
      );
      expect(
        find.textContaining('Метаданные недоступны или выбор устарел'),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('support_privacy_select_messages')),
        findsNothing,
      );
      await _backLegacyHistory(tester);
      final driver = tester.state<SupportLegacyHistoryWidgetDriverState>(
        find.byType(SupportLegacyHistoryWidgetDriver),
      );
      expect(await _native(tester, () => driver.completion!), isNull);
      expect(driver.selectionCalls, 0);
      expect((await _policy(tester, f)).scope!.sameAs(before.scope), true);
      expect(f.selectedLoads, 0);
    },
  );

  testWidgets(
    'pending ordinary settings change blocks new consent until it settles',
    (tester) async {
      await _initializeGlobal(tester, f);
      await _pump(tester, f);
      final before = await _native(tester, f.database.preserved);
      final settle = f.runtime.beginSettingsChange();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey(_access)).hitTestable(), findsNothing);
      expect(_switch(tester).value, false);
      settle();
      await tester.pumpAndSettle();
      await _tap(tester, _access);
      expect(find.byType(SupportApplicationDataConsentSheet), findsOneWidget);
      await _tap(tester, _decline);
      expect(await _native(tester, f.database.preserved), before);
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'corrupt permission recovery is explicit, cancel preserves history and policy',
    (tester) async {
      await _corruptGlobal(tester, f);
      await _pump(tester, f);
      final row = await _globalRow(tester, f);
      final history = await _nonPolicyData(tester, f);
      expect(find.byKey(const ValueKey(_access)).hitTestable(), findsNothing);
      await _recover(tester);
      await _tap(tester, 'support_privacy_review_cancel');
      expect(await _globalRow(tester, f), row);
      await _recover(tester);
      await _tap(tester, 'support_privacy_review_confirm');
      final policy = await _policy(tester, f);
      expect(policy.isGlobal, true);
      expect(policy.grants, isEmpty);
      expect(_switch(tester).value, false);
      expect(await _nonPolicyData(tester, f), history);
      _expectNoSourceReads(f);
    },
  );

  testWidgets('stale recovery cannot reset a substituted healthy policy', (
    tester,
  ) async {
    await _corruptGlobal(tester, f);
    await _pump(tester, f);
    await _recover(tester);
    await _native(
      tester,
      () => f.database.b.recoverToDenyFromNative(
        NativeFixture.id,
        confirmed: true,
        isCurrent: () => true,
      ),
    );
    final healthy = await _globalRow(tester, f);
    expect(healthy, isNotNull);
    await _tap(tester, 'support_privacy_review_confirm');
    expect(await _globalRow(tester, f), healthy);
    expect(
      find.textContaining('Не удалось сохранить разрешения'),
      findsOneWidget,
    );
    _expectNoSourceReads(f);
  });

  testWidgets('locked policy has no reset or enabled grant controls', (
    tester,
  ) async {
    await _initializeGlobal(tester, f);
    // Unreadable global policy ciphertext with a still-readable conversation.
    await _native(tester, () async {
      final db = f.database.db;
      await (db.update(
        db.supportContextBlocks,
      )..where((t) => t.id.equals(SupportPermissionCodec.globalId))).write(
        const SupportContextBlocksCompanion(
          protectedFactsCiphertext: Value('synthetic-locked'),
        ),
      );
      await f.runtime.refresh();
    });
    await _pump(tester, f);
    expect(
      f.runtime.snapshot.availability,
      SupportPermissionAvailability.locked,
    );
    expect(find.text(_recovery), findsNothing);
    expect(find.byKey(const ValueKey(_access)).hitTestable(), findsNothing);
    _expectNoSourceReads(f);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'native write failure stays safe, controls recover, no exception text is displayed',
    (tester) async {
      await _initializeGlobal(tester, f);
      await _pump(tester, f);
      f.database.primitive.afterEncrypt = (_) async =>
          throw StateError(NativeFixture.canary);
      await _tap(tester, _access);
      await _tap(tester, _accept);
      expect(
        find.textContaining('Не удалось сохранить разрешения'),
        findsOneWidget,
      );
      expect(find.textContaining(NativeFixture.canary), findsNothing);
      expect(_switch(tester).value, false);
      expect((await _policy(tester, f)).grants, isEmpty);
      f.database.primitive.afterEncrypt = null;
      await _tap(tester, _access);
      await _tap(tester, _accept);
      expect(_switch(tester).value, true);
      expect((await _policy(tester, f)).grants, {_read});
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'global consent never publishes a legacy transient inspection or saves it to chat',
    (tester) async {
      await _initializeGlobal(tester, f);
      final policy = await _native(
        tester,
        () => f.database.b.setGrantFromNative(
          NativeFixture.id,
          SupportPermission.readSafeSettings,
          true,
          isCurrent: () => true,
        ),
      );
      expect(policy, isNotNull);
      final inspected = await _native(
        tester,
        () => f.runtime.inspectSelectedConnection(NativeFixture.id, () => true),
      );
      expect(inspected, true);
      final before = await _nonPolicyData(tester, f);
      final reads = f.settingsReads;
      final ids = [...f.api.ids];
      await _pump(tester, f);
      expect(f.inspection, isNotNull);
      expect(find.text('Synthetic selected connection'), findsNothing);
      expect(find.textContaining(NativeFixture.canary), findsNothing);
      await _tap(tester, _access);
      await _tap(tester, _accept);
      expect(f.inspection, isNull);
      expect((await _policy(tester, f)).grants, {_read});
      expect(await _nonPolicyData(tester, f), before);
      expect(f.settingsReads, reads);
      expect(f.api.ids, ids);
      expect(f.selectedLoads, 1);
      expect(f.api.bulkReads, 0);
    },
  );

  testWidgets(
    'another support session shares consent and revocation without auto-confirming a recipient',
    (tester) async {
      await _initializeGlobal(tester, f);
      await _native(
        tester,
        () => f.database.repoB.createSession(
          const SupportSession(
            id: 'other',
            title: 'Other',
            createdAt: 1,
            updatedAt: 1,
          ),
        ),
      );
      await _pump(tester, f);
      await _tap(tester, _access);
      await _tap(tester, _accept);
      f.runtime.selectSession('other');
      await _native(tester, () => f.runtime.refresh());
      await tester.pumpAndSettle();
      expect(_switch(tester).value, true);
      expect(f.runtime.snapshot.preferences!.allows(_read), true);
      expect(f.runtime.snapshot.preferences!.scope!.supportHistory, isNull);
      await _tap(tester, _access);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      f.runtime.selectSession(NativeFixture.id);
      await _native(tester, () => f.runtime.refresh());
      await tester.pumpAndSettle();
      expect(_switch(tester).value, false);
      expect((await _policy(tester, f)).allows(_read), false);
      _expectNoSourceReads(f);
    },
  );

  testWidgets(
    'registry begin/settle blocks new consent and preserves existing global consent',
    (tester) async {
      await _initializeGlobal(tester, f);
      final stop = f.revisions.subscribe(f.runtime.invalidateConfiguration);
      addTearDown(stop);
      await _pump(tester, f);
      var settle = f.revisions.beginMutation();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey(_access)).hitTestable(), findsNothing);
      settle();
      await tester.pumpAndSettle();
      await _tap(tester, _access);
      await _tap(tester, _accept);
      settle = f.revisions.beginMutation();
      await tester.pumpAndSettle();
      expect(_switch(tester).value, true);
      settle();
      await tester.pumpWidget(const SizedBox.shrink());
      await _pump(tester, f);
      expect(_switch(tester).value, true);
      expect((await _policy(tester, f)).grants, {_read});
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      _expectNoSourceReads(f);
    },
  );
}
