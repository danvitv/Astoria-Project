import 'package:shared_preferences/shared_preferences.dart';

import '../preferences/saved_preferences_owner.dart';
import 'credential_slot.dart';
import 'credential_vault.dart';
import 'image_openrouter_legacy_source.dart';
import 'image_xai_destinations.dart';
import 'secret_redaction_coordinator.dart';

/// The native xAI leaf is the sole audited source. The original mixed document
/// stays intact; a cleared vault slot is a tombstone for later imports.
final class ImageXaiLegacySource {
  ImageXaiLegacySource(Future<SharedPreferences> original)
    : _source = ImageOpenRouterLegacySource(original) {
    _legacy = _source.captureSettings();
  }

  final ImageOpenRouterLegacySource _source;
  late final SavedPreferencesLease _legacy;
  bool get current => _source.current;
  SavedPreferencesLease captureSettings() => _source.captureSettings();

  Future<Map<String, dynamic>> read(
    SavedPreferencesLease lease,
    bool Function() isCurrent,
  ) async {
    final prefs = await _source.preferences(lease, isCurrent);
    if (!lease.current || !isCurrent()) {
      throw const CredentialVaultAdmissionDenied();
    }
    return ImageOpenRouterLegacySource.decode(
      prefs.get(ImageOpenRouterLegacySource.settingsKey),
    );
  }

  static Map<String, dynamic> _config(Map<String, dynamic> root) {
    if (!root.containsKey('xai')) return const {};
    final value = root['xai'];
    if (value is Map<String, dynamic>) return value;
    throw const CredentialVaultAdmissionDenied();
  }

  static String? candidate(Map<String, dynamic> root) {
    final config = _config(root);
    final value = config['apiKey'];
    if (value == null || value is String) return value as String?;
    throw const CredentialVaultAdmissionDenied();
  }

  static String endpoint(Map<String, dynamic> root) {
    final value = _config(root)['endpoint'];
    if (value == null || value is String) return (value as String?) ?? '';
    throw const CredentialVaultAdmissionDenied();
  }

  static bool changesLegacyDestination(
    Map<String, dynamic> original,
    Map<String, dynamic> updated,
  ) {
    if (candidate(original)?.trim().isNotEmpty != true) return false;
    final before = endpoint(original), after = endpoint(updated);
    if (before == after) return false;
    final next = ImageXaiDestinations(after);
    try {
      return !ImageXaiDestinations(before).same(next);
    } on CredentialVaultAdmissionDenied {
      return true;
    }
  }

  Future<void> importIfAbsent({
    required CredentialVault vault,
    required CredentialSlot slot,
    required SecretRedactionCoordinator redaction,
    required bool Function(String) isPublic,
    required bool Function() isCurrent,
  }) => SavedPreferencesWrites.serializeImageRoutmy(() async {
    final root = await read(_legacy, isCurrent);
    final key = candidate(root)?.trim();
    if (key == null) return;
    redaction.registerSecret(key);
    final rawEndpoint = endpoint(root);
    final destinations = ImageXaiDestinations(rawEndpoint);
    if (!isPublic(rawEndpoint) || !destinations.routes.every(isPublic)) {
      throw const CredentialVaultAdmissionDenied();
    }
    await vault.importIfAbsentGuarded(
      slot,
      key.isEmpty ? '' : destinations.encode(key),
      isCurrent: () =>
          current &&
          _legacy.current &&
          isCurrent() &&
          isPublic(rawEndpoint) &&
          destinations.routes.every(isPublic),
    );
  });
}
