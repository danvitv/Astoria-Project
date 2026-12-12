import 'dart:convert';

import 'credential_vault.dart';
import 'image_openrouter_destinations.dart';

/// Exact recipients for the native xAI Image key. The configured base can
/// include a proxy prefix and an optional trailing /v1.
final class ImageXaiDestinations {
  ImageXaiDestinations(String endpoint) {
    final input = endpoint.trim();
    final configured = input.isEmpty ? defaultEndpoint : input;
    ImageOpenRouterDestinations.validate(configured);
    // Validate the raw path before Dart can canonicalize dot segments and
    // escapes. Allow only unambiguous ASCII path components on private proxies.
    final authorityStart = configured.indexOf('://') + 3;
    final pathStart = configured.indexOf('/', authorityStart);
    final path = pathStart < 0 ? '' : configured.substring(pathStart);
    final uri = Uri.parse(configured);
    if (uri.hasQuery ||
        !RegExp(r'^(/[A-Za-z0-9._~-]+)*/?$').hasMatch(path) ||
        path.split('/').any((segment) => segment == '.' || segment == '..')) {
      throw const CredentialVaultAdmissionDenied();
    }
    final base = normalizeBase(endpoint);
    generations = '$base/v1/images/generations';
    edits = '$base/v1/images/edits';
    models = '$base/v1/models';
    for (final route in routes) {
      ImageOpenRouterDestinations.validate(route);
      if (Uri.parse(route).toString() != route) {
        throw const CredentialVaultAdmissionDenied();
      }
    }
  }

  static const defaultEndpoint = 'https://api.x.ai';
  static const _protocol = 'xai-image';
  late final String generations, edits, models;
  List<String> get routes => [generations, edits, models];

  static String normalizeBase(String endpoint) {
    final base = endpoint.trim().replaceFirst(RegExp(r'/+$'), '');
    return base.isEmpty
        ? defaultEndpoint
        : base.replaceFirst(RegExp(r'/v1$', caseSensitive: false), '');
  }

  bool same(ImageXaiDestinations other) =>
      generations == other.generations &&
      edits == other.edits &&
      models == other.models;

  String encode(String key) => jsonEncode({
    'version': 1,
    'protocol': _protocol,
    'generations': generations,
    'edits': edits,
    'models': models,
    'key': key,
  });

  static Map<String, dynamic> _decode(String record) {
    try {
      final value = jsonDecode(record);
      if (value is Map<String, dynamic> &&
          value['version'] == 1 &&
          value['protocol'] == _protocol &&
          value['key'] is String &&
          (value['key'] as String).trim().isNotEmpty) {
        return value;
      }
    } catch (_) {}
    throw const CredentialVaultAdmissionDenied();
  }

  static String recordKey(String record) => _decode(record)['key'] as String;

  String keyFromRecord(String record) {
    final value = _decode(record);
    if (value['generations'] != generations ||
        value['edits'] != edits ||
        value['models'] != models) {
      throw const CredentialVaultAdmissionDenied();
    }
    return value['key'] as String;
  }
}
