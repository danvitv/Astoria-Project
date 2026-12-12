import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../preferences/saved_preferences_owner.dart';
import '../preferences/tracked_shared_preferences.dart';
import 'credential_vault.dart';
import 'image_custom_destinations.dart';

final class ImageCustomLegacySource {
  ImageCustomLegacySource(this._original)
    : _custody = _capture(const []),
      original = _capture(keys);

  static const settingsKey = 'gz_imggen_settings';
  static const keyField = 'customApiKey';
  static const standaloneKey = 'gz_imggen_api_key';
  static const suppressionKey =
      PrivatePreferenceKeys.imageCustomLegacySuppression;
  static const _suppressed = '1';
  static const standaloneFields = {
    'apiType': 'gz_imggen_api_type',
    'useSameEndpoint': 'gz_imggen_use_same',
    'customEndpoint': 'gz_imggen_endpoint',
    'customModel': 'gz_imggen_model',
  };
  static const keys = {
    settingsKey,
    standaloneKey,
    'gz_imggen_api_type',
    'gz_imggen_use_same',
    'gz_imggen_endpoint',
    'gz_imggen_model',
  };

  final Future<SharedPreferences> _original;
  final SavedPreferencesLease _custody, original;
  bool get current => _custody.current;

  static SavedPreferencesLease _capture(Iterable<String> keys) {
    final owner = SavedPreferencesOwner.process;
    final store = owner.originalStore;
    return owner.capture(keys, store: store?.current == true ? store : null);
  }

  SavedPreferencesLease captureSettings() =>
      _custody.owner.capture(keys, store: _custody.store);

  SavedPreferencesLease captureSuppression() =>
      _custody.owner.capture(const [suppressionKey], store: _custody.store);

  static bool legacySuppressed(TrackedSharedPreferences prefs) =>
      prefs.get(suppressionKey) == _suppressed;

  /// Called inside the image preferences FIFO. Commit the one-way marker
  /// before overriding the vault, without consuming the caller's route lease.
  Future<SavedPreferencesLease> suppressLegacy(
    TrackedSharedPreferences prefs,
    SavedPreferencesLease expected,
    bool Function() current,
  ) async {
    if (!current() ||
        !expected.bindOriginalStore(prefs.store) ||
        !expected.current) {
      throw const CredentialVaultAdmissionDenied();
    }
    if (legacySuppressed(prefs)) return expected;
    final write = prefs.store.owner.beginConditional(
      expected,
      prefs.store,
      suppressionKey,
    );
    if (write == null) throw const CredentialVaultAdmissionDenied();
    var started = false, accepted = false;
    SavedPreferencesLease? receipt;
    try {
      if (current() && write.current) {
        started = true;
        accepted =
            await prefs.delegate.setString(suppressionKey, _suppressed) &&
            legacySuppressed(prefs);
      }
    } finally {
      receipt = started ? write.finish(accepted) : write.finishUnstarted();
    }
    if (!started) throw const CredentialVaultAdmissionDenied();
    if (!accepted || receipt == null) {
      throw const CredentialVaultException(
        CredentialVaultFailure.verificationFailed,
      );
    }
    return receipt;
  }

  Future<TrackedSharedPreferences> preferences(
    SavedPreferencesLease lease,
    bool Function() current,
  ) async {
    if (!current() || !lease.current) {
      throw const CredentialVaultAdmissionDenied();
    }
    final prefs = await _original;
    if (!current() ||
        !lease.current ||
        prefs is! TrackedSharedPreferences ||
        !_custody.bindOriginalStore(prefs.store) ||
        !lease.bindOriginalStore(prefs.store)) {
      throw const CredentialVaultAdmissionDenied();
    }
    return prefs;
  }

  static Map<String, dynamic>? native(SharedPreferences prefs) {
    final raw = prefs.get(settingsKey);
    if (raw == null) return null;
    if (raw is String) {
      try {
        final root = jsonDecode(raw);
        if (root is Map<String, dynamic>) return root;
      } on FormatException {
        // Never fall back to standalone credentials from a malformed document.
      }
    }
    throw const CredentialVaultAdmissionDenied();
  }

  static Map<String, dynamic> read(SharedPreferences prefs) =>
      native(prefs) ?? standalone(prefs);

  static Map<String, dynamic> standalone(SharedPreferences prefs) => {
    for (final field in standaloneFields.entries)
      field.key: prefs.get(field.value),
    if (prefs.containsKey(standaloneFields['apiType']!))
      keyField: prefs.get(standaloneKey),
  };

  static bool changesLegacyDestination(
    Map<String, dynamic> before,
    Map<String, dynamic> after,
  ) {
    if (!hasRecovery(before[keyField])) return false;
    if (standaloneFields.keys.every((key) => before[key] == after[key])) {
      return false;
    }
    try {
      final previous = destination(before), next = destination(after);
      return previous == null || next == null || !previous.same(next);
    } on CredentialVaultAdmissionDenied {
      return true;
    }
  }

  static ImageCustomDestinations? destination(Map<String, dynamic> root) {
    final protocol = root['apiType'] ?? 'openai';
    final custom = root['useSameEndpoint'];
    final endpoint = root['customEndpoint'];
    final model = root['customModel'];
    if (protocol is! String ||
        !ImageCustomDestinations.supports(protocol) ||
        (custom != false && custom != 'false') ||
        endpoint is! String ||
        (model != null && model is! String)) {
      return null;
    }
    return ImageCustomDestinations(
      protocol,
      endpoint,
      model == null || model == ''
          ? 'imagen-3.0-generate-002'
          : model as String,
    );
  }

  static bool hasRecovery(Object? value) =>
      value != null && (value is! String || value.trim().isNotEmpty);
}
