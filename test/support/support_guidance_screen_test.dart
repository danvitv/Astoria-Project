import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/models/support_models.dart' as db;
import 'package:glaze_flutter/features/support_assistant/services/support_card_codec.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_workspace_provider.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_card_view.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_composer_bar.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_guidance_sheet.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_message_list.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_session_scope_sheet.dart';
import 'package:glaze_flutter/shared/widgets/glaze_switch.dart';

import 'support_guidance_screen_fixture.dart';

void main() {
  for (final request in ['анализ ролевой истории', 'репорт истории Астории']) {
    guidanceScreenTest(
      'main send without a model proposes only connection and provider setup: $request',
      (tester, f) async {
        expect(f.state.settings.hasConfiguredModel, isFalse);
        await f.turns.real(
          tester,
          () => tester.enterText(find.byType(TextField), request),
        );
        await tester.pump();
        await f.tapKey(tester, 'support_composer_send_btn');
        await f.turns.until(
          tester,
          () => find
              .byKey(const ValueKey('support_contextual_guidance'))
              .evaluate()
              .isNotEmpty,
          label: 'original main-send guidance publication',
        );
        final cards = tester
            .widgetList<SupportCardView>(find.byType(SupportCardView))
            .map((view) => view.card)
            .whereType<SupportGuidanceCard>();
        expect(cards.map((card) => card.target), [
          SupportGuidanceTarget.connection,
          SupportGuidanceTarget.providerSetup,
        ]);
        expect(
          tester
              .widget<SupportComposerBar>(find.byType(SupportComposerBar))
              .controller
              .text,
          request,
        );
        expect(f.state.activeMessages, isEmpty);
        expect(f.sql.writes, 0);
        expect(
          f.sql.reads,
          isEmpty,
          reason: 'A proposal does not enumerate sessions or inspect an API.',
        );
        expect(f.crypto, isEmpty);
        expect(await f.messageCount(tester), 0);
        final policy = await f.saved(tester);
        expect(policy.grants, isEmpty);
        expect(policy.scope, isNull);
        expect(policy.recipient, isNull);
        f.noReadersOrWire();
      },
    );
  }

  guidanceScreenTest(
    'restored finite card opens current privacy UI without choosing a source or granting access',
    (tester, f) async {
      for (final value in [
        (
          'restored-valid',
          const SupportCardCodec().encode(const [
            SupportGuidanceCard(target: SupportGuidanceTarget.gameSession),
          ]),
        ),
        (
          'restored-unknown',
          '{"version":1,"cards":[{"type":"guidance","target":"executeAll"}]}',
        ),
        (
          'restored-foreign',
          '{"version":1,"cards":[{"type":"guidance","target":"readGameData",'
              '"session":"guidance-own-other","grant":true}]}',
        ),
      ]) {
        await f.action(
          tester,
          () => f.repo.putMessage(
            db.SupportMessage(
              id: value.$1,
              sessionId: GuidanceScreenFixture.session,
              role: 'assistant',
              body: 'Synthetic passive restored row',
              cardsJson: value.$2,
              createdAt: 3,
            ),
          ),
        );
      }
      await f.action(tester, f.workspace.refresh);
      await tester.pump();
      expect(f.state.activeMessages, hasLength(3));
      expect(
        f.state.activeMessages
            .expand((message) => message.cards)
            .map((card) => (card as SupportGuidanceCard).target),
        [SupportGuidanceTarget.gameSession],
      );
      f.observe();
      final target = find.byKey(const ValueKey('support_guidance_gameSession'));
      // The welcome notice is tall; reveal the actual restored row in its own feed.
      await tester.scrollUntilVisible(
        target,
        250,
        scrollable: find
            .descendant(
              of: find.byType(SupportMessageList),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await f.tap(tester, target);
      final sheet = find.byType(SupportGuidanceSheet);
      expect(
        tester.widget<SupportGuidanceSheet>(sheet).target,
        SupportGuidanceTarget.gameSession,
      );
      final privacySwitch = find.descendant(
        of: find.byKey(const ValueKey('support_application_data_switch')),
        matching: find.byType(GlazeSwitch),
      );
      expect(tester.widget<GlazeSwitch>(privacySwitch).value, isFalse);
      expect(find.byType(SupportSessionScopeSheet), findsNothing);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(f.sql.writes, 0);
      expect(f.sql.reads, isEmpty);
      expect(f.crypto, isEmpty);
      expect(
        find.byKey(const ValueKey('support_guidance_executeAll')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('support_guidance_readGameData')),
        findsNothing,
      );
      f.noRecipientResolver();
      await f.closeTop(tester);
      for (final id in [
        GuidanceScreenFixture.session,
        GuidanceScreenFixture.other,
      ]) {
        final policy = await f.saved(tester, id);
        expect(policy.scope, isNull);
        expect(policy.grants, isEmpty);
        expect(policy.recipient, isNull);
      }
      expect(await f.messageCount(tester), 3);
    },
  );
}
