part of 'source_navigation.dart';

// Bounded wire encoding and Unicode spans. The engine owns approval, disclosure
// accounting, and when each helper is called.

bool _validScalars(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= text.length) return false;
      final low = text.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

Object? _freeze(Object? value) {
  var nodes = 0;
  Object? copy(Object? node, int depth) {
    if (++nodes > Limits.nodes || depth > Limits.depth) {
      throw const _Failure('oversized');
    }
    if (node is Map) {
      if (node.length > Limits.collection) throw const _Failure('oversized');
      return Map<String, Object?>.unmodifiable(
        node.map((key, value) {
          if (key is! String) throw const _Failure('unavailable');
          return MapEntry(key, copy(value, depth + 1));
        }),
      );
    }
    if (node is List) {
      if (node.length > Limits.collection) throw const _Failure('oversized');
      return List<Object?>.unmodifiable(node.map((v) => copy(v, depth + 1)));
    }
    if (node == null || node is String || node is bool || node is num) {
      return node;
    }
    throw const _Failure('unavailable');
  }

  return copy(value, 0);
}

int _validateTree(
  Object? value, {
  required bool authored,
  required int byteLimit,
  bool wire = false,
  List<Object> ownedBodies = const [],
}) {
  var nodes = 0;
  var bytes = 0;
  void visit(Object? node, int depth, bool body) {
    if (ownedBodies.any((original) => identical(original, node))) body = true;
    if (++nodes > Limits.nodes || depth > Limits.depth) {
      throw const _Failure('oversized');
    }
    if (node is String) {
      if (node.length > byteLimit ||
          (!body && node.length > Limits.metadataBytes)) {
        throw const _Failure('oversized');
      }
      if (!_validScalars(node)) throw const _Failure('unavailable');
      final length = utf8.encode(node).length;
      if (!body && length > Limits.metadataBytes) {
        throw const _Failure('oversized');
      }
      bytes += length;
    } else if (node is Map) {
      if (node.length > Limits.collection) throw const _Failure('oversized');
      for (final entry in node.entries) {
        if (entry.key is! String) throw const _Failure('unavailable');
        visit(entry.key, depth + 1, false);
        visit(
          entry.value,
          depth + 1,
          body ||
              (wire &&
                  depth == 2 &&
                  (entry.key == 'payload' || entry.key == 'excerpt')),
        );
      }
    } else if (node is List) {
      if (node.length > Limits.collection) throw const _Failure('oversized');
      for (final item in node) {
        visit(item, depth + 1, body);
      }
    } else if (node is num) {
      if (!node.isFinite) throw const _Failure('unavailable');
      bytes += 24;
    } else if (node == null || node is bool) {
      bytes += 5;
    } else {
      throw const _Failure('unavailable');
    }
    if (bytes > byteLimit) throw const _Failure('oversized');
  }

  visit(value, 0, authored);
  return bytes;
}

String _encodeWire(Map<String, Object?> wire) {
  _validateTree(wire, authored: false, byteLimit: Limits.wireBytes, wire: true);
  final json = jsonEncode(wire);
  if (utf8.encode(json).length > Limits.wireBytes) {
    throw const _Failure('oversized');
  }
  return json;
}

String _encodeEnvelope(ProjectedWire wrapped, WireCandidate candidate) {
  var occurrences = 0;
  var nodes = 0;
  void find(Object? node, int depth) {
    if (++nodes > Limits.nodes || depth > Limits.depth) {
      throw const _Failure('oversized');
    }
    if (identical(node, candidate.wire) || identical(node, candidate.encoded)) {
      occurrences++;
      return;
    }
    if (node is Map) {
      if (node.length > Limits.collection) throw const _Failure('oversized');
      for (final value in node.values) {
        find(value, depth + 1);
      }
    } else if (node is List) {
      if (node.length > Limits.collection) throw const _Failure('oversized');
      for (final value in node) {
        find(value, depth + 1);
      }
    }
  }

  find(wrapped.fullResult, 0);
  if (occurrences != 1) throw const _Failure('invalidCustody');
  _validateTree(
    wrapped.fullResult,
    authored: false,
    byteLimit: Limits.wireBytes,
    ownedBodies: [candidate.wire, candidate.encoded],
  );
  final encoded = jsonEncode(wrapped.fullResult);
  if (utf8.encode(encoded).length > Limits.wireBytes) {
    throw const _Failure('oversized');
  }
  return encoded;
}

bool _sameShape(Object? raw, Object? projected) {
  if (raw is String) return projected is String;
  if (raw is Map) {
    return projected is Map &&
        raw.length == projected.length &&
        raw.keys.every(
          (key) =>
              projected.containsKey(key) &&
              _sameShape(raw[key], projected[key]),
        );
  }
  if (raw is List) {
    return projected is List &&
        raw.length == projected.length &&
        List.generate(
          raw.length,
          (i) => i,
        ).every((i) => _sameShape(raw[i], projected[i]));
  }
  return raw == projected;
}

int _scalarOffset(String text, int utf16) {
  if (utf16 < 0 ||
      utf16 > text.length ||
      (utf16 < text.length &&
          text.codeUnitAt(utf16) >= 0xdc00 &&
          text.codeUnitAt(utf16) <= 0xdfff)) {
    throw const _Failure('unavailable');
  }
  return text.substring(0, utf16).runes.length;
}

class _Chunk {
  final String text;
  final int start;
  final int end;
  final int endUtf16;
  const _Chunk(this.text, this.start, this.end, this.endUtf16);
}

_Chunk _textChunk(String text, int offset) {
  final start = _scalarOffset(text, offset);
  var end = offset;
  var escaped = 2; // JSON quotes
  var escapedAgain = 2;
  var scalars = 0;
  while (end < text.length) {
    final unit = text.codeUnitAt(end);
    final width = unit >= 0xd800 && unit <= 0xdbff ? 2 : 1;
    final scalar = text.substring(end, end + width);
    final encoded = jsonEncode(scalar);
    final cost = utf8.encode(encoded).length - 2;
    final again =
        utf8
            .encode(jsonEncode(encoded.substring(1, encoded.length - 1)))
            .length -
        2;
    if (escaped + cost > Limits.partialEscapedBytes ||
        escapedAgain + again > Limits.partialEscapedBytes) {
      break;
    }
    escaped += cost;
    escapedAgain += again;
    end += width;
    scalars++;
  }
  if (end == offset && offset < text.length) throw const _Failure('oversized');
  return _Chunk(text.substring(offset, end), start, start + scalars, end);
}

_Chunk _excerpt(String text, int matchStart, int matchEnd) {
  final startScalar = _scalarOffset(text, matchStart);
  final endScalar = _scalarOffset(text, matchEnd);
  final scalars = text.runes.toList(growable: false);
  var start = max(0, startScalar - 64);
  var end = min(scalars.length, start + Limits.excerptScalars);
  if (end < endScalar) {
    end = endScalar;
    start = max(0, end - Limits.excerptScalars);
  }
  var excerpt = String.fromCharCodes(scalars.sublist(start, end));
  while (utf8.encode(excerpt).length > Limits.excerptBytes) {
    if (end > endScalar) {
      end--;
    } else if (start < startScalar) {
      start++;
    } else {
      throw const _Failure('oversized');
    }
    excerpt = String.fromCharCodes(scalars.sublist(start, end));
  }
  return _Chunk(excerpt, start, end, 0);
}
