import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'json_repair.dart';
import '../models/character_knowledge_fact.dart';
import '../models/studio_ledger_export.dart';
import 'game_time.dart';
import 'ledger/ledger_clock_normalization.dart';

// ─────────────────────────────────────────────────────────────────────────────
// StudioLedgerExportParser
//
// Extracts and validates the <glaze_memory_export> JSON block from the raw
// Studio Ledger LLM response (which also contains a <studio_ledger> visible
// block). Returns null when the block is absent, malformed, or wholly invalid.
//
// Validation rules: ledger output is treated as untrusted model output until
// parsed and validated. Reject unknown operations, unknown namespace prefixes,
// malformed JSON, future facts,
// completion of user actions/choices/threats/plans/offers without evidence in
// accepted chat. Skip locked fields. Ignore empty exports. Quarantine bad
// exports as diagnostics only.
//   - Reject unknown op codes.
//   - Reject unknown namespace prefixes.
//   - Reject malformed JSON.
//   - Skip locked fields (done at write-time by TrackerRepo).
//   - Ignore empty exports (no ops AND no knowledge facts).
//   - Quarantine bad exports, return null.
// ─────────────────────────────────────────────────────────────────────────────

/// Allowed namespace prefixes for op keys.
const Set<String> kAllowedNamespacePrefixes = {
  'npc:',
  'relationship:',
  'arc:',
  'world:',
  'scene.',
};

/// Allowed op codes.
const Set<String> kAllowedOpCodes = {'set', 'delete'};

/// Allowed event-state tokens (empty string = unset, allowed).
const Set<String> kAllowedEventStates = {
  '',
  'planned',
  'suggested',
  'threatened',
  'attempted',
  'completed',
  'failed',
  'cancelled',
  'unknown',
};

/// Result of parsing a Studio Ledger LLM response.
class LedgerParseResult {
  /// The validated export. Null when absent or wholly invalid.
  final StudioLedgerExport? export;

  /// The raw visible `studio_ledger` block text (may be empty if absent).
  final String visibleLedger;

  /// Human-readable rejection reason, for diagnostics.
  final String? rejectionReason;

  /// Machine-readable failure class used by the service to decide whether a
  /// single formatting repair is safe. Semantic rejections are never retried.
  final LedgerParseFailure failure;

  /// Operations dropped by validation, as `key: reason` entries. Populated
  /// even when the surviving export is returned, so a partially discarded
  /// response can be diagnosed after the fact.
  final List<String> rejectedOps;

  const LedgerParseResult({
    this.export,
    required this.visibleLedger,
    this.rejectionReason,
    this.failure = LedgerParseFailure.none,
    this.rejectedOps = const [],
  });

  bool get hasExport => export != null;
  bool get wasRejected => rejectionReason != null;
}

enum LedgerParseFailure {
  none,
  missingExport,
  incompleteJson,
  malformedJson,
  semanticSchema,
  emptyExport;

  bool get isRepairable => this == incompleteJson || this == malformedJson;
}

enum LedgerClockWriteMode { validateTurn, rejectAll }

final class LedgerClockPolicy {
  const LedgerClockPolicy.turn({required this.current})
    : mode = LedgerClockWriteMode.validateTurn;

  const LedgerClockPolicy.reconciliation()
    : mode = LedgerClockWriteMode.rejectAll,
      current = const GameTimeState();

  final LedgerClockWriteMode mode;
  final GameTimeState current;
}

/// Parses and validates the Studio Ledger LLM output.
///
/// Stateless — all methods are pure functions over the raw LLM text.
class StudioLedgerExportParser {
  const StudioLedgerExportParser();

  /// Parse the full LLM [rawOutput] and return a [LedgerParseResult].
  ///
  /// - Extracts the `<studio_ledger>…</studio_ledger>` visible block.
  /// - Extracts the `<glaze_memory_export>…</glaze_memory_export>` JSON block.
  /// - Validates the export (see class-level docs).
  /// - Returns null export + rejectionReason when invalid.
  LedgerParseResult parse(
    String rawOutput, {
    String focalUserName = '',
    LedgerClockPolicy? clockPolicy,
    Map<String, String> entityIdentityRegistry = const {},
  }) {
    final visibleLedger = _extractBlock(rawOutput, 'studio_ledger');
    final exportBlock = _findBlock(rawOutput, 'glaze_memory_export');
    final exportRaw = exportBlock.content;

    if (!exportBlock.hasOpeningTag) {
      return LedgerParseResult(
        visibleLedger: visibleLedger,
        rejectionReason: 'no <glaze_memory_export> block found',
        failure: LedgerParseFailure.missingExport,
      );
    }
    if (!exportBlock.hasClosingTag) {
      return LedgerParseResult(
        visibleLedger: visibleLedger,
        rejectionReason: 'incomplete <glaze_memory_export> block',
        failure: LedgerParseFailure.incompleteJson,
      );
    }
    if (exportRaw.isEmpty) {
      return LedgerParseResult(
        visibleLedger: visibleLedger,
        rejectionReason: 'export block does not contain a JSON object',
        failure: LedgerParseFailure.malformedJson,
      );
    }

    StudioLedgerExport export;
    try {
      final jsonRaw = extractJsonObject(exportRaw);
      if (jsonRaw == null) {
        return LedgerParseResult(
          visibleLedger: visibleLedger,
          rejectionReason: 'export block does not contain a JSON object',
          failure: _looksIncompleteJson(exportRaw)
              ? LedgerParseFailure.incompleteJson
              : LedgerParseFailure.malformedJson,
        );
      }
      final decoded = jsonDecode(repairJson(jsonRaw));
      if (decoded is! Map<String, dynamic>) {
        return LedgerParseResult(
          visibleLedger: visibleLedger,
          rejectionReason: 'export root is not a JSON object',
          failure: LedgerParseFailure.malformedJson,
        );
      }
      export = StudioLedgerExport.fromJson(_normalizeExportJson(decoded));
    } catch (e) {
      debugPrint('[StudioLedger] JSON parse error: $e');
      return LedgerParseResult(
        visibleLedger: visibleLedger,
        rejectionReason: 'malformed JSON: $e',
        failure: _looksIncompleteJson(exportRaw)
            ? LedgerParseFailure.incompleteJson
            : LedgerParseFailure.malformedJson,
      );
    }

    // Validate ops.
    final validatedOps = <LedgerOp>[];
    final rejectedOps = <String>[];
    var rejectedOnlyClockWritesByPolicy = false;
    var genericClockRejection = false;

    final duplicateFocus =
        export.ops.where((op) => op.key == 'scene.focus_npc').length > 1;
    for (final op in export.ops) {
      final reason = duplicateFocus && op.key == 'scene.focus_npc'
          ? 'ambiguous focus'
          : _validateOp(op, focalUserName: focalUserName);
      if (reason != null) {
        if (_isClockKey(op.key)) genericClockRejection = true;
        // Keep the verb: the same key can be legal for `set` and illegal for
        // `append_unique`, so the key alone does not identify the mistake.
        rejectedOps.add('${op.op} ${op.key}: $reason');
        debugPrint('[StudioLedger] rejected op ${op.op} ${op.key}: $reason');
      } else {
        validatedOps.add(
          _isClockKey(op.key) ? LedgerClockNormalization.normalizeOp(op) : op,
        );
      }
    }

    if (clockPolicy != null) {
      final clockOps = validatedOps.where((op) => _isClockKey(op.key)).toList();
      final clockReason = _validateClockPatch(clockOps, clockPolicy);
      final clockRejections = [
        if (clockReason != null)
          for (final op in clockOps) '${op.op} ${op.key}: $clockReason',
      ];
      if (genericClockRejection || clockRejections.isNotEmpty) {
        rejectedOnlyClockWritesByPolicy = clockOps.length == export.ops.length;
        validatedOps.removeWhere((op) => _isClockKey(op.key));
        rejectedOps
          ..addAll(clockRejections)
          ..addAll(
            clockOps
                .where(
                  (op) => !clockRejections.any(
                    (rejection) => rejection.startsWith('${op.op} ${op.key}:'),
                  ),
                )
                .map(
                  (op) =>
                      '${op.op} ${op.key}: clock updates are applied atomically',
                ),
          );
      }
    }

    if (rejectedOps.isNotEmpty) {
      debugPrint(
        '[StudioLedger] ${rejectedOps.length} ops rejected out of '
        '${export.ops.length}',
      );
    }

    final validatedFacts = _validateKnowledgeFacts(
      export.knowledgeFacts,
      focalUserName: focalUserName,
      entityIdentityRegistry: entityIdentityRegistry,
    );

    // Ignore completely empty exports.
    final isEmpty = validatedOps.isEmpty && validatedFacts.isEmpty;
    // An unusable focus decision is an omission, including on focus-only turns.
    final onlyFocus =
        export.ops.isNotEmpty &&
        export.ops.every((op) => op.key == 'scene.focus_npc');
    if (isEmpty && !rejectedOnlyClockWritesByPolicy && !onlyFocus) {
      return LedgerParseResult(
        visibleLedger: visibleLedger,
        rejectionReason: rejectedOps.isNotEmpty
            ? 'all ops rejected, no knowledge facts'
            : 'empty export (no ops or knowledge facts)',
        failure: rejectedOps.isNotEmpty
            ? LedgerParseFailure.semanticSchema
            : LedgerParseFailure.emptyExport,
        rejectedOps: rejectedOps,
      );
    }

    final validatedExport = export.copyWith(
      ops: validatedOps,
      knowledgeFacts: validatedFacts,
    );
    return LedgerParseResult(
      export: validatedExport,
      visibleLedger: visibleLedger,
      rejectedOps: rejectedOps,
    );
  }

  // ── Extraction ─────────────────────────────────────────────────────────────

  /// Extract the inner text of `<[tag]>…</[tag]>` from [source].
  /// Returns an empty string when not found.
  ///
  /// When the opening tag is found but the closing tag is missing (common when
  /// the LLM response is truncated by max_tokens), returns everything after
  /// the opening tag to the end of the source — the downstream JSON repair +
  /// brace extraction can still recover a partial export.
  String _extractBlock(String source, String tag) {
    return _findBlock(source, tag).content;
  }

  ({String content, bool hasOpeningTag, bool hasClosingTag}) _findBlock(
    String source,
    String tag,
  ) {
    final open = '<$tag>';
    final close = '</$tag>';
    final start = source.indexOf(open);
    if (start < 0) {
      return (content: '', hasOpeningTag: false, hasClosingTag: false);
    }
    final contentStart = start + open.length;
    final end = source.indexOf(close, contentStart);
    if (end < 0) {
      return (
        content: source.substring(contentStart).trim(),
        hasOpeningTag: true,
        hasClosingTag: false,
      );
    }
    return (
      content: source.substring(contentStart, end).trim(),
      hasOpeningTag: true,
      hasClosingTag: true,
    );
  }

  bool _looksIncompleteJson(String source) {
    final start = source.indexOf('{');
    if (start < 0) return false;
    var depth = 0;
    var inString = false;
    var escaped = false;
    for (var i = start; i < source.length; i++) {
      final char = source[i];
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (char == r'\') {
          escaped = true;
        } else if (char == '"') {
          inString = false;
        }
      } else if (char == '"') {
        inString = true;
      } else if (char == '{' || char == '[') {
        depth++;
      } else if (char == '}' || char == ']') {
        depth--;
      }
    }
    return inString || depth > 0;
  }

  // ── LLM JSON normalization ────────────────────────────────────────────────

  /// Ledger output is produced by an LLM, so fields that are specified as
  /// strings sometimes arrive as lists or objects. Normalize those shapes before
  /// handing them to generated `fromJson` code so malformed optional diagnostics
  /// do not discard otherwise-valid ops.
  Map<String, dynamic> _normalizeExportJson(Map<String, dynamic> json) {
    return {
      'sceneState': _normalizeSceneState(json['sceneState']),
      'entities': _normalizeEntities(json['entities']),
      'arcState': _normalizeArcState(json['arcState']),
      'knowledgeFacts': _normalizeKnowledgeFacts(json['knowledgeFacts']),
      'ops': _normalizeOps(json['ops']),
    };
  }

  Map<String, dynamic>? _normalizeSceneState(dynamic value) {
    final map = _asMap(value);
    if (map == null) return null;
    return {
      'time': _stringValue(map['time']),
      'date': _stringValue(map['date']),
      'location': _stringValue(map['location']),
      'immediateThread': _stringValue(map['immediateThread']),
      'presentEntities': _normalizePresentEntities(map['presentEntities']),
      'activeTensions': _stringList(map['activeTensions']),
    };
  }

  List<Map<String, dynamic>> _normalizePresentEntities(dynamic value) {
    return _listItems(value)
        .map((item) {
          final map = _asMap(item);
          if (map == null) {
            return {
              'name': _stringValue(item),
              'status': 'present',
              'reason': '',
              'confidence': 'high',
            };
          }
          return {
            'name': _stringValue(map['name']),
            'status': _stringValue(map['status']).ifBlank('present'),
            'reason': _stringValue(map['reason']),
            'confidence': _stringValue(map['confidence']).ifBlank('high'),
          };
        })
        .where((item) => (item['name'] as String).isNotEmpty)
        .toList();
  }

  List<Map<String, dynamic>> _normalizeEntities(dynamic value) {
    return _listItems(value)
        .map((item) {
          final map = _asMap(item);
          if (map == null) {
            return {
              'name': _stringValue(item),
              'aliases': <String>[],
              'type': '',
              'relationshipToUser': '',
              'attitudeToUser': '',
              'knowledge': <String>[],
              'boundaries': <String>[],
              'cardOverrides': <String>[],
            };
          }
          return {
            'name': _stringValue(map['name']),
            'aliases': _stringList(map['aliases']),
            'type': _stringValue(map['type']),
            'relationshipToUser': _stringValue(map['relationshipToUser']),
            'attitudeToUser': _stringValue(map['attitudeToUser']),
            'knowledge': _stringList(map['knowledge']),
            'boundaries': _stringList(map['boundaries']),
            'cardOverrides': _stringList(map['cardOverrides']),
          };
        })
        .where((item) => (item['name'] as String).isNotEmpty)
        .toList();
  }

  List<Map<String, dynamic>> _normalizeArcState(dynamic value) {
    return _listItems(value)
        .map((item) {
          final map = _asMap(item);
          if (map == null) {
            final id = _stringValue(item);
            return {
              'id': id,
              'title': id,
              'status': 'seeded',
              'summary': '',
              'doNotReopen': false,
              'cardOverride': '',
              'entities': <String>[],
              'topics': <String>[],
            };
          }
          return {
            'id': _stringValue(map['id']),
            'title': _stringValue(map['title']),
            'status': _stringValue(map['status']).ifBlank('seeded'),
            'summary': _stringValue(map['summary']),
            'doNotReopen': _boolValue(map['doNotReopen']),
            'cardOverride': _stringValue(map['cardOverride']),
            'entities': _stringList(map['entities']),
            'topics': _stringList(map['topics']),
          };
        })
        .where((item) => (item['id'] as String).isNotEmpty)
        .toList();
  }

  List<Map<String, dynamic>> _normalizeKnowledgeFacts(dynamic value) {
    return _listItems(value).map((item) {
      final map = _asMap(item) ?? const <String, dynamic>{};
      return {
        'knowerKey': _stringValue(map['knowerKey']),
        'knowerName': _stringValue(map['knowerName']),
        'subjectKey': _stringValue(map['subjectKey']),
        'subjectName': _stringValue(map['subjectName']),
        'factClass': _stringValue(map['factClass']).ifBlank('knowledge'),
        'scopeKey': _stringValue(map['scopeKey']),
        'predicate': _stringValue(map['predicate']),
        'object': _stringValue(map['object']),
        'epistemicState': _stringValue(
          map['epistemicState'],
        ).ifBlank('observed'),
        'confidence': _doubleValue(map['confidence'], 0.5),
        'importance': _doubleValue(map['importance'], 0.5),
        'entities': _stringList(map['entities']),
        'topics': _stringList(map['topics']),
        'supersedesId': _nullableStringValue(map['supersedesId']),
      };
    }).toList();
  }

  List<Map<String, dynamic>> _normalizeOps(dynamic value) {
    return _listItems(value).map((item) {
      final map = _asMap(item);
      if (map == null) {
        return {
          'op': '',
          'key': '',
          'value': _stringValue(item),
          'evidence': '',
          'eventState': '',
        };
      }
      final key = _stringValue(map['key']);
      final rawValue = map['value'];
      final focus = key == 'scene.focus_npc';
      // Diagnostic coercion must not turn a clock array/object into a number.
      final value =
          (focus && rawValue is! String) ||
              (_isClockKey(key) && rawValue is! String && rawValue is! num)
          ? ''
          : _stringValue(rawValue);
      return {
        'op': _stringValue(map['op']),
        'key': key,
        'value': value,
        'evidence': focus && map['evidence'] is! String
            ? ''
            : _stringValue(map['evidence']),
        'eventState': _stringValue(map['eventState']),
      };
    }).toList();
  }

  Map<String, dynamic>? _asMap(dynamic value) {
    if (value is! Map) return null;
    return value.map((key, value) => MapEntry(key.toString(), value));
  }

  List<dynamic> _listItems(dynamic value) {
    if (value is List) return value;
    if (value == null) return const [];
    return [value];
  }

  List<String> _stringList(dynamic value) {
    return _listItems(
      value,
    ).map(_stringValue).where((item) => item.trim().isNotEmpty).toList();
  }

  String _stringValue(dynamic value) {
    if (value == null) return '';
    if (value is String) return value.trim();
    if (value is num || value is bool) return value.toString();
    if (value is List) {
      return value
          .map(_stringValue)
          .where((item) => item.isNotEmpty)
          .join('; ');
    }
    if (value is Map) return jsonEncode(value);
    return value.toString().trim();
  }

  double _doubleValue(dynamic value, double fallback) {
    if (value is num) return value.toDouble();
    return double.tryParse(_stringValue(value)) ?? fallback;
  }

  String? _nullableStringValue(dynamic value) {
    final normalized = _stringValue(value);
    return normalized.isEmpty ? null : normalized;
  }

  bool _boolValue(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) return value.toLowerCase().trim() == 'true';
    return false;
  }

  // ── Validation ──────────────────────────────────────────────────────────────

  List<LedgerKnowledgeFact> _validateKnowledgeFacts(
    List<LedgerKnowledgeFact> facts, {
    String focalUserName = '',
    Map<String, String> entityIdentityRegistry = const {},
  }) {
    final accepted = <LedgerKnowledgeFact>[];
    final seen = <String>{};
    for (final fact in facts) {
      final canonical = _canonicalizeFactIdentity(fact, entityIdentityRegistry);
      if (canonical == null) {
        debugPrint(
          '[StudioLedger] rejected knowledge fact: unresolved or ambiguous '
          'entity identity',
        );
        continue;
      }
      final normalized = canonical.copyWith(
        confidence: fact.confidence.clamp(0, 1).toDouble(),
        importance: fact.importance.clamp(0, 1).toDouble(),
      );
      final reason = _validateKnowledgeFact(
        normalized,
        focalUserName: focalUserName,
      );
      if (reason != null) {
        debugPrint('[StudioLedger] rejected knowledge fact: $reason');
        continue;
      }
      final dedupeKey = [
        normalized.knowerKey,
        normalized.subjectKey,
        normalized.factClass,
        normalized.scopeKey,
        normalized.predicate,
        normalized.object,
        normalized.epistemicState,
      ].join('\u0000');
      if (seen.add(dedupeKey)) accepted.add(normalized);
    }
    return accepted;
  }

  LedgerKnowledgeFact? _canonicalizeFactIdentity(
    LedgerKnowledgeFact fact,
    Map<String, String> registry,
  ) {
    final knowerKey = _canonicalEntityKey(
      rawKey: fact.knowerKey,
      displayName: fact.knowerName,
      registry: registry,
    );
    final subjectKey = _canonicalEntityKey(
      rawKey: fact.subjectKey,
      displayName: fact.subjectName,
      registry: registry,
    );
    if (knowerKey == null || subjectKey == null) return null;
    return fact.copyWith(knowerKey: knowerKey, subjectKey: subjectKey);
  }

  String? _canonicalEntityKey({
    required String rawKey,
    required String displayName,
    required Map<String, String> registry,
  }) {
    final normalizedName = _normalizedEntityName(displayName);
    if (normalizedName.isEmpty) {
      return _isSafeLegacyEntityKey(rawKey) ? rawKey : null;
    }
    final generatedKey = _entityKeyFromName(displayName);
    if (generatedKey == null) return null;

    final generatedOwner = registry[generatedKey];
    if (generatedOwner != null &&
        _normalizedEntityName(generatedOwner) != normalizedName) {
      return null;
    }

    final matchingKeys = registry.entries
        .where((entry) => _normalizedEntityName(entry.value) == normalizedName)
        .map((entry) => entry.key)
        .where(_isValidEntityKey)
        .toSet();

    if (rawKey == generatedKey) return generatedKey;
    if (matchingKeys.length > 1 &&
        matchingKeys.contains(rawKey) &&
        (rawKey.startsWith('${generatedKey}_') ||
            rawKey.startsWith('$generatedKey:'))) {
      // Explicitly disambiguated same-name identities must not collapse into
      // the unsuffixed identity merely because their display names match.
      return rawKey;
    }
    // The display-name-derived key is deterministic and wins over historical
    // model typos when it has already appeared for this exact identity.
    if (matchingKeys.contains(generatedKey)) return generatedKey;
    if (matchingKeys.length == 1) {
      final knownKey = matchingKeys.single;
      if (_isAsciiEntityKey(knownKey) ||
          knownKey.startsWith('${generatedKey}_') ||
          knownKey.startsWith('$generatedKey:')) {
        return knownKey;
      }
      return generatedKey;
    }
    if (matchingKeys.length > 1) return null;

    // A new identity receives a Unicode-safe key derived from its exact name.
    // No transliteration or fuzzy matching is used.
    return generatedKey;
  }

  String _normalizedEntityName(String value) => value
      .trim()
      .toLowerCase()
      .replaceAll('ё', 'е')
      .replaceAll(RegExp(r'\s+', unicode: true), ' ');

  String? _entityKeyFromName(String value) {
    final body = value
        .trim()
        .toLowerCase()
        .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), '_')
        .replaceAll(RegExp(r'_+'), '_')
        .replaceAll(RegExp(r'^_|_$'), '');
    if (body.isEmpty) return null;
    final key = 'entity:$body';
    return _isValidEntityKey(key) ? key : null;
  }

  bool _isValidEntityKey(String key) =>
      key.length <= 160 &&
      RegExp(r'^entity:[\p{L}\p{N}_:-]+$', unicode: true).hasMatch(key);

  bool _isAsciiEntityKey(String key) =>
      RegExp(r'^entity:[a-z0-9_:-]+$').hasMatch(key);

  bool _isSafeLegacyEntityKey(String key) {
    if (key.isEmpty || key.length > 160) return false;
    final structurallyValid =
        _isValidEntityKey(key) || RegExp(r'^[a-z0-9_:-]+$').hasMatch(key);
    if (!structurallyValid) return false;
    final body = key.startsWith('entity:') ? key.substring(7) : key;
    final hasLatin = RegExp(r'[a-z]', caseSensitive: false).hasMatch(body);
    final hasCyrillic = RegExp(
      r'[\u0400-\u04FF]',
      unicode: true,
    ).hasMatch(body);
    return !(hasLatin && hasCyrillic);
  }

  String? _validateKnowledgeFact(
    LedgerKnowledgeFact fact, {
    String focalUserName = '',
  }) {
    if (fact.knowerKey.isEmpty || fact.subjectKey.isEmpty) {
      return 'missing knowerKey or subjectKey';
    }
    if (fact.predicate.isEmpty || fact.object.isEmpty) {
      return 'missing predicate or object';
    }
    if (fact.predicate.length > 120 || fact.scopeKey.length > 160) {
      return 'field exceeds length limit';
    }
    if (!CharacterKnowledgeFactClass.values.any(
      (value) => value.wireName == fact.factClass,
    )) {
      return 'unknown factClass "${fact.factClass}"';
    }
    if (!CharacterKnowledgeEpistemicState.values.any(
      (value) => value.wireName == fact.epistemicState,
    )) {
      return 'unknown epistemicState "${fact.epistemicState}"';
    }
    if (_isFocalUserIdentity(fact.knowerKey, focalUserName) &&
        (fact.factClass != CharacterKnowledgeFactClass.knowledge.wireName ||
            !const {
              'observed',
              'heard_claim',
              'confirmed',
            }.contains(fact.epistemicState))) {
      return 'focal-user knowledge must be explicit observed/heard/confirmed access';
    }
    return null;
  }

  /// Returns a rejection reason string, or null when the op is valid.
  String? _validateOp(LedgerOp op, {String focalUserName = ''}) {
    // Unknown op code.
    if (!kAllowedOpCodes.contains(op.op)) {
      return 'unknown op code "${op.op}"';
    }

    // Unknown namespace.
    final hasValidNs = kAllowedNamespacePrefixes.any(
      (prefix) => op.key.startsWith(prefix),
    );
    if (!hasValidNs) {
      return 'unknown namespace in key "${op.key}"';
    }

    // Key must be non-empty and have a sub-key after the prefix.
    if (op.key.trim().isEmpty) {
      return 'empty key';
    }

    final keyReason = _validateCurrentStateKey(op.key);
    if (keyReason != null) return keyReason;
    if (_isFocalUserStateKey(op.key, focalUserName)) {
      return 'model-owned focal-user state is not allowed';
    }
    if (op.key == 'scene.focus_npc' &&
        op.op == 'set' &&
        (_isFocalUserIdentity(op.value, focalUserName) ||
            op.value.contains(RegExp(r'[,;\r\n]')) ||
            op.evidence.trim().isEmpty ||
            (op.eventState.isNotEmpty && op.eventState != 'completed'))) {
      return 'focus requires one evidenced current NPC';
    }

    // For set: value must not be empty and must remain a compact current value.
    if (op.op != 'delete' && op.value.trim().isEmpty) {
      return 'empty value for op "${op.op}"';
    }
    if (op.value.length > 1200) {
      return 'current-state value exceeds 1200 characters';
    }

    // Unknown event state.
    if (!kAllowedEventStates.contains(op.eventState)) {
      return 'unknown eventState "${op.eventState}"';
    }

    return null;
  }

  bool _isClockKey(String key) =>
      key == GameTimeState.timeKey ||
      key == GameTimeState.dateKey ||
      key == GameTimeState.dayKey;

  /// The model estimates elapsed time. This guard validates the resulting
  /// clock tuple only; it does not require lexical evidence or cap the advance.
  /// Valid numeric op values are canonicalized before reaching this guard.
  String? _validateClockPatch(List<LedgerOp> ops, LedgerClockPolicy policy) {
    if (ops.isEmpty) return null;
    if (policy.mode == LedgerClockWriteMode.rejectAll) {
      return 'reconciliation cannot rewrite the game clock';
    }
    if (policy.current.format() == null) {
      return 'automatic clock updates require a complete current clock';
    }
    final byKey = <String, String>{};
    for (final op in ops) {
      if (op.op == 'delete') return 'the game clock cannot be deleted';
      if (byKey.containsKey(op.key)) {
        return 'duplicate clock component ${op.key}';
      }
      byKey[op.key] = op.value.trim();
    }
    final current = policy.current;
    final time = byKey[GameTimeState.timeKey] ?? current.time!;
    final date = byKey[GameTimeState.dateKey] ?? current.date!;
    final day = byKey[GameTimeState.dayKey] ?? '${current.day!}';
    final proposed = GameTimeState.parse(time: time, date: date, day: day);
    if (proposed.time == null || proposed.time != time) {
      return 'world:time must be canonical 24-hour HH:MM';
    }
    if (proposed.date == null || proposed.date != date) {
      return 'world:date must be canonical DD.MM.YYYY';
    }
    if (proposed.day == null || '${proposed.day}' != day) {
      return 'world:day must be a non-negative integer';
    }
    final currentDate = _parseDate(current.date);
    final proposedDate = _parseDate(proposed.date);
    if (currentDate == null || proposedDate == null) {
      return 'the game clock requires a valid calendar date';
    }
    final dayDelta = proposed.day! - current.day!;
    if (dayDelta < 0) {
      return 'world:day cannot move backward';
    }
    if (proposedDate.difference(currentDate).inDays != dayDelta) {
      return 'world:date and world:day must advance by the same number of days';
    }
    final delta =
        _minutesOfDay(proposed.time!) -
        _minutesOfDay(current.time!) +
        dayDelta * 24 * 60;
    if (delta < 0) {
      return 'world:time cannot move backward without a consistent day rollover';
    }
    return null;
  }

  int _minutesOfDay(String value) {
    final parts = value.split(':');
    return int.parse(parts[0]) * 60 + int.parse(parts[1]);
  }

  DateTime? _parseDate(String? value) {
    if (value == null) return null;
    final parts = value.split('.');
    if (parts.length != 3) return null;
    final day = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    final year = int.tryParse(parts[2]);
    if (day == null || month == null || year == null) return null;
    final date = DateTime.utc(year, month, day);
    return date.day == day && date.month == month && date.year == year
        ? date
        : null;
  }

  bool _isFocalUserStateKey(String key, String focalUserName) {
    if (key.startsWith('npc:')) {
      final match = RegExp(r'^npc:([^.:][^.]*?)\.').firstMatch(key);
      return match != null &&
          _isFocalUserIdentity(match.group(1)!, focalUserName);
    }
    if (key.startsWith('arc:')) {
      final match = RegExp(r'^arc:([^.:][^.]*?)\.').firstMatch(key);
      return match != null &&
          _isFocalUserIdentity(match.group(1)!, focalUserName);
    }
    return false;
  }

  bool _isFocalUserIdentity(String value, String focalUserName) {
    final normalized = _normalizedIdentity(value);
    final focal = _normalizedIdentity(focalUserName);
    return normalized.isNotEmpty &&
        (normalized == focal || normalized == '{{user}}');
  }

  String _normalizedIdentity(String value) {
    final normalized = value.trim().toLowerCase();
    return normalized.startsWith('entity:')
        ? normalized.substring('entity:'.length)
        : normalized;
  }

  String? _validateCurrentStateKey(String key) {
    if (key.startsWith('npc:')) {
      final match = RegExp(r'^npc:([^.:][^.]*?)\.([a-z_]+)$').firstMatch(key);
      if (match == null) return 'malformed npc key "$key"';
      const fields = {
        'relationship_to_user',
        'attitude_to_user',
        'trust_to_user',
        'boundaries',
        'card_overrides',
        'location',
        'current_emotional_residue',
        'current_goal',
        'persistent_condition',
      };
      if (!fields.contains(match.group(2))) {
        return 'non-current or unknown npc field "${match.group(2)}"';
      }
    } else if (key.startsWith('relationship:')) {
      final match = RegExp(
        r'^relationship:([^.:][^:]*):([^.:][^.]*?)\.([a-z_]+)$',
      ).firstMatch(key);
      if (match == null) return 'malformed relationship key "$key"';
      const fields = {
        'trust',
        'status',
        'relationship',
        'attitude',
        'boundaries',
        'card_override',
      };
      if (!fields.contains(match.group(3))) {
        return 'non-current or unknown relationship field "${match.group(3)}"';
      }
    } else if (key.startsWith('arc:')) {
      if (!RegExp(
        r'^arc:([^.:][^.]*?)\.(status|title|summary|do_not_reopen|card_override)$',
      ).hasMatch(key)) {
        return 'malformed or unknown arc key "$key"';
      }
    } else if (key.startsWith('world:')) {
      if (!RegExp(
        r'^world:(location|time|date|day|active_threats|current_conditions)$',
      ).hasMatch(key)) {
        return 'unknown world key "$key"';
      }
    } else if (key.startsWith('scene.')) {
      if (!RegExp(
        r'^scene\.(present_entities|focus_npc|absent_backstory_entities|immediate_thread|active_tensions)$',
      ).hasMatch(key)) {
        return 'unknown scene key "$key"';
      }
    }
    return null;
  }
}

extension _LedgerStringFallback on String {
  String ifBlank(String fallback) => trim().isEmpty ? fallback : this;
}
