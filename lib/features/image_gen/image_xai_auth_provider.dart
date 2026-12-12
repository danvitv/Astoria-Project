import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/credentials/image_xai_credential_owner.dart';
import '../../core/state/credential_vault_provider.dart';
import '../../core/state/shared_prefs_provider.dart';

final imageXaiCredentialOwnerProvider = Provider<ImageXaiCredentialOwner>((
  ref,
) {
  final owner = ImageXaiCredentialOwner(
    vault: ref.watch(credentialVaultProvider),
    redaction: ref.watch(secretRedactionCoordinatorProvider),
    originalPreferences: ref.read(sharedPreferencesProvider.future),
  );
  ref.onDispose(owner.dispose);
  return owner;
});

final imageXaiAuthProvider =
    AsyncNotifierProvider<ImageXaiAuthNotifier, ImageXaiAuthSummary>(
      ImageXaiAuthNotifier.new,
    );

class ImageXaiAuthNotifier extends AsyncNotifier<ImageXaiAuthSummary> {
  int _intent = 0;

  @override
  Future<ImageXaiAuthSummary> build() {
    _intent++;
    return ref.watch(imageXaiCredentialOwnerProvider).load();
  }

  Future<void> setApiKey(String input, {required String endpoint}) async {
    final owner = ref.read(imageXaiCredentialOwnerProvider);
    final intent = ++_intent;
    final pending = owner.setApiKey(input, endpoint: endpoint);
    final current = owner.captureGuard(requireReady: false);
    final summary = await pending;
    if (ref.mounted && intent == _intent && current()) {
      state = AsyncData(summary);
    }
  }
}
