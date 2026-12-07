import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_application_data_consent.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_send_settings_snapshot.dart';
import 'package:glaze_flutter/features/support_assistant/widgets/support_session_scope_sheet.dart';

import 'support_guidance_screen_fixture.dart';

void main() {
  guidanceScreenTest(
    'diagnostics prompts passively; sending without a model shows a safe snapshot without reading or writing history',
    (tester, f) async {
      expect((await f.saved(tester)).scope, isNull);
      f.observe();
      await f.tapKey(tester, 'support_drawer_toggle');
      final diagnostics = find.byKey(
        const ValueKey('support_composer_diag_btn'),
      );
      await tester.ensureVisible(diagnostics);
      await tester.pump();
      expect(diagnostics.hitTestable(), findsOneWidget);
      await tester.tap(diagnostics);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final prompt = find.textContaining('Опиши проблему в сообщении');
      expect(prompt, findsOneWidget);
      expect(find.byType(SupportSendSettingsSnapshot), findsNothing);
      expect(find.byType(SupportSessionScopeSheet), findsNothing);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(f.sql.reads, isEmpty);
      expect(f.sql.writes, 0);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      await f.tapKey(tester, 'support_drawer_toggle');
      const request = 'Почему не завершается генерация?';
      final input = find.byType(TextField);
      await f.turns.real(tester, () => tester.enterText(input, request));
      await tester.pump();
      await f.tapKey(tester, 'support_composer_send_btn');
      final snapshot = tester.widget<SupportSendSettingsSnapshot>(
        find.byType(SupportSendSettingsSnapshot),
      );
      expect(snapshot.permissions?.scope?.gameSessionId, isNull);
      expect(
        snapshot.permissions?.allows(SupportPermission.readApplicationData),
        isFalse,
      );
      expect(snapshot.settings.maxTokens, f.state.settings.maxTokens);
      expect(snapshot.reason, 'Не выбраны подключение и модель.');
      expect(tester.widget<TextField>(input).controller!.text, request);
      expect(find.byType(SupportSessionScopeSheet), findsNothing);
      expect(find.byType(SupportApplicationDataConsentSheet), findsNothing);
      expect(f.sql.reads, isEmpty);
      expect(f.sql.writes, 0);
      expect(f.state.activeMessages, isEmpty);
      expect(f.crypto, isEmpty);
      f.noRecipientResolver();
      final saved = await f.saved(tester);
      expect(saved.scope, isNull);
      expect(saved.grants, isEmpty);
      expect(saved.recipient, isNull);
      expect(await f.messageCount(tester), 0);
    },
  );
}
