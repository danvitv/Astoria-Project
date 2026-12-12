import 'package:shared_preferences/shared_preferences.dart';

import '../preferences/saved_preferences_owner.dart';
import '../utils/error_format.dart' show activeErrorRedactor;
import 'credential_slot.dart';
import 'credential_vault.dart';
import 'image_openrouter_destinations.dart';
import 'image_xai_destinations.dart';
import 'image_xai_legacy_source.dart';
import 'secret_redaction_coordinator.dart';
import 'secret_redactor.dart';

final class ImageXaiAuthSummary {
  const ImageXaiAuthSummary({
    this.configured = false,
    this.unavailable = false,
    this.unknownCommit = false,
    this.retired = false,
  });

  final bool configured, unavailable, unknownCommit, retired;
}

/// Separate native image-only custody. No DTO or LLM key can authorize a use.
final class ImageXaiCredentialOwner {
  ImageXaiCredentialOwner({
    required this._vault,
    required this._redaction,
    required Future<SharedPreferences> originalPreferences,
  }) : _source = ImageXaiLegacySource(originalPreferences);

  static final _slot = CredentialSlot(domain: 'image.xai', id: 'native');
  static final _admissions = Expando<int>(), _verified = Expando<int>();
  static final _uncertainImport = Expando<bool>();
  static final _defaultPolicy = SecretRedactor();
  final CredentialVault _vault;
  final SecretRedactionCoordinator _redaction;
  final ImageXaiLegacySource _source;
  Future<void> _tail = Future<void>.value();
  bool _disposed = false;

  bool get _alive => !_disposed && _source.current;
  int get _admission => _admissions[_vault] ?? 0;
  bool get _ready =>
      (_admission == 0 || _verified[_vault] == _admission) &&
      _uncertainImport[_vault] != true;

  bool Function() captureGuard({bool requireReady = true}) {
    final admission = _admission, lease = _source.captureSettings();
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

  Future<T> _run<T>(Future<T> Function() work) {
    final result = _tail.then((_) => work());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  static void _require(bool condition) {
    if (!condition) throw const CredentialVaultAdmissionDenied();
  }

  Future<ImageXaiDestinations> _prepare(
    SavedPreferencesLease lease,
    bool Function() current,
    bool Function(String) public, {
    ImageXaiDestinations? expected,
  }) async {
    _require(current());
    final root = await _source.read(lease, current);
    _require(current());
    final legacyKey = ImageXaiLegacySource.candidate(root) ?? '';
    _redaction.registerSecret(legacyKey);
    final endpoint = ImageXaiLegacySource.endpoint(root);
    final destinations = ImageXaiDestinations(endpoint);
    _require(
      public(endpoint) &&
          destinations.routes.every(public) &&
          (expected == null || destinations.same(expected)),
    );
    final present = await _vault.hasStoredValue(_slot);
    _require(current());
    if (!present && legacyKey.trim().isNotEmpty) {
      _require(_admission == 0);
      try {
        await _source.importIfAbsent(
          vault: _vault,
          slot: _slot,
          redaction: _redaction,
          isPublic: public,
          isCurrent: current,
        );
      } on CredentialVaultException {
        if (_admission == 0) _uncertainImport[_vault] = true;
        rethrow;
      }
    }
    _require(current());
    return destinations;
  }

  Future<ImageXaiAuthSummary> load() {
    final lease = _source.captureSettings(), current = captureGuard();
    final public = capturePublicTextGuard();
    return _run(() async {
      try {
        final destinations = await _prepare(lease, current, public);
        final metadata = await _vault.metadata(_slot);
        _require(current());
        var configured = false;
        if (metadata.configured) {
          await _vault.useSecret(_slot, (record) async {
            _require(current());
            _redaction.registerSecret(ImageXaiDestinations.recordKey(record));
            try {
              destinations.keyFromRecord(record);
              configured = destinations.routes.every(public);
            } on CredentialVaultAdmissionDenied {
              // The slot is configured for a different endpoint.
            }
          });
        }
        _require(current());
        return ImageXaiAuthSummary(configured: configured);
      } catch (_) {
        return const ImageXaiAuthSummary(unavailable: true);
      }
    });
  }

  Future<ImageXaiAuthSummary> setApiKey(
    String input, {
    required String endpoint,
  }) {
    _redaction.registerSecret(input);
    final value = input.trim();
    final public = capturePublicTextGuard();
    final wasReady = _ready;
    final admission = _admissions[_vault] = _admission + 1;
    final lease = _source.captureSettings();
    bool current() => _alive && lease.current && _admission == admission;
    return _run(
      () => SavedPreferencesWrites.serializeImageRoutmy(() async {
        var submitted = false;
        try {
          final root = await _source.read(lease, current);
          ImageXaiDestinations? destinations;
          if (value.isNotEmpty) {
            final storedEndpoint = ImageXaiLegacySource.endpoint(root);
            _redaction.registerSecret(
              ImageXaiLegacySource.candidate(root) ?? '',
            );
            destinations = ImageXaiDestinations(endpoint);
            _require(
              destinations.same(ImageXaiDestinations(storedEndpoint)) &&
                  public(storedEndpoint) &&
                  public(endpoint) &&
                  destinations.routes.every(public),
            );
          }
          _require(current());
          submitted = true;
          final committed = await _vault.storeGuarded(
            _slot,
            destinations?.encode(value) ?? '',
            isCurrent: () =>
                current() && (destinations?.routes.every(public) ?? true),
          );
          if (_admission == admission) {
            _verified[_vault] = admission;
            _uncertainImport[_vault] = false;
          }
          return ImageXaiAuthSummary(
            configured: committed.configured,
            retired: !current(),
          );
        } on CredentialVaultAdmissionDenied {
          if (wasReady && _admission == admission) {
            _verified[_vault] = admission;
          }
          return const ImageXaiAuthSummary(retired: true);
        } catch (_) {
          return ImageXaiAuthSummary(
            unavailable: true,
            unknownCommit: submitted,
          );
        }
      }),
    );
  }

  Future<bool> hasNativeRecord(bool Function() current) async {
    _require(_alive && _ready && current());
    final present = await _vault.hasStoredValue(_slot);
    _require(_alive && _ready && current());
    return present;
  }

  Future<T> withApiKey<T>({
    required ImageXaiDestinations destinations,
    required Future<T> Function(String key, void Function() checkCurrent)
    consume,
  }) async {
    final current = captureGuard(), lease = _source.captureSettings();
    final public = capturePublicTextGuard();
    void check() => _require(current() && destinations.routes.every(public));
    await _run(() => _prepare(lease, current, public, expected: destinations));
    check();
    late T result;
    var failed = false;
    await _vault.useSecret(_slot, (record) async {
      check();
      _redaction.registerSecret(ImageXaiDestinations.recordKey(record));
      final key = destinations.keyFromRecord(record);
      check();
      try {
        result = await consume(key, check);
      } catch (_) {
        failed = true;
      }
    });
    check();
    if (failed) throw StateError('xAI image request failed');
    return result;
  }

  void dispose() => _disposed = true;
}
