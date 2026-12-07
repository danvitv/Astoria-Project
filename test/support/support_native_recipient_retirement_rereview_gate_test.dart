import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_preferences.dart';
import 'package:glaze_flutter/features/support_assistant/models/support_permission_provenance.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_native_provider.dart';

import 'helpers/support_native_fixture.dart';
import 'helpers/support_native_recipient_review_fixture.dart';

// Re-review through the actual provider/controller/resolver. Pause only the
// final resolver checkpoint, after the encrypted policy write has committed.
void main() {
  late NativeFixture f;
  setUp(() async {
    f = NativeFixture();
    await f.seed();
    // Establish a real previously granted prerequisite, then require a fresh
    // native confirmation without changing its exact selected recipient/scope.
    final recipientReview = (await f.controller.prepareReview())!;
    expect(await f.controller.confirmRecipient(recipientReview), true);
    final grantReview = (await f.controller.prepareReview())!;
    expect(
      await f.controller.setGrant(
        grantReview,
        SupportPermission.modelSupportHistory,
        true,
      ),
      true,
    );
    f.runtime.invalidateBindings();
    expect(await f.runtime.refresh(resolve: true), true);
    expect(f.runtime.recipientConfirmed, false);
    expect(f.runtime.snapshot.preferences!.grants, {
      SupportPermission.modelSupportHistory,
    });
  });
  tearDown(() => f.close());

  for (final replace in [false, true]) {
    test(
      replace
          ? 'retired displayed issuer cannot publish final recipient confirmation or fresh model lease'
          : 'live displayed issuer final checkpoint legitimately confirms and permits a fresh model lease',
      () async {
        final container = nativeRecipientReviewContainer(f);
        addTearDown(container.dispose);
        final original = container.read(supportNativeConsentControllerProvider);
        final displayed = container
            .read(supportNativeViewProvider)
            .displayedIntent;
        final review = (await original.prepareReview(
          displayedIntent: displayed,
        ))!;
        final before = await f.database.row();
        final preserved = await f.database.preserved();
        final entered = Completer<void>(), release = Completer<void>();
        var checkpointReads = 0;
        f.api.afterRead = () async {
          checkpointReads++;
          // First read is the pre-write resolver; second is after _write has
          // completed its latest encrypted refresh and released pending state.
          if (checkpointReads == 2) {
            entered.complete();
            await release.future;
          }
        };
        final completion = original.confirmRecipient(review);
        addTearDown(() async {
          f.api.afterRead = null;
          if (!release.isCompleted) release.complete();
          await completion;
        });
        expect(
          await Future.any([
            entered.future.then((_) => true),
            completion.then((_) => false),
          ]),
          true,
          reason: 'Confirmation must pause at the final resolver checkpoint',
        );
        expect(checkpointReads, 2);
        expect(f.runtime.pending, 0);
        expect(f.runtime.recipientConfirmed, false);
        final committedRow = await f.database.row();
        expect(committedRow, isNot(before));
        final owner = f.runtime.writeOwner, lifetime = f.runtime.lifetime;
        expect(original.ownsDisplayedIssuer(displayed), true);
        final source = SupportPermissionSource.supportHistory(
          NativeFixture.id,
          f.runtime.snapshot.preferences!.scope!.supportHistory!,
        );
        expect(
          await f.runtime.authorization.prepare(
            supportSessionId: NativeFixture.id,
            use: SupportPermissionUse.modelContext,
            sources: [source],
          ),
          isNull,
        );

        if (replace) {
          container.invalidate(supportNativeConsentControllerProvider);
          final replacement = container.read(
            supportNativeConsentControllerProvider,
          );
          expect(replacement, isNot(same(original)));
          expect(replacement.runtime, same(f.runtime));
          expect(original.ownsDisplayedIssuer(displayed), false);
          expect(
            replacement.isDisplayedIntentCurrent(
              replacement.view.displayedIntent,
            ),
            true,
          );
        }
        // Isolate issuer retirement from session/configuration/owner changes.
        expect(f.runtime.writeOwner, owner);
        expect(f.runtime.lifetime, lifetime);
        release.complete();
        expect(await completion, !replace);
        expect(await f.database.row(), committedRow);
        expect(await f.database.preserved(), preserved);
        expect(f.runtime.writeOwner, owner);
        expect(f.runtime.lifetime, lifetime);
        expect(f.selectedLoads, 0);
        expect(f.api.bulkReads, 0);
        expect(f.runtime.pending, 0);
        expect(f.runtime.error, isNull);
        final lease = await f.runtime.authorization.prepare(
          supportSessionId: NativeFixture.id,
          use: SupportPermissionUse.modelContext,
          sources: [source],
        );
        expect(
          lease,
          replace ? isNull : isNotNull,
          reason:
              'Final native confirmation must retain displayed issuer ownership; '
              'replaced=$replace, recipientConfirmed=${f.runtime.recipientConfirmed}',
        );
        expect(f.runtime.recipientConfirmed, !replace);
      },
    );
  }
}
