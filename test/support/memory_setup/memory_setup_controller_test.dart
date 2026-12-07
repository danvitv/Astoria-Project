import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_memory_setup_controller.dart';

import 'memory_setup_native_fixture.dart';

void main() {
  memorySetupTest(
    'original controller questions prepare exact session review; confirmation and fresh Undo own only that store',
    (tester, f) async {
      final c = SupportMemorySetupController(f.service);
      final books = f.domain.screen.core.container.read(memoryBookRepoProvider);
      final beforeMemory = f.prefs.getString('memorySettings');
      final beforePipeline = f.prefs.getString('pipelineSettings');
      try {
        expect(c.service.current, true);
        await f.runNative(tester, () async {
          await c.selectTarget(
            f.service.targets.singleWhere(
              (t) => t.sessionId == DomainLoopFixture.session,
            ),
          );
        });
        expect(c.selected, true);
        expect(c.busy, false);
        expect(c.service.current, true);
        final initial = await f.runNative(
          tester,
          () => books.getBySessionId(DomainLoopFixture.session),
        );
        expect(initial, isNull);

        for (var question = 0; question < 5; question++) {
          expect(c.question, question);
          expect(c.finished, false);
          c.next();
        }
        expect(c.finished, true);
        c.back();
        expect(c.question, 4);
        expect(c.finished, false);
        c.next();
        expect(c.finished, true);

        await f.runNative(tester, () async {
          await c.prepare(MemorySetupScope.session);
          final reviewed = c.review;
          expectSync(reviewed, isNotNull);
          expectSync(reviewed!.current, true);
          expectSync(reviewed.scope, MemorySetupScope.session);
          expectSync(jsonEncode(reviewed.after), contains('creationSettings'));
          expectSync(
            jsonEncode([reviewed.before, reviewed.after]),
            isNot(contains(f.secret)),
          );
          expectSync(await books.getBySessionId(DomainLoopFixture.session), isNull);
          expectSync(c.receipts, isEmpty);

          await c.confirm(reviewed);
          expectSync(c.review, isNull);
          expectSync(c.busy, false);
          expectSync(c.status, startsWith('Этот план сохранён.'));
          final book = await books.getBySessionId(DomainLoopFixture.session);
          expectSync(book, isNotNull);
          expectSync(book!.settings.memoryMode, 'balanced');
          expectSync(book.settings.maxInjectedTokens, 2048);
          expectSync(c.receipts.keys, [MemorySetupScope.session]);
          expectSync(f.prefs.getString('memorySettings'), beforeMemory);
          expectSync(f.prefs.getString('pipelineSettings'), beforePipeline);

          // A consumed review cannot replace the fresh native Undo gesture.
          await c.confirm(reviewed);
          expectSync(await books.getBySessionId(DomainLoopFixture.session), book);
          await c.checkReadiness();
          expectSync(c.readiness, isNotNull);
          expectSync(
            c.readiness!.steps,
            contains(
              'Утверждение: 0 ожидают явного Approve. Генерация не активирует запись.',
            ),
          );
          await c.prepareUndo(MemorySetupScope.session);
          final undo = c.review;
          expectSync(undo, isNotNull);
          expectSync(undo!.isUndo, true);
          expectSync(undo.current, true);
          // Preparing Undo alone never removes the created book.
          expectSync(await books.getBySessionId(DomainLoopFixture.session), book);
          await c.confirm(undo);
        });
        expect(c.status, 'Изменения этого плана отменены.');
        expect(c.receipts, isEmpty);
        final restored = await f.runNative(
          tester,
          () => books.getBySessionId(DomainLoopFixture.session),
        );
        expect(restored, isNull);
        expect(f.prefs.getString('memorySettings'), beforeMemory);
        expect(f.prefs.getString('pipelineSettings'), beforePipeline);
      } finally {
        c.dispose();
      }
    },
    selectTarget: false,
  );
}
