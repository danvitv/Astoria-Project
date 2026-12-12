import 'dart:convert';

import '../../credentials/image_openrouter_destinations.dart';
import '../../credentials/secret_redactor.dart';

/// A backup is not a source of xAI credentials. The only plaintext recovery
/// candidate is the device's pre-restore leaf, with its original endpoint.
abstract final class BackupXaiImageCredentials {
  static const settingsKey = 'gz_imggen_settings';

  static Map<String, dynamic>? _document(Object? raw) {
    try {
      final value = raw is String ? jsonDecode(raw) : raw;
      return value is Map<String, dynamic> ? value : null;
    } on FormatException {
      return null;
    }
  }

  static Map<String, dynamic>? _image(Object? raw) {
    final image = _document(raw)?['xai'];
    return image is Map<String, dynamic> ? image : null;
  }

  static bool hasLocalRecovery(Object? local) {
    // Preserve malformed legacy leaves for native recovery too.
    final key = _image(local)?['apiKey'];
    return key != null && (key is! String || key.trim().isNotEmpty);
  }

  static Object? restore(Object? incoming, Object? local) {
    if (!hasLocalRecovery(local)) return incoming;
    final restored = _document(incoming);
    if (restored == null) return local;
    final original = _image(local)!;
    final image = _image(restored);
    final merged = {
      ...?image,
      'apiKey': original['apiKey'],
      if (original.containsKey('endpoint')) 'endpoint': original['endpoint'],
    };
    if (!original.containsKey('endpoint')) merged.remove('endpoint');
    final result = {...restored, 'xai': merged};
    return incoming is String ? jsonEncode(result) : result;
  }

  static Object? Function(Object?) exportScrubber(Object? imageSettings) {
    final raw = _image(imageSettings)?['apiKey'];
    if (raw is! String || raw.trim().isEmpty) return (value) => value;
    final policy = SecretRedactor(
      knownSecrets: {raw, raw.trim()},
      maxInputLength: 33554432,
      maxOutputLength: 33554432,
    );
    bool public(String value) =>
        ImageOpenRouterDestinations.knownSecretFreeValue(policy, value);

    Object? scrub(Object? value, int depth) {
      if (depth == 64) return null;
      if (value is Map) {
        return {
          for (final entry in value.entries)
            if (entry.key is String && public(entry.key as String))
              entry.key: scrub(entry.value, depth + 1),
        };
      }
      if (value is List) {
        return [for (final item in value) scrub(item, depth + 1)];
      }
      if (value is! String) return value;
      final text = value.trimLeft();
      if (text.startsWith('{') ||
          text.startsWith('[') ||
          text.startsWith('"')) {
        try {
          final decoded = jsonDecode(value);
          final cleaned = jsonEncode(scrub(decoded, depth + 1));
          if (cleaned == jsonEncode(decoded) && public(value)) return value;
          return public(cleaned) ? cleaned : '';
        } on FormatException {
          // Non-JSON text still gets the original whole-value check.
        }
      }
      return public(value) ? value : '';
    }

    return (value) => scrub(value, 0);
  }
}
