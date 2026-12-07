import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/models/support_models.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_model_provenance.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_model_provider.dart';

import 'helpers/support_model_provider_fixture.dart';
import 'support_session_model_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  sessionModelTest(
    'whole own owned EMPTY history enters actual ROOT; current input once; once wire',
    (f) async {
      await f.readableOwnHistory();
      await f.wholeScope(own: true);
      final hold = f.holdBeforeWire();
      final send = f.send(text: 'SYNTHETIC_CURRENT_OWN_INPUT');
      final preview = await f.preview(send);
      await f.waitForWireHold(send, hold);
      expect(preview.supportMessages, 0);
      expect(preview.gameMessages, 0);
      expect(
        preview.messages.where((m) => m.text == 'SYNTHETIC_CURRENT_OWN_INPUT'),
        hasLength(1),
      );
      final recipe = await f.recipeFor(preview.replyMessageId);
      expect(recipe.originalRanges, isEmpty); // NOT an empty wildcard source.
      expect(recipe.directReplies, isEmpty);
      expect(recipe.currentConversationMessageIds, isEmpty);
      f.sql.observations.clear();
      hold.release();
      final result = await send.finished;
      expect(result.outcome!.dispatch, PrivateTextDispatch.admitted);
      expect(result.saved, isTrue);
      expect(f.adapters.single.fetches, 1);
      expect(
        'SYNTHETIC_CURRENT_OWN_INPUT'.allMatches(f.adapters.single.upload!),
        hasLength(1),
      );
      expect(
        f.adapters.single.upload,
        isNot(contains('support.model_provenance')),
      );
      // The pre-wire hold has already cleared the preparation reads. This is
      // actual ROOT revalidating the empty current-conversation snapshot.
      final membership = f.sql.observations.where(
        (o) => o.statement.contains('AS before_current'),
      );
      expect(membership, isNotEmpty);
      expect(
        membership.every((o) => o.rows.every((r) => r['before_current'] == 0)),
        isTrue,
      );
      // This new later request includes the actual earlier USER/reply exactly once.
      final nextHold = f.holdBeforeWire();
      final next = f.send(text: 'SYNTHETIC_LATER_OWN_INPUT');
      final later = await f.preview(next);
      await f.waitForWireHold(next, nextHold);
      expect(later.supportMessages, 2);
      expect(
        later.messages.where((m) => m.text == 'SYNTHETIC_CURRENT_OWN_INPUT'),
        hasLength(1),
      );
      expect(
        later.messages.where((m) => m.text == 'Safe synthetic answer'),
        hasLength(1),
      );
      expect(
        later.messages.where((m) => m.text == 'SYNTHETIC_LATER_OWN_INPUT'),
        hasLength(1),
      );
      expect(
        (await f.recipeFor(
          later.replyMessageId,
        )).originalRanges.single.orderedMessageIds,
        [preview.userMessageId, preview.replyMessageId],
      );
      next.stop();
      nextHold.release();
      await next.finished;
      expect(f.adapters.fold<int>(0, (n, adapter) => n + adapter.fetches), 1);
    },
  );

  sessionModelTest(
    'whole game fresh unseen IDs cannot extend the original Send; fresh later preview/wire',
    (f) async {
      await f.seedWholeGame();
      await f.wholeScope(game: true);
      final hold = f.holdBeforeWire();
      final old = f.send();
      final oldPreview = await f.preview(old);
      await f.waitForWireHold(old, hold);
      expect(oldPreview.gameMessages, 1);
      expect(
        (await f.recipeFor(
          oldPreview.replyMessageId,
        )).originalRanges.single.orderedMessageIds,
        ['game-old'],
      );
      await f.replaceWholeGame([
        {
          'id': 'game-old',
          'role': 'user',
          'content': sessionModelGameBody,
          'timestamp': 1,
          'reasoning': sessionModelHiddenBody,
        },
        {
          'id': 'game-hidden',
          'role': 'assistant',
          'content': sessionModelHiddenBody,
          'timestamp': 2,
          'isHidden': true,
        },
        {
          'id': 'brand-new-unseen',
          'role': 'assistant',
          'content': sessionModelFutureBody,
          'timestamp': 3,
        },
      ]);
      hold.release();
      final refused = await old.finished;
      expect(refused.outcome!.dispatch, PrivateTextDispatch.notAdmitted);
      expect(f.adapters, isEmpty);
      expect(f.authorizationAtFetch, isEmpty);
      await f.workspace.refresh();
      final fresh = f.send();
      final preview = await f.preview(fresh);
      expect(preview.gameMessages, 2);
      expect(
        (await f.recipeFor(preview.replyMessageId)).originalRanges
            .singleWhere(
              (range) => range.domain == SupportModelSourceDomain.game,
            )
            .orderedMessageIds,
        ['game-old', 'brand-new-unseen'],
      );
      final result = await fresh.finished;
      expect(result.outcome!.dispatch, PrivateTextDispatch.admitted);
      expect(f.adapters.single.fetches, 1);
      expect(f.adapters.single.upload, contains(sessionModelGameBody));
      expect(f.adapters.single.upload, contains(sessionModelFutureBody));
      expect(f.adapters.single.upload, isNot(contains(sessionModelHiddenBody)));
    },
  );

  for (final control in [
    'all',
    'game-local-OFF',
    'game-model-OFF',
    'foreign-origin',
  ]) {
    sessionModelTest(
      'whole grants retain exact materialized inherited origins: $control',
      (f) async {
        await f.readableOwnHistory();
        await f.seedWholeGame();
        await f.seedGameDerived(
          originGame: control == 'foreign-origin'
              ? 'foreign-game'
              : sessionModelGame,
        );
        await f.wholeScope(
          own: true,
          game: true,
          gameLocal: control != 'game-local-OFF',
          gameModel: control != 'game-model-OFF',
        );
        f.sql.observations.clear();
        f.primitive.decryptAads.clear();
        final send = f.send();
        final prepared = await send.prepared;
        if (control == 'all') {
          final preview = prepared.preview!;
          expect(preview.supportMessages, 2);
          expect(preview.gameMessages, 1);
          final result = await send.finished;
          expect(result.outcome!.dispatch, PrivateTextDispatch.admitted);
          expect(f.adapters.single.fetches, 1);
          expect(f.adapters.single.upload, contains(sessionModelGameBody));
          expect(
            f.adapters.single.upload,
            contains('Synthetic game-derived answer'),
          );
          expect(
            f.adapters.single.upload,
            isNot(contains(sessionModelHiddenBody)),
          );
          final descendant = await f.recipeFor(preview.replyMessageId);
          expect(descendant.currentConversationMessageIds, [
            'derived-user',
            'derived-reply',
          ]);
          expect(descendant.directReplies.single.messageId, 'derived-reply');
          expect(descendant.directReplies.single.runId, 'derived-run');
          expect(
            descendant.originalRanges
                .singleWhere(
                  (range) => range.domain == SupportModelSourceDomain.game,
                )
                .orderedMessageIds,
            ['game-old'],
          );
          final stored = await f.recipeFor('derived-reply');
          expect(stored.originalRanges.single.orderedMessageIds, ['game-old']);
        } else {
          expect(prepared.preview, isNull);
          expect(
            prepared.reason,
            control == 'game-local-OFF'
                ? SupportModelRefusal.historyDenied
                : SupportModelRefusal.lineageUnavailable,
          );
          expect(f.adapters, isEmpty);
          await send.finished;
          if (control == 'game-local-OFF') {
            expect(
              f.sql.observations.where(
                (o) => o.statement.contains('json_each'),
              ),
              isEmpty,
            );
            expect(
              f.primitive.decryptAads.where(
                (a) => a.contains('|derived-reply|'),
              ),
              isEmpty,
            );
          }
          if (control == 'game-model-OFF') {
            expect(
              f.sql.observations.where(
                (o) => o.statement.contains('json_each'),
              ),
              isEmpty,
            );
          }
        }
      },
    );
  }

  sessionModelTest(
    'old model-run assistant without lineage fails closed, no own-history fallback',
    (f) async {
      await f.seedReplyWithoutProvenance();
      await f.wholeScope(own: true);
      final send = f.send();
      final prepared = await send.prepared;
      expect(prepared.preview, isNull);
      expect(prepared.reason, SupportModelRefusal.lineageUnavailable);
      expect(
        await f.repo.getContextBlockById(
          'support.reply_provenance:old-excluded',
        ),
        isNull,
      );
      expect(f.adapters, isEmpty);
      await send.finished;
    },
  );

  sessionModelTest(
    'model history rights OFF load neither the excluded system row nor game',
    (f) async {
      await f.seedWholeGame();
      await f.wholeScope(
        own: true,
        game: true,
        ownModel: false,
        gameModel: false,
      );
      f.primitive.decryptAads.clear();
      f.sql.observations.clear();
      final hold = f.holdBeforeWire();
      final send = f.send();
      final preview = await f.preview(send);
      await f.waitForWireHold(send, hold);
      expect(preview.supportMessages, 0);
      expect(preview.gameMessages, 0);
      expect(
        f.primitive.decryptAads.where((a) => a.contains('|old-excluded|')),
        isEmpty,
      );
      expect(
        f.sql.observations.where((o) => o.statement.contains('json_each')),
        isEmpty,
      );
      send.stop();
      hold.release();
      await send.finished;
      expect(f.adapters.every((a) => a.fetches == 0), isTrue);
    },
  );

  for (final failure in ['corrupt', 'oversize', 'missing-parent']) {
    sessionModelTest(
      'whole source refuses $failure instead of pretending empty/partial',
      (f) async {
        await f.seedWholeGame();
        await f.wholeScope(game: true);
        if (failure == 'missing-parent') {
          await (f.db.delete(
            f.db.characters,
          )..where((t) => t.charId.equals('session-model-character'))).go();
        } else {
          await (f.db.update(
            f.db.chatSessions,
          )..where((t) => t.sessionId.equals(sessionModelGame))).write(
            ChatSessionsCompanion(
              messagesJson: Value(
                failure == 'corrupt'
                    ? '[{"id":"duplicate","id":"duplicate","role":"user","content":"bad"}]'
                    : jsonEncode(
                        List.generate(
                          513,
                          (i) => {
                            'id': 'too-many-$i',
                            'role': 'user',
                            'content': 'Synthetic',
                            'timestamp': i,
                          },
                        ),
                      ),
              ),
            ),
          );
        }
        final send = f.send();
        final prepared = await send.prepared;
        expect(prepared.preview, isNull);
        expect(
          prepared.reason,
          failure == 'oversize'
              ? SupportModelRefusal.tooLarge
              : SupportModelRefusal.stale,
        );
        expect(f.adapters, isEmpty);
        await send.finished;
      },
    );
  }

  sessionModelTest(
    'Stop during whole-own pure body decrypt preserves durable USER without reopening',
    (f) async {
      await f.readableOwnHistory();
      await f.repo.appendCurrentUser(
        message: const SupportMessage(
          id: 'whole-old-user',
          sessionId: ModelProviderFixture.session,
          role: 'user',
          body: 'Synthetic earlier input',
          runId: 'old-run',
          createdAt: 3,
        ),
        isCurrent: () => true,
      );
      await f.wholeScope(own: true);
      final barrier = f.barrier();
      f.primitive.beforeDecrypt = (aad) async {
        if (aad.contains('|whole-old-user|')) await barrier.wait();
      };
      final send = f.send();
      expect(await send.accepted, isTrue);
      await barrier.entered.future;
      send.stop();
      final result = await send.finished;
      expect(result.accepted, isTrue);
      expect(result.saved, isFalse);
      expect(f.adapters, isEmpty);
      f.primitive.beforeDecrypt = null;
      barrier.release();
      expect(
        (await f.repo.getMessagesForSession(
          ModelProviderFixture.session,
        )).map((message) => (message.role, message.body)),
        [
          ('user', 'Synthetic earlier input'),
          ('user', 'Actual native question'),
        ],
      );
    },
  );

  sessionModelTest(
    'whole own empty original preview cannot rebase after queued source write',
    (f) async {
      await f.readableOwnHistory();
      await f.wholeScope(own: true);
      final hold = f.holdBeforeWire();
      final send = f.send();
      final preview = await f.preview(send);
      await f.waitForWireHold(send, hold);
      expect(preview.supportMessages, 0);
      await f.repo.appendMessage(
        const SupportMessage(
          id: 'late-support-user',
          sessionId: ModelProviderFixture.session,
          role: 'user',
          body: 'Newly committed future input',
          createdAt: 4102444800000,
        ),
      );
      hold.release();
      final result = await send.finished;
      expect(result.outcome!.dispatch, PrivateTextDispatch.notAdmitted);
      expect(f.adapters, isEmpty);
      expect(f.authorizationAtFetch, isEmpty);
    },
  );

  sessionModelTest(
    'adapter factory reentry cannot renew original Stop custody or fetch',
    (f) async {
      await f.readableOwnHistory();
      await f.wholeScope(own: true);
      late SupportModelUiSend send;
      f.response = () {
        // Executed inside the original injected adapter constructor, not a
        // provider/issuer replacement or a fabricated fetch checkpoint.
        send.stop();
        return '';
      };
      send = f.send();
      final preview = await f.preview(send);
      final result = await send.finished;
      expect(result.accepted, isTrue);
      expect(result.saved, isTrue);
      expect(result.message!.id, preview.replyMessageId);
      expect(result.message!.status, 'stopped');
      expect(result.outcome!.dispatch, PrivateTextDispatch.notAdmitted);
      expect(f.adapters.single.fetches, 0);
      expect(f.adapters.single.upload, isNull);
    },
  );
}
