import 'dart:convert';

import '../llm/transport/endpoint_normalizer.dart';
import 'credential_vault.dart';
import 'secret_redactor.dart';

/// One historical key field; a vault record grants exactly one wire protocol.
final class ImageCustomDestinations {
  ImageCustomDestinations(this.protocol, String endpoint, String model)
    : models = _modelsUrl(protocol, endpoint),
      catalog = EndpointNormalizer.modelsUrl(endpoint),
      generation = protocol == 'openai'
          ? EndpointNormalizer.imagesUrl(endpoint, 'generations')
          : geminiGenerationUrl(endpoint, model),
      edit = protocol == 'openai'
          ? EndpointNormalizer.imagesUrl(endpoint, 'edits')
          : null {
    final raw = endpoint.trim();
    if (!supports(protocol) || raw.isEmpty || RegExp(r'[\s\\]').hasMatch(raw)) {
      throw const CredentialVaultAdmissionDenied();
    }
    _validate(Uri.tryParse(raw.contains('://') ? raw : 'https://$raw'));
    for (final route in routes) {
      final uri = Uri.tryParse(route);
      _validate(uri);
      if (uri == null || uri.scheme != 'https' || uri.toString() != route) {
        throw const CredentialVaultAdmissionDenied();
      }
    }
  }

  final String protocol, models, catalog, generation;
  final String? edit;
  List<String> get routes => [models, catalog, generation, ?edit];

  static bool supports(String protocol) =>
      protocol == 'openai' || protocol == 'gemini';

  static String _modelsUrl(String protocol, String endpoint) =>
      protocol == 'openai'
      ? EndpointNormalizer.modelsUrl(endpoint)
      : '${EndpointNormalizer.geminiBase(endpoint)}/v1beta/models';

  static String geminiGenerationUrl(String endpoint, String model) =>
      '${EndpointNormalizer.geminiBase(endpoint)}/v1beta/models/$model:generateContent';

  static void _validate(Uri? uri) {
    if (uri == null ||
        !const {'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.authority.contains('@') ||
        uri.hasFragment ||
        uri.queryParameters.keys.any(SecretRedactor.isSecretField)) {
      throw const CredentialVaultAdmissionDenied();
    }
  }

  bool same(ImageCustomDestinations other) =>
      other.protocol == protocol &&
      other.models == models &&
      other.catalog == catalog &&
      other.generation == generation &&
      other.edit == edit;

  static String encode(String key, ImageCustomDestinations? destination) =>
      jsonEncode({
        'version': 1,
        'protocol': destination?.protocol,
        'models': destination?.models,
        'catalog': destination?.catalog,
        'generation': destination?.generation,
        'edit': destination?.edit,
        'key': key,
      });

  static Map<String, dynamic> decode(String record) {
    final Object? value;
    try {
      value = jsonDecode(record);
    } on FormatException {
      throw const CredentialVaultAdmissionDenied();
    }
    if (value is Map<String, dynamic> &&
        value['version'] == 1 &&
        value['key'] is String &&
        (value['key'] as String).trim().isNotEmpty) {
      return value;
    }
    throw const CredentialVaultAdmissionDenied();
  }

  bool matches(Map<String, dynamic> record) =>
      record['protocol'] == protocol &&
      record['models'] == models &&
      record['catalog'] == catalog &&
      record['generation'] == generation &&
      record['edit'] == edit;
}
