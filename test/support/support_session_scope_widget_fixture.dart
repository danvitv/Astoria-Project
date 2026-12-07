import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/models/support_consent_selection.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_native_consent_controller.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_native_provider.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_session_scope_sheet.dart';

import 'support_guidance_screen_fixture.dart';

/// Test-only caller for the scoped review. Guidance cards now open the unified
/// privacy panel instead of mounting this sheet.
Future<GuidanceJob<bool?>> openRoleplayScopeSheet(
  WidgetTester tester,
  GuidanceScreenFixture fixture,
) async {
  final context = tester.element(find.byType(GuidanceCardHost));
  final controller = fixture.controller;
  final runtime = controller.runtime;
  final session = runtime.sessionId;
  final lifetime = runtime.lifetime;
  final review = await fixture.action(
    tester,
    () => controller.prepareReview(resolveRecipient: false),
  );
  expect(review, isNotNull);
  final repo = fixture.container.read(supportConsentSelectionRepoProvider);
  final owner = runtime.writeOwner;
  final configuration = runtime.configurationRevision();
  bool current() =>
      context.mounted &&
      identical(fixture.controller, controller) &&
      runtime.alive &&
      runtime.sessionId == session &&
      runtime.lifetime == lifetime &&
      runtime.writeOwner == owner &&
      runtime.pending == 0 &&
      runtime.settingsPending == 0 &&
      runtime.configurationRevision() == configuration &&
      runtime.configurationStable();

  expect(current(), isTrue);
  final job = await fixture.turns.issue<bool?>(tester, () async {
    final choice = await showModalBottomSheet<SupportNativeSessionChoice>(
      context: context,
      useRootNavigator: true,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => SupportSessionScopeSheet(
        controller: controller,
        review: review!,
        repo: repo,
        source: SupportConsentSelectionSource.roleplay,
        isCurrent: current,
      ),
    );
    if (choice == null) return null;
    if (!current()) return false;
    return controller.selectSessionHistory(choice);
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  expect(find.byType(SupportSessionScopeSheet), findsOneWidget);
  return job;
}
