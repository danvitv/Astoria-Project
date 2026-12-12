import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/credentials/image_custom_credential_owner.dart';
import '../../core/state/credential_vault_provider.dart';
import '../../core/state/shared_prefs_provider.dart';
import 'image_gen_models.dart';

final imageCustomCredentialOwnerProvider = Provider<ImageCustomCredentialOwner>(
  (ref) {
    final owner = ImageCustomCredentialOwner(
      vault: ref.watch(credentialVaultProvider),
      redaction: ref.watch(secretRedactionCoordinatorProvider),
      originalPreferences: ref.read(sharedPreferencesProvider.future),
    );
    ref.onDispose(owner.dispose);
    return owner;
  },
);

final imageCustomAuthProvider =
    AsyncNotifierProvider<ImageCustomAuthNotifier, ImageCustomAuthSummary>(
      ImageCustomAuthNotifier.new,
    );

class ImageCustomAuthNotifier extends AsyncNotifier<ImageCustomAuthSummary> {
  int _intent = 0;

  @override
  Future<ImageCustomAuthSummary> build() {
    _intent++;
    return ref.watch(imageCustomCredentialOwnerProvider).load();
  }

  Future<void> setApiKey(String input, ImageGenSettings settings) async {
    final owner = ref.read(imageCustomCredentialOwnerProvider);
    final intent = ++_intent;
    final pending = owner.setApiKey(
      input,
      protocol: settings.apiType.name,
      endpoint: settings.customEndpoint,
      model: settings.customModel.isEmpty
          ? 'imagen-3.0-generate-002'
          : settings.customModel,
    );
    final current = owner.captureGuard(requireReady: false);
    final summary = await pending;
    if (ref.mounted && intent == _intent && current()) {
      state = AsyncData(summary);
    }
  }
}
