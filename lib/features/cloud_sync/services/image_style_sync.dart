import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../image_gen/image_gen_models.dart';
import '../cloud_adapter.dart';
import '../sync_models.dart';

/// Kept outside manifest.json so older clients cannot drop it on push.
class ImageStyleSync {
  static const path = '$cloudBase/image_styles_v1.json';

  static Map<String, String> _style(ImageStyle style) => {
    'id': style.id,
    'name': style.name,
    'value': style.value,
  };

  static String _hash(ImageStyle style) =>
      sha256.convert(utf8.encode(jsonEncode(_style(style)))).toString();

  static List<ImageStyle> merge(
    List<ImageStyle> local,
    List<ImageStyle> cloud,
    Map<String, String> baseline,
  ) {
    final here = {for (final style in local) style.id: style};
    final there = {for (final style in cloud) style.id: style};
    final merged = <String, ImageStyle>{};
    for (final id in {...there.keys, ...here.keys}) {
      final a = here[id];
      final b = there[id];
      final base = baseline[id];
      if (a == b || (a != null && _hash(a) == base)) {
        if (b != null) merged[id] = b;
      } else if (b != null && _hash(b) == base) {
        if (a != null) merged[id] = a;
      } else if (a == null || b == null) {
        // New styles and edits win over absence/deletion, unless unchanged
        // relative to the last common version (handled above).
        merged[id] = (a ?? b)!;
      } else {
        // Preserve both independent edits and keep the cloud entry's stable ID.
        merged[id] = b;
        final copyId = 'style-conflict-${_hash(a)}';
        if (!here.containsKey(copyId) && !there.containsKey(copyId)) {
          merged[copyId] = a.copyWith(id: copyId, name: '${a.name} (conflict)');
        }
      }
    }
    return merged.values.toList();
  }

  static Future<void> run({
    required CloudAdapter adapter,
    required bool push,
    required List<ImageStyle> local,
    required Map<String, String> Function(String) readBaseline,
    required Future<void> Function(
      List<ImageStyle>,
      String,
      Map<String, String>,
    )
    apply,
    required void Function() checkCurrent,
    required bool Function(String) isPublic,
  }) async {
    Future<String?> download() async {
      checkCurrent();
      try {
        return await adapter.download(path);
      } on CloudFileNotFoundException {
        return null;
      } finally {
        checkCurrent();
      }
    }

    final raw = await download();
    if (raw == null && (!push || local.isEmpty)) return;
    final (id, remote) = raw == null
        ? (_newId(), <ImageStyle>[])
        : _decode(raw);
    final baseline = raw == null ? const <String, String>{} : readBaseline(id);
    final merged = merge(local, remote, baseline);
    if (![
      ...remote,
      ...merged,
    ].every((s) => [s.id, s.name, s.value].every(isPublic))) {
      throw StateError('Image style sync blocked: private text');
    }
    if (push && !listEquals(merged, remote)) {
      if (await download() != raw) {
        throw StateError('Cloud image styles changed during sync; try again');
      }
      checkCurrent();
      if (!merged.every((s) => [s.id, s.name, s.value].every(isPublic))) {
        throw StateError('Image style sync blocked: private text');
      }
      await adapter.upload(
        path,
        jsonEncode({
          'version': 1,
          'libraryId': id,
          'styles': merged.map(_style).toList(),
        }),
      );
      checkCurrent();
    }
    // Also check the local preimage when no import is needed, before accepting
    // a baseline. A simultaneous local edit must remain visible on retry.
    checkCurrent();
    final accepted = push ? merged : remote;
    await apply(merged, id, {
      for (final style in accepted) style.id: _hash(style),
    });
  }

  static String _newId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(18, (_) => random.nextInt(256)));
  }

  static (String, List<ImageStyle>) _decode(String raw) {
    try {
      final root = jsonDecode(raw);
      if (root is! Map || root['version'] != 1) throw const FormatException();
      final id = root['libraryId'];
      final entries = root['styles'];
      if (id is! String ||
          !RegExp(r'^[\w-]{24}$').hasMatch(id) ||
          entries is! List) {
        throw const FormatException();
      }
      final seen = <String>{};
      return (id, [for (final entry in entries) _decodeStyle(entry, seen)]);
    } catch (_) {
      throw const FormatException('Invalid cloud image style library');
    }
  }

  static ImageStyle _decodeStyle(dynamic entry, Set<String> seen) {
    if (entry is! Map) throw const FormatException();
    final id = entry['id'];
    final name = entry['name'];
    final value = entry['value'];
    if (id is! String ||
        id.isEmpty ||
        !seen.add(id) ||
        name is! String ||
        value is! String) {
      throw const FormatException();
    }
    return ImageStyle(id: id, name: name, value: value);
  }
}
