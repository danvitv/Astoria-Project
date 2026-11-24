import 'dart:convert';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/models/session_repair.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';

import 'session_repair_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  repairTest('paused migration preserves repair snapshot and currentness', (
    f,
  ) async {
    final messages = [
      for (var i = 0; i < 67; i++)
        ChatMessage(id: 'message-$i', role: 'user', content: 'Message $i'),
    ];
    await f.db.customStatement(
      'UPDATE chat_sessions SET messages_json=? WHERE session_id=?',
      [
        jsonEncode(messages.map((m) => m.toJson()).toList()),
        RepairFixture.session,
      ],
    );
    final before = await f.inspect();
    expect(before.complete, isTrue);
    final plan = (await f.correction())!;
    var paused = false;
    final migration = ChatMessageMigrationRepo(f.db);
    await migration.migrate(
      RepairFixture.session,
      freeBytes: () async => 1 << 30,
      shouldPause: () => paused,
      onProgress: (copied, _) => paused = copied > 0,
    );
    expect(
      await migration.status(RepairFixture.session),
      ChatMessageMigrationStatus.paused,
    );
    final staged = await f.db.select(f.db.chatMessageRows).get();
    expect(staged, hasLength(32));
    expect(await f.db.select(f.db.chatMessageStorageRows).get(), isEmpty);
    // Target identities include the complete snapshot stamp, not just issues.
    expect((await f.inspect()).toMetadata(), before.toMetadata());
    expect((await f.correction())!.previewIdentity, plan.previewIdentity);
    expect(
      await f.repo.readNativePreview(
        plan: plan,
        hasExactBodySourceLease: f.isCurrent,
      ),
      isNotNull,
    );
    final receipt = (await f.apply(plan))!;
    expect(receipt.outcome, SessionRepairOutcome.applied);
    expect(await f.db.select(f.db.chatMessageRows).get(), staged);
    expect((await f.undo(receipt))!.outcome, SessionRepairOutcome.undone);
    expect(await f.db.select(f.db.chatMessageRows).get(), staged);
  });

  for (final rowBacked in [false, true]) {
    for (final budget in ['row count', 'row bytes', 'image bytes']) {
      repairTest(
        '${rowBacked ? 'row-backed' : 'legacy'} repair ignores inactive $budget',
        (f) async {
          if (rowBacked) await seedActive(f);
          final before = await f.inspect();
          expect(before.complete, isTrue);
          final plan = (await f.correction())!;
          final count = budget == 'row count'
              ? 4097
              : budget == 'image bytes'
              ? 12
              : 1;
          final payload = budget == 'row bytes'
              ? 'x' * 65537
              : budget == 'image bytes'
              ? 'x' * 50000
              : '{}';
          await f.db.batch(
            (batch) => batch.insertAll(f.db.chatMessageRows, [
              for (var i = 0; i < count; i++)
                ChatMessageRowsCompanion.insert(
                  sessionId: RepairFixture.session,
                  storageGeneration: 1,
                  positionKey: i + 1,
                  messageId: 'staged-$i',
                  role: 'user',
                  messageJson: payload,
                ),
            ]),
          );
          expect((await f.inspect()).toMetadata(), before.toMetadata());
          expect((await f.correction())!.previewIdentity, plan.previewIdentity);
          final receipt = (await f.apply(plan))!;
          expect(receipt.outcome, SessionRepairOutcome.applied);
          expect((await f.undo(receipt))!.outcome, SessionRepairOutcome.undone);
        },
      );
    }
  }

  for (final change in ['active message', 'storage head', 'legacy message']) {
    repairTest('$change still invalidates a repair snapshot', (f) async {
      if (change != 'legacy message') await seedActive(f);
      final plan = (await f.correction())!;
      if (change == 'active message') {
        await f.db.customStatement(
          'UPDATE chat_message_rows SET updated_at=99 '
          'WHERE session_id=? AND storage_generation=2',
          [RepairFixture.session],
        );
      } else if (change == 'storage head') {
        await f.db.customStatement(
          'UPDATE chat_message_storage_rows SET revision=revision+1 '
          'WHERE session_id=?',
          [RepairFixture.session],
        );
      } else {
        await f.db.customStatement(
          'UPDATE chat_sessions SET messages_json=? WHERE session_id=?',
          ['[{}]', RepairFixture.session],
        );
      }
      final before = await f.base.snapshot();
      expect(await f.apply(plan), isNull);
      expect(await f.base.snapshot(), before);
    });
  }
}

Future<void> seedActive(RepairFixture f) async {
  const message = ChatMessage(id: 'active', role: 'user', content: 'Canonical');
  await f.db
      .into(f.db.chatMessageRows)
      .insert(
        ChatMessageRowsCompanion.insert(
          sessionId: RepairFixture.session,
          storageGeneration: 2,
          positionKey: 1,
          messageId: message.id,
          role: message.role,
          messageJson: jsonEncode(message.toJson()),
        ),
      );
  await f.db
      .into(f.db.chatMessageStorageRows)
      .insert(
        ChatMessageStorageRowsCompanion.insert(
          sessionId: RepairFixture.session,
          activeGeneration: const Value(2),
          messageCount: const Value(1),
        ),
      );
}
