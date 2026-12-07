import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/credentials/secret_redactor.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/models/support_models.dart' as db;
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_scope.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_recipient_resolution.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_native_consent_controller.dart';
import 'package:glaze_flutter/features/support_assistant/services/support_workspace_send_service.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_workspace_provider.dart';
import 'helpers/support_native_fixture.dart';
import 'helpers/workspace_test_harness.dart';

const _diagnosticTopic = 'connection_diagnostics';
const _selectedLabel = 'Synthetic selected connection';

void _expectPublicDiagnostic(SupportMessageItem message) {
  expect(message.role, SupportMessageRole.assistant);
  expect(message.runId, isNull); // A topic click has no originating user turn.
  final card = message.cards.whereType<DiagnosticCheckCard>().single;
  expect(card.checkId, 'selected-connection-metadata');
  expect(card.findings, isEmpty);
  expect(card.status, SupportCheckStatus.missingEvidence);
  expect(message.body, isNot(contains(_selectedLabel)));
  expect(message.body, isNot(contains('Показаны только метаданные')));
}

// Fail promptly if a route stops reaching the intended checkpoint.
Future<void> _reachGate(WorkspaceGate gate, Future<bool> operation) =>
    Future.any<void>([
      gate.entered.future,
      operation.then<void>((accepted) {
        if (!gate.entered.isCompleted) {
          fail('Operation finished ($accepted) before reaching the gate');
        }
      }),
    ]);

void main() {
  late NativeFixture f;
  late WorkspaceHarness h;
  setUp(() async {
    f = NativeFixture();
    await f.seed();
    final store = ControlledWorkspaceStore(f.database.repoB);
    store.sessions.clear();
    store.messages.clear();
    store.availability.clear();
    store.addSession(NativeFixture.id);
    store.addSession('b');
    h = WorkspaceHarness(
      store: store,
      native: f.runtime,
      database: f.database.db,
      repository: f.database.repoB,
    );
    await h.settle();
  });
  tearDown(() async {
    await h.close();
    await f.close();
  });
  Future<void> grant() => f.database.b.setGrantFromNative(
    NativeFixture.id,
    SupportPermission.readSafeSettings,
    true,
    isCurrent: () => true,
  );
  Future<bool> diagnose() => h.notifier.triggerQuickAction(_diagnosticTopic);
  Future<void> revoke() async {
    final review = (await f.controller.prepareReview(resolveRecipient: false))!;
    expect(
      await f.controller.setGrant(
        review,
        SupportPermission.readSafeSettings,
        false,
      ),
      isTrue,
    );
  }

  void expectNoMetadataReads() {
    expect(f.selectedLoads, 0);
    expect(f.settingsReads, 0);
    expect(f.api.ids, isEmpty);
    expect(f.api.bulkReads, 0);
    expect(f.inspection, isNull);
  }

  for (final denial in ['missing', 'grant', 'category', 'corrupt', 'locked']) {
    test(
      'actual diagnostic topic $denial denies BEFORE metadata even with model/report/history grants',
      () async {
        await f.database.b.setGrantFromNative(
          NativeFixture.id,
          SupportPermission.modelSafeSettingsDiagnostics,
          true,
          isCurrent: () => true,
        );
        await f.database.b.setGrantFromNative(
          NativeFixture.id,
          SupportPermission.modelSupportHistory,
          true,
          isCurrent: () => true,
        );
        await f.database.b.setGrantFromNative(
          NativeFixture.id,
          SupportPermission.reportSupportHistory,
          true,
          isCurrent: () => true,
        );
        switch (denial) {
          case 'missing':
            await (f.database.db.delete(f.database.db.supportContextBlocks)
                  ..where(
                    (t) => t.id.equals(
                      'workspace-permissions-v1:${NativeFixture.id}',
                    ),
                  ))
                .go();
          case 'grant':
            break;
          case 'category':
            await f.database.b.selectScopeFromNative(
              NativeFixture.id,
              SupportPermissionScope(
                selectionRevision: 3,
                safeCategories: [SupportSafeCategory.theme],
              ),
              isCurrent: () => true,
            );
            await grant();
          case 'corrupt':
            await f.database.corrupt();
          case 'locked':
            await (f.database.db.update(f.database.db.supportContextBlocks)
                  ..where(
                    (t) => t.id.equals(
                      'workspace-permissions-v1:${NativeFixture.id}',
                    ),
                  ))
                .write(
                  const SupportContextBlocksCompanion(
                    protectedFactsCiphertext: Value('synthetic-locked'),
                  ),
                );
        }
        expect(await diagnose(), isTrue);
        expectNoMetadataReads();
        _expectPublicDiagnostic(h.state.activeMessages.single);
      },
    );
  }

  test(
    'provider setup guidance makes no metadata reads even with a grant',
    () async {
      await grant();
      expect(await h.notifier.sendUserMessage('помоги настроить api'), isTrue);
      expectNoMetadataReads();
      expect(h.state.activeMessages.length, 2);
      expect(h.state.activeMessages.first.role, SupportMessageRole.user);
      final card = h.state.activeMessages.last.cards
          .whereType<SetupActionCard>()
          .single;
      expect(card.topicId, 'provider_setup');
      expect(card.credentialMetadata, isNull);
    },
  );

  test(
    'granted explicit diagnostic reads only the selected connection and keeps its DTO transient',
    () async {
      await grant();
      expect(await diagnose(), isTrue);
      expect(f.selectedLoads, 1);
      expect(f.api.ids, isNotEmpty);
      expect(f.api.ids.toSet(), {'synthetic-connection'});
      expect(f.api.bulkReads, 0);
      final inspected = f.inspection!;
      expect(inspected.connectionLabel, _selectedLabel);
      expect(inspected.configured, isTrue);
      expect(inspected.characterCount, NativeFixture.canary.runes.length);
      expect(inspected.toString(), 'SupportConnectionInspection');
      final reply = h.state.activeMessages.single;
      _expectPublicDiagnostic(reply);
      await revoke();
      expect(f.inspection, isNull);
      expect(h.state.activeMessages.single.id, reply.id);
    },
  );

  for (final change in [
    'revoke',
    'scope',
    'settings-failure',
    'configuration',
    'switch',
    'rebuild',
    'cancel',
  ]) {
    test(
      'explicit diagnostic $change during selected loader cannot publish transient result',
      () async {
        await grant();
        final gate = WorkspaceGate();
        f.beforeSelected = gate.wait;
        final send = diagnose();
        await _reachGate(gate, send);
        final abandonsReply = change == 'switch' || change == 'rebuild';
        try {
          expect(f.selectedLoads, 1);
          switch (change) {
            case 'revoke':
              await revoke();
            case 'scope':
              final r = (await f.controller.prepareReview(
                resolveRecipient: false,
              ))!;
              expect(await f.controller.selectConnections(r, false), isTrue);
            case 'settings-failure':
              h.store.failures.add('change-before');
              final settings = h.notifier.selectModel('changed-model');
              expect(f.runtime.settingsPending, 1);
              expect(f.runtime.recipientConfirmed, isFalse);
              gate.release.complete();
              expect(await settings, isFalse);
            case 'configuration':
              final settle = f.revisions.beginMutation();
              settle();
            case 'switch':
              h.notifier.selectSession('b');
            case 'rebuild':
              h.container.invalidate(supportWorkspaceProvider);
              await h.settle();
            case 'cancel':
              f.controller.cancelReview();
          }
        } finally {
          if (!gate.release.isCompleted) gate.release.complete();
        }
        expect(await send, !abandonsReply);
        await h.settle();
        expect(f.inspection, isNull);
        expect(f.settingsReads, 0);
        expect(f.api.ids, isEmpty);
        expect(f.api.bulkReads, 0);
        final rows = h.store.messages[NativeFixture.id]!;
        if (abandonsReply) {
          expect(rows, isEmpty);
        } else {
          _expectPublicDiagnostic(rows.single);
        }
      },
    );
  }

  test(
    'revocation before lease loader gives zero selected loader calls',
    () async {
      await grant();
      final gate = h.store.gates['settings'] = WorkspaceGate();
      final send = diagnose();
      await _reachGate(gate, send);
      try {
        await revoke();
      } finally {
        gate.release.complete();
      }
      expect(await send, isTrue);
      expectNoMetadataReads();
      _expectPublicDiagnostic(h.state.activeMessages.single);
    },
  );

  test(
    'recipient settings existence adapter refuses deleted locked and corrupt without history loading',
    () async {
      final target = await f.workspace.create(
        'Synthetic exact settings target',
      );
      expect(await f.workspace.readableSettingsFor(target), isNotNull);
      await f.database.repoB.deleteSession(target);
      expect(await f.workspace.readableSettingsFor(target), isNull);
      expect(await f.workspace.readableSettingsFor('missing-exact'), isNull);
      await f.database.repoB.putContextBlock(
        const db.SupportContextBlock(
          id: 'workspace-settings-v1:${NativeFixture.id}',
          sessionId: NativeFixture.id,
          startMessageId: '',
          endMessageId: '',
          summary: 'workspace-settings-v1',
          protectedFactsJson: 'synthetic-corrupt',
          createdAt: 1,
        ),
      );
      expect(await f.workspace.readableSettingsFor(NativeFixture.id), isNull);
      expect(
        (await f.database.repoB.getMessagesForSession(
          NativeFixture.id,
        )).single.body,
        contains('SYNTHETIC_PERMISSION_CANARY'),
      );
    },
  );

  test(
    'configuration pending and unavailable recipient never manufacture confirmation',
    () async {
      final settle = f.revisions.beginMutation();
      final r = (await f.controller.prepareReview())!;
      expect(r.view.recipient, isA<SupportRecipientUnavailable>());
      expect(await f.controller.confirmRecipient(r), isFalse);
      settle();
      expect(f.controller.view.needsRecipientConfirmation, isTrue);
    },
  );

  test(
    'real encrypted sender stores diagnostic guidance without inspected metadata',
    () async {
      await grant();
      final published = <SupportMessageItem>[];
      var acceptedUser = false, acceptedReply = false;
      await SupportWorkspaceSendService(
        store: f.workspace,
        isCurrent: () => true,
        publish: published.add,
        acceptUser: () => acceptedUser = true,
        acceptReply: () => acceptedReply = true,
        inspectConnection: f.runtime.inspectSelectedConnection,
      ).send(NativeFixture.id, topic: _diagnosticTopic);
      expect(acceptedUser, isFalse);
      expect(acceptedReply, isTrue);
      expect(f.inspection, isNotNull);
      _expectPublicDiagnostic(published.single);
      final durable = await f.database.repoB.getMessagesForSession(
        NativeFixture.id,
      );
      expect(durable.length, 2); // Seeded USER + standalone diagnostic reply.
      expect(durable.last.id, published.single.id);
      expect(durable.last.runId, isNull);
      expect(durable.last.body, isNot(contains(_selectedLabel)));
      expect(durable.last.cardsJson, isNot(contains(_selectedLabel)));
      expect(durable.last.cardsJson, isNot(contains(NativeFixture.canary)));
      expect(durable.last.cardsJson, isNot(contains('characterCount')));
    },
  );

  test(
    'revocation during reply append clears published transient result, durable guidance stays public',
    () async {
      await grant();
      final gate = h.store.gates['reply-before'] = WorkspaceGate();
      final send = diagnose();
      await _reachGate(gate, send);
      try {
        expect(f.inspection, isNotNull);
        await revoke();
        expect(f.inspection, isNull);
      } finally {
        gate.release.complete();
      }
      expect(await send, isTrue);
      _expectPublicDiagnostic(h.store.messages[NativeFixture.id]!.single);
      _expectPublicDiagnostic(h.state.activeMessages.single);
    },
  );

  test(
    'current redactor rotates while actual selected API read awaits',
    () async {
      await grant();
      var rotated = false;
      f.api.afterRead = () async {
        if (!rotated) {
          rotated = true;
          f.redactor = SecretRedactor(
            knownSecrets: [NativeFixture.canary, _selectedLabel],
          );
        }
      };
      expect(await diagnose(), isTrue);
      expect(f.inspection, isNotNull);
      expect(f.inspection!.connectionLabel, isNot(contains(_selectedLabel)));
      expect(f.selectedLoads, 1);
      expect(f.api.bulkReads, 0);
    },
  );

  test(
    'failed generation write and failed dependent-clear never restore old recipient authority',
    () async {
      expect(
        await f.controller.confirmRecipient(
          (await f.controller.prepareReview())!,
        ),
        isTrue,
      );
      final old = (await f.controller.prepareReview())!;
      await grant();
      final gate = h.store.gates['change-before'] = WorkspaceGate();
      h.store.failures.add('change-before');
      f.database.primitive.afterEncrypt = (aad) async {
        if (aad.contains('workspace-permissions-v1:')) {
          throw StateError('synthetic-clear-failure');
        }
      };
      final settings = h.notifier.selectModel('changed-model');
      expect(f.runtime.recipientConfirmed, isFalse);
      await _reachGate(gate, settings);
      expect(f.runtime.settingsPending, 1);
      expect(
        await f.runtime.inspectSelectedConnection(NativeFixture.id, () => true),
        isFalse,
      );
      expect(f.selectedLoads, 0);
      expect(await f.controller.confirmRecipient(old), isFalse);
      gate.release.complete();
      expect(await settings, isFalse);
      f.database.primitive.afterEncrypt = null;
      expect(f.runtime.settingsPending, 0);
      expect(f.controller.view.needsRecipientConfirmation, isTrue);
      expect(f.inspection, isNull);
      expect(h.state.error, isNot(contains('synthetic-clear-failure')));
    },
  );

  test(
    'revocation at exact settings-loader await prevents the next selected API metadata read',
    () async {
      await grant();
      final gate = WorkspaceGate();
      f.settingsPort = (id) async {
        final selected = await f.workspace.readableSettingsFor(id);
        if (f.settingsReads == 3) await gate.wait();
        return selected;
      };
      final send = diagnose();
      await _reachGate(gate, send);
      try {
        expect(f.selectedLoads, 1);
        // Only the resolver's read; the metadata row read is still ahead.
        expect(f.api.ids, ['synthetic-connection']);
        await revoke();
      } finally {
        gate.release.complete();
      }
      expect(await send, isTrue);
      expect(f.api.ids, ['synthetic-connection']);
      expect(f.settingsReads, 3);
      expect(f.api.bulkReads, 0);
      expect(f.inspection, isNull);
      _expectPublicDiagnostic(h.state.activeMessages.single);
    },
  );
}
