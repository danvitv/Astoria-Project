import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/state/session_mutation_gate.dart';
import 'package:glaze_flutter/features/chat/services/chat_open_migration.dart';

void main() {
  testWidgets(
    'only rendered chat starts; switching and leaving stop old work',
    (tester) async {
      final attempts = <String>[];
      final pauses = <bool Function()>[];
      final migration = Completer<void>();
      final gate = SessionMutationGate();
      addTearDown(gate.dispose);
      final session = ValueNotifier<String?>(null);
      addTearDown(session.dispose);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            sessionMutationGateProvider.overrideWithValue(gate),
            chatOpenMigrationRunnerProvider.overrideWithValue((id, pause) {
              expect(find.text('Open chat'), findsOneWidget);
              attempts.add(id);
              pauses.add(pause);
              return migration.future;
            }),
          ],
          child: MaterialApp(
            home: ValueListenableBuilder(
              valueListenable: session,
              builder: (_, id, _) => ChatOpenMigration(
                characterId: 'character',
                sessionId: id,
                child: const Scaffold(body: Text('Open chat')),
              ),
            ),
          ),
        ),
      );
      expect(attempts, isEmpty);
      session.value = 'first';
      await tester.pump();
      expect(attempts, ['first']);
      expect(pauses.first(), isFalse);
      await tester.pump();
      expect(attempts, ['first']);
      final selection = gate.trySelection('character')!;
      expect(pauses.first(), isTrue);
      selection.release();
      session.value = 'second';
      await tester.pump();
      expect(attempts, ['first', 'second']);
      expect(pauses.first(), isTrue);
      expect(pauses.last(), isFalse);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      expect(pauses.last(), isTrue);
      session.value = 'third';
      await tester.pump();
      expect(attempts, ['first', 'second']);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(attempts, ['first', 'second', 'third']);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(pauses.last(), isTrue);
      migration.complete();
    },
  );
}
