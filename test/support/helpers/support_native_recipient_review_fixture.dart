import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:glaze_flutter/core/db/repositories/support_consent_selection_repo.dart';
import 'package:glaze_flutter/features/support_assistant/state/support_native_provider.dart';

import 'support_native_fixture.dart';

/// Keep the actual controller provider and its disposal hook. Invalidating it
/// retires the original issuer without replacing the runtime or policy store.
ProviderContainer nativeRecipientReviewContainer(NativeFixture fixture) =>
    ProviderContainer(
      overrides: [
        supportNativeRuntimeProvider.overrideWithValue(fixture.runtime),
        supportConsentSelectionRepoProvider.overrideWithValue(
          SupportConsentSelectionRepo(
            db: fixture.database.db,
            supportRepo: fixture.database.repoB,
            currentRedactor: () => fixture.redactor,
          ),
        ),
      ],
    );
