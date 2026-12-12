import 'package:shared_preferences/shared_preferences.dart';

import '../preferences/saved_preferences_owner.dart';
import '../utils/error_format.dart' show activeErrorRedactor;
import 'credential_slot.dart';
import 'credential_vault.dart';
import 'image_custom_destinations.dart';
import 'image_custom_legacy_source.dart';
import 'image_openrouter_destinations.dart';
import 'secret_redaction_coordinator.dart';
import 'secret_redactor.dart';

final class ImageCustomAuthSummary {
  const ImageCustomAuthSummary({
    this.configured = false,
    this.unavailable = false,
    this.unknownCommit = false,
    this.retired = false,
  });

  final bool configured, unavailable, unknownCommit, retired;
}

final class ImageCustomCredentialOwner {
  ImageCustomCredentialOwner({
    required this._vault,
    required this._redaction,
    required Future<SharedPreferences> originalPreferences,
  }) : _source = ImageCustomLegacySource(originalPreferences);

  static final _slot = CredentialSlot(domain: 'image.custom', id: 'native');
  static final _admissions = Expando<int>(), _verified = Expando<int>();
  static final _uncertainImport = Expando<bool>();
  static final _defaultPolicy = SecretRedactor();
  final CredentialVault _vault;
  final SecretRedactionCoordinator _redaction;
  final ImageCustomLegacySource _source;
  bool _disposed = false;

  bool get _alive => !_disposed && _source.current;
  int get _admission => _admissions[_vault] ?? 0;
  bool get _ready =>
      (_admission == 0 || _verified[_vault] == _admission) &&
      _uncertainImport[_vault] != true;

  bool Function() captureGuard({bool requireReady = true}) {
    final admission = _admission;
    final lease = _source.captureSettings();
    final admitted = !requireReady || _ready;
    return () =>
        admitted &&
        _alive &&
        lease.current &&
        _admission == admission &&
        (!requireReady || _ready);
  }

  bool Function(String) capturePublicTextGuard() {
    final original = _redaction.redactor;
    final originalSink = activeErrorRedactor ?? _defaultPolicy;
    bool public(SecretRedactor policy, String value) =>
        ImageOpenRouterDestinations.knownSecretFreeValue(
          policy.withKnownSecrets(
            const [],
            maxInputLength: 33554432,
            maxOutputLength: 33554432,
          ),
          value,
        );
    return (value) =>
        _alive &&
        public(original, value) &&
        public(originalSink, value) &&
        public(_redaction.redactor, value) &&
        public(activeErrorRedactor ?? _defaultPolicy, value);
  }

  static void _require(bool condition) {
    if (!condition) throw const CredentialVaultAdmissionDenied();
  }

  static ImageCustomDestinations? _destination(Map<String, dynamic> root) {
    try {
      return ImageCustomLegacySource.destination(root);
    } on CredentialVaultAdmissionDenied {
      return null;
    }
  }

  Future<ImageCustomDestinations?> _prepare(
    SavedPreferencesLease lease,
    bool Function() current,
    bool Function(String) public,
  ) => SavedPreferencesWrites.serializeImageRoutmy(() async {
    final prefs = await _source.preferences(lease, current);
    final suppression = _source.captureSuppression();
    _require(suppression.current);
    final root = ImageCustomLegacySource.read(prefs);
    final legacy = root[ImageCustomLegacySource.keyField];
    for (final alias in [
      legacy,
      prefs.get(ImageCustomLegacySource.standaloneKey),
    ]) {
      if (alias is String) _redaction.registerSecret(alias);
    }
    final destination = _destination(root);
    final present = await _vault.hasStoredValue(_slot);
    _require(current() && suppression.current);
    if (!present &&
        prefs.get(ImageCustomLegacySource.suppressionKey) == null &&
        ImageCustomLegacySource.hasRecovery(legacy)) {
      _require(_admission == 0 && legacy is String);
      final original = _source.original;
      await _source.preferences(original, current);
      // An inactive/invalid original has no proven route. Retain the key in
      // custody without granting it a destination on a later settings edit.
      final verifiedRoute =
          destination != null &&
              public(root['customEndpoint'] as String) &&
              destination.routes.every(public)
          ? destination
          : null;
      try {
        await _vault.importIfAbsentGuarded(
          _slot,
          ImageCustomDestinations.encode(
            (legacy as String).trim(),
            verifiedRoute,
          ),
          isCurrent: () =>
              current() &&
              suppression.current &&
              original.current &&
              (verifiedRoute?.routes.every(public) ?? true),
        );
      } on CredentialVaultException {
        if (_admission == 0) _uncertainImport[_vault] = true;
        rethrow;
      }
    }
    _require(current() && suppression.current);
    return destination;
  });

  Future<ImageCustomAuthSummary> load() async {
    final lease = _source.captureSettings(), current = captureGuard();
    final public = capturePublicTextGuard();
    try {
      final destination = await _prepare(lease, current, public);
      final metadata = await _vault.metadata(_slot);
      _require(current());
      var configured = false;
      if (metadata.configured) {
        await _vault.useSecret(_slot, (stored) async {
          _require(current());
          final record = ImageCustomDestinations.decode(stored);
          _redaction.registerSecret(record['key'] as String);
          configured =
              destination != null &&
              destination.matches(record) &&
              destination.routes.every(public);
        });
      }
      _require(current());
      return ImageCustomAuthSummary(configured: configured);
    } catch (_) {
      return const ImageCustomAuthSummary(unavailable: true);
    }
  }

  Future<ImageCustomAuthSummary> setApiKey(
    String input, {
    required String protocol,
    required String endpoint,
    required String model,
  }) {
    _redaction.registerSecret(input);
    final value = input.trim(), wasReady = _ready;
    final public = capturePublicTextGuard();
    final admission = _admissions[_vault] = _admission + 1;
    final lease = _source.captureSettings();
    bool current() => _alive && lease.current && _admission == admission;
    return SavedPreferencesWrites.serializeImageRoutmy(() async {
      var submitted = false;
      try {
        final prefs = await _source.preferences(lease, current);
        Map<String, dynamic> root;
        try {
          root = ImageCustomLegacySource.read(prefs);
        } on CredentialVaultAdmissionDenied {
          if (value.isNotEmpty) rethrow;
          root = const {};
        }
        for (final alias in [
          root[ImageCustomLegacySource.keyField],
          prefs.get(ImageCustomLegacySource.standaloneKey),
        ]) {
          if (alias is String) _redaction.registerSecret(alias);
        }
        final stored = _destination(root);
        _require(
          stored != null && stored.protocol == protocol || value.isEmpty,
        );
        ImageCustomDestinations? destination;
        if (value.isNotEmpty) {
          destination = ImageCustomDestinations(protocol, endpoint, model);
          _require(
            stored!.same(destination) &&
                public(endpoint) &&
                public(root['customEndpoint'] as String) &&
                destination.routes.every(public),
          );
        }
        _require(current());
        final receipt = await _source.suppressLegacy(
          prefs,
          _source.captureSuppression(),
          current,
        );
        bool canCommit() =>
            current() &&
            receipt.current &&
            (destination?.routes.every(public) ?? true);
        _require(canCommit());
        submitted = true;
        final committed = await _vault.storeGuarded(
          _slot,
          value.isEmpty
              ? ''
              : ImageCustomDestinations.encode(value, destination),
          isCurrent: canCommit,
        );
        if (_admission == admission) {
          _verified[_vault] = admission;
          _uncertainImport[_vault] = false;
        }
        return ImageCustomAuthSummary(
          configured: committed.configured,
          retired: !canCommit(),
        );
      } on CredentialVaultAdmissionDenied {
        if (wasReady && _admission == admission) _verified[_vault] = admission;
        return const ImageCustomAuthSummary(retired: true);
      } catch (_) {
        return ImageCustomAuthSummary(
          unavailable: true,
          unknownCommit: submitted,
        );
      }
    });
  }

  Future<bool> hasNativeRecord(bool Function() current) async {
    _require(_alive && _ready && current());
    final present = await _vault.hasStoredValue(_slot);
    _require(_alive && _ready && current());
    return present;
  }

  Future<T> withApiKey<T>(
    ImageCustomDestinations destination,
    Future<T> Function(String key, void Function() check) consume,
  ) async {
    final current = captureGuard(), lease = _source.captureSettings();
    final public = capturePublicTextGuard();
    void check() => _require(current() && destination.routes.every(public));
    final stored = await _prepare(lease, current, public);
    _require(stored != null && stored.same(destination));
    check();
    late T result;
    await _vault.useSecret(_slot, (stored) async {
      check();
      final record = ImageCustomDestinations.decode(stored);
      final key = record['key'] as String;
      _redaction.registerSecret(key);
      _require(destination.matches(record));
      check();
      try {
        result = await consume(key, check);
      } catch (_) {
        throw StateError('Custom image request failed');
      }
    });
    check();
    return result;
  }

  void dispose() => _disposed = true;
}
