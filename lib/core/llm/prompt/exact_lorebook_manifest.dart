import 'dart:collection';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../models/lorebook.dart';
import '../macro_engine.dart';

const _schemaVersion = 1;
const _sources = {'constant', 'keyword', 'vector'};
const _classifications = {
  'worldInfoBefore',
  'worldInfoAfter',
  'lorebooksMacro',
  'charScenario',
  'charPersonality',
  'charDescription',
};
const _positions = {..._classifications, 'matchGlobal'};

/// Variation-independent prompt inputs. The hashes deliberately distinguish the
/// preset snapshot from the fully assembled provider message list.
final class ExactLorebookPromptProvenance {
  const ExactLorebookPromptProvenance({
    required this.characterId,
    required this.presetSnapshotHash,
    this.personaId = '',
    this.sessionId = '',
  });

  final String characterId;
  final String personaId;
  final String sessionId;
  final String presetSnapshotHash;

  Map<String, dynamic> toJson() => _map({
    'characterId': characterId,
    'personaId': personaId,
    'presetSnapshotHash': presetSnapshotHash,
    'sessionId': sessionId,
  });

  factory ExactLorebookPromptProvenance.fromJson(Map<String, dynamic> json) =>
      ExactLorebookPromptProvenance(
        characterId: json['characterId'] as String? ?? '',
        personaId: json['personaId'] as String? ?? '',
        sessionId: json['sessionId'] as String? ?? '',
        // Compatibility-only reader; durable decoding rejects this legacy key.
        presetSnapshotHash:
            json['presetSnapshotHash'] as String? ??
            json['promptTemplateHash'] as String? ??
            '',
      );
}

final class ExactLorebookEffectiveCanonProvenance {
  const ExactLorebookEffectiveCanonProvenance({
    required this.revisionNumber,
    required this.revisionHash,
    this.cacheIdentity = '',
  });
  final int revisionNumber;
  final String revisionHash;
  final String cacheIdentity;
  Map<String, dynamic> toJson() => _map({
    'cacheIdentity': cacheIdentity,
    'revisionHash': revisionHash,
    'revisionNumber': revisionNumber,
  });
  factory ExactLorebookEffectiveCanonProvenance.fromJson(
    Map<String, dynamic> json,
  ) => ExactLorebookEffectiveCanonProvenance(
    revisionNumber: json['revisionNumber'] as int? ?? 0,
    revisionHash: json['revisionHash'] as String? ?? '',
    cacheIdentity: json['cacheIdentity'] as String? ?? '',
  );
}

/// A full canonical post-merge [LorebookEntry] snapshot plus its exact emitted
/// content. Callers cannot provide a reduced substitute for [entry].
final class ExactLorebookManifestEntry {
  ExactLorebookManifestEntry.fromMergedEntry({
    required LorebookEntry entry,
    required this.source,
    required this.classification,
    required this.injectionIndex,
    required this.renderedContent,
  }) : entry = entry,
       rawContent = entry.content;

  final LorebookEntry entry;
  final String source;
  final String classification;
  final int injectionIndex;
  final String rawContent;
  final String renderedContent;

  String get lorebookId => entry.lorebookId;
  String get entryId => entry.id;
  String get name => entry.comment.isNotEmpty ? entry.comment : entry.id;
  String get position => entry.position;
  int get order => entry.order;
  String get namespacedId =>
      '${Uri.encodeComponent(lorebookId)}:${Uri.encodeComponent(entryId)}';
  String get rawContentHash => _hash(rawContent);
  String get renderedContentHash => _hash(renderedContent);

  Map<String, dynamic> toJson() => _map({
    'classification': classification,
    'entry': entry.toJson(),
    'entryId': entryId,
    'injectionIndex': injectionIndex,
    'lorebookId': lorebookId,
    'name': name,
    'namespacedId': namespacedId,
    'order': order,
    'position': position,
    'rawContent': rawContent,
    'rawContentHash': rawContentHash,
    'renderedContent': renderedContent,
    'renderedContentHash': renderedContentHash,
    'source': source,
  });

  ExactLorebookManifestEntry withRenderedContent(String content) =>
      ExactLorebookManifestEntry.fromMergedEntry(
        entry: entry,
        source: source,
        classification: classification,
        injectionIndex: injectionIndex,
        renderedContent: content,
      );

  ExactLorebookManifestEntry withInjectionIndex(int index) =>
      ExactLorebookManifestEntry.fromMergedEntry(
        entry: entry,
        source: source,
        classification: classification,
        injectionIndex: index,
        renderedContent: renderedContent,
      );

  factory ExactLorebookManifestEntry.fromJson(Map<String, dynamic> json) {
    final entryJson = json['entry'];
    if (entryJson is! Map) {
      throw const FormatException('Missing entry snapshot');
    }
    final entry = LorebookEntry.fromJson(Map<String, dynamic>.from(entryJson));
    final result = ExactLorebookManifestEntry.fromMergedEntry(
      entry: entry,
      source: json['source'] as String? ?? '',
      classification: json['classification'] as String? ?? '',
      injectionIndex: json['injectionIndex'] as int? ?? -1,
      renderedContent: json['renderedContent'] as String? ?? '',
    );
    _checkHash(json, 'rawContentHash', result.rawContentHash);
    _checkHash(json, 'renderedContentHash', result.renderedContentHash);
    return result;
  }
}

/// Stored form of manifest entries. The entry snapshot with its raw and
/// rendered text repeats across generations of one chat, so a stored entry
/// keeps the light fields and names the heavy ones by content hash. The
/// functions are pure: where snapshots live is the caller's business.
abstract final class LorebookEntrySnapshotCodec {
  static const referenceKey = 'snapshot';
  static const heavyKeys = ['entry', 'rawContent', 'renderedContent'];

  /// Cheapest possible test that JSON may name a snapshot. It is only a
  /// prefilter: the decision is made on the decoded structure.
  static const referenceMarker = '"snapshot":"';

  /// Whether JSON may name a snapshot. A prefilter only: every decision is
  /// made on the decoded structure.
  static bool namesSnapshot(String json) => json.contains(referenceMarker);

  /// A decoded stored or logical JSON object.
  static Map<String, dynamic> decodeObject(String json) => _decode(json);

  /// Keys sorted recursively, exactly as the canonical manifest is written.
  static String canonical(Map<String, dynamic> value) =>
      jsonEncode(_canonicalize(value));

  static String hash(String canonicalJson) => _hash(canonicalJson);

  /// `(light entry, canonical heavy JSON)`, or null when nothing is heavy.
  static (Map<String, dynamic>, String)? split(Map<String, dynamic> entry) {
    final heavy = {
      for (final key in heavyKeys)
        if (entry.containsKey(key)) key: entry[key],
    };
    if (heavy.isEmpty) return null;
    final heavyJson = jsonEncode(_canonicalize(heavy));
    return (
      {
        for (final item in entry.entries)
          if (!heavyKeys.contains(item.key)) item.key: item.value,
        referenceKey: snapshotId(heavyJson),
      },
      heavyJson,
    );
  }

  static String snapshotId(String heavyJson) =>
      sha256.convert(utf8.encode(heavyJson)).toString();

  /// The logical entry: [light] without its reference, plus [heavy].
  static Map<String, dynamic> join(
    Map<String, dynamic> light,
    Map<String, dynamic> heavy,
  ) => {
    for (final item in light.entries)
      if (item.key != referenceKey) item.key: item.value,
    ...heavy,
  };

  /// A compact canonical manifest that expands to the content hashed by
  /// [hash], with the snapshots it names. Null when there is nothing to gain
  /// or the stored form would not reproduce that content.
  static ({String json, Map<String, String> snapshots})? compactManifest(
    String logicalJson,
    String hash,
  ) {
    // The storage trigger tells a compact row from a logical one by this
    // marker, so a logical payload that merely contains it stays logical.
    if (logicalJson.contains(referenceMarker)) return null;
    try {
      final logical = _decode(logicalJson);
      final entries = logical['entries'];
      if (entries is! List) return null;
      final snapshots = <String, String>{};
      final lightEntries = <Map<String, dynamic>>[];
      var heavy = false;
      for (final entry in entries) {
        if (entry is! Map) return null;
        final parts = split(Map<String, dynamic>.from(entry));
        if (parts == null) {
          lightEntries.add(Map<String, dynamic>.from(entry));
          continue;
        }
        heavy = true;
        snapshots[parts.$1[referenceKey] as String] = parts.$2;
        lightEntries.add(parts.$1);
      }
      if (!heavy) return null;
      final json = jsonEncode(_canonicalize({
        for (final item in logical.entries)
          if (item.key != 'entries') item.key: item.value,
        'entries': lightEntries,
      }));
      // The reader verifies this very hash: never store what it would reject.
      if (_hash(jsonEncode(_canonicalize(expandManifest(
            _decode(json),
            {for (final item in snapshots.entries) item.key: _decode(item.value)},
          )))) !=
          hash) {
        return null;
      }
      return (json: json, snapshots: snapshots);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// Snapshot ids a stored manifest names.
  static Set<String> manifestReferences(String storedJson) => {
        ...manifestReferenceList(storedJson).nonNulls,
      };

  /// The snapshot each entry of a stored manifest names, in entry order; null
  /// for an entry kept whole.
  static List<String?> manifestReferenceList(String storedJson) {
    final entries = _decode(storedJson)['entries'];
    if (entries is! List) throw const FormatException('Manifest entries');
    return [
      for (final entry in entries)
        if (entry is Map && entry[referenceKey] is String)
          entry[referenceKey] as String
        else
          null,
    ];
  }

  /// Canonical logical JSON of a stored manifest. A missing snapshot, or an
  /// expansion that is not the content hashed by [expectedHash], is refused.
  static String expandManifestJson(
    String storedJson,
    String expectedHash,
    Map<String, dynamic> snapshots,
  ) {
    final json = canonical(expandManifest(_decode(storedJson), snapshots));
    if (_hash(json) != expectedHash) {
      throw const FormatException('Manifest does not match its hash');
    }
    return json;
  }

  /// A stored manifest with every referenced entry completed from [snapshots].
  /// Callers canonicalize the result and verify its hash against the row.
  static Map<String, dynamic> expandManifest(
    Map<String, dynamic> stored,
    Map<String, dynamic> snapshots,
  ) {
    final entries = stored['entries'];
    if (entries is! List) throw const FormatException('Manifest entries');
    return {
      for (final item in stored.entries)
        if (item.key != 'entries') item.key: item.value,
      'entries': [
        for (final entry in entries)
          if (entry is Map && entry[referenceKey] is String)
            join(Map<String, dynamic>.from(entry), _snapshot(entry, snapshots))
          else
            entry,
      ],
    };
  }

  static Map<String, dynamic> _snapshot(
    Map<dynamic, dynamic> light,
    Map<String, dynamic> snapshots,
  ) {
    final snapshot = snapshots[light[referenceKey]];
    if (snapshot is! Map) {
      throw const FormatException('Manifest entry snapshot is unavailable');
    }
    return Map<String, dynamic>.from(snapshot);
  }

  /// A stored entry that expands to exactly [logicalJson], with the snapshot
  /// it names. Null when nothing is heavy or the round trip through the entry
  /// model would change one byte.
  static ({String json, String heavyJson})? compactEvidence(String logicalJson) {
    if (logicalJson.contains(referenceMarker)) return null;
    try {
      final logical = _decode(logicalJson);
      final parts = split(logical);
      if (parts == null) return null;
      final heavy = _decode(parts.$2);
      if (evidenceJson(join(parts.$1, heavy)) != logicalJson) return null;
      return (json: jsonEncode(_canonicalize(parts.$1)), heavyJson: parts.$2);
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  /// The snapshot a stored entry names, or null for a logical entry.
  static String? evidenceReference(String storedJson) {
    if (!namesSnapshot(storedJson)) return null;
    try {
      final reference = _decode(storedJson)[referenceKey];
      return reference is String ? reference : null;
    } on FormatException {
      return null;
    }
  }

  /// Logical evidence of a stored entry. A missing snapshot is refused.
  static String expandEvidence(String storedJson, Map<String, dynamic>? snapshot) {
    final light = _decode(storedJson);
    if (snapshot == null) {
      throw const FormatException('Manifest entry snapshot is unavailable');
    }
    return evidenceJson(join(light, snapshot));
  }

  /// Exactly the bytes the repository always derived for one logical entry.
  static String evidenceJson(Map<String, dynamic> entry) => jsonEncode(
    ExactLorebookManifestEntry.fromJson(entry).toJson(),
  );

  static Map<String, dynamic> _decode(String json) {
    final decoded = jsonDecode(json);
    if (decoded is! Map) throw const FormatException('Manifest object');
    return Map<String, dynamic>.from(decoded);
  }
}

/// Explicit prompt-assembly event. An entry reaches a durable manifest only
/// after the assembler records this event; no final-message text searching is
/// used to infer injection.
final class ExactLorebookInjectionReport {
  const ExactLorebookInjectionReport({
    required this.namespacedId,
    required this.placement,
    required this.renderedContent,
    this.classification = '',
  });

  final String namespacedId;
  final int placement;
  final String renderedContent;
  final String classification;
}

final class ExactLorebookManifest {
  ExactLorebookManifest({
    required Iterable<ExactLorebookManifestEntry> entries,
    required this.promptProvenance,
    required this.providerMessagesHash,
    this.effectiveCanonProvenance,
  }) : entries = List.unmodifiable(_ordered(entries));

  final List<ExactLorebookManifestEntry> entries;
  final ExactLorebookPromptProvenance promptProvenance;
  final ExactLorebookEffectiveCanonProvenance? effectiveCanonProvenance;
  final String providerMessagesHash;

  ExactLorebookManifest withProviderMessagesHash(String value) =>
      ExactLorebookManifest(
        entries: entries,
        promptProvenance: promptProvenance,
        effectiveCanonProvenance: effectiveCanonProvenance,
        providerMessagesHash: value,
      );

  ExactLorebookManifest confirmedBy(
    Iterable<ExactLorebookInjectionReport> reports,
  ) {
    final byId = <String, ExactLorebookInjectionReport>{
      for (final report in reports) report.namespacedId: report,
    };
    final confirmed = <ExactLorebookManifestEntry>[];
    for (final entry in entries) {
      final report = byId[entry.namespacedId];
      if (report != null && report.renderedContent.trim().isNotEmpty) {
        confirmed.add(entry.withRenderedContent(report.renderedContent));
      }
    }
    return ExactLorebookManifest(
      entries: [
        for (var index = 0; index < confirmed.length; index++)
          confirmed[index].withInjectionIndex(index),
      ],
      promptProvenance: promptProvenance,
      effectiveCanonProvenance: effectiveCanonProvenance,
      providerMessagesHash: providerMessagesHash,
    );
  }

  ExactLorebookManifest confirmedForClassifications(
    Set<String> classifications,
  ) {
    final confirmed = entries
        .where((entry) => classifications.contains(entry.classification))
        .toList(growable: false);
    return ExactLorebookManifest(
      entries: [
        for (var index = 0; index < confirmed.length; index++)
          confirmed[index].withInjectionIndex(index),
      ],
      promptProvenance: promptProvenance,
      effectiveCanonProvenance: effectiveCanonProvenance,
      providerMessagesHash: providerMessagesHash,
    );
  }

  Map<String, dynamic> get canonicalMap => _map({
    'effectiveCanonProvenance': effectiveCanonProvenance?.toJson(),
    'entries': entries.map((entry) => entry.toJson()).toList(growable: false),
    'promptProvenance': promptProvenance.toJson(),
    'providerMessagesHash': providerMessagesHash,
    'schemaVersion': _schemaVersion,
  });
  String get canonicalJson => jsonEncode(_canonicalize(canonicalMap));
  String get canonicalHash => _hash(canonicalJson);
  Map<String, dynamic> toJson() =>
      _map({...canonicalMap, 'canonicalHash': canonicalHash});

  /// Lenient runtime transport reader. Existing isolate payloads without a
  /// durable manifest remain compatible; use [decodeDurable] for persistence.
  factory ExactLorebookManifest.fromJson(Map<String, dynamic> json) =>
      _decode(json, strict: false);

  /// Fail-closed durable decoder: version, content hash, snapshots and all
  /// identity/order/enum invariants must be present and valid.
  factory ExactLorebookManifest.decodeDurable(Map<String, dynamic> json) =>
      _decode(json, strict: true);

  static ExactLorebookManifest _decode(
    Map<String, dynamic> json, {
    required bool strict,
  }) {
    if (strict) {
      _require(json['schemaVersion'] == _schemaVersion, 'schemaVersion');
    }
    final rawEntries = json['entries'];
    if (strict) _require(rawEntries is List, 'entries');
    final provenanceJson = json['promptProvenance'];
    if (strict) {
      _require(provenanceJson is Map, 'promptProvenance');
      _require(
        json['canonicalHash'] is String &&
            (json['canonicalHash'] as String).isNotEmpty,
        'canonicalHash',
      );
      _require(
        json['providerMessagesHash'] is String &&
            (json['providerMessagesHash'] as String).isNotEmpty,
        'providerMessagesHash',
      );
    }
    final manifest = ExactLorebookManifest(
      entries: (rawEntries as List? ?? const []).map((value) {
        if (strict) {
          _require(value is Map, 'entry');
        }
        return ExactLorebookManifestEntry.fromJson(
          Map<String, dynamic>.from(value as Map),
        );
      }),
      promptProvenance: ExactLorebookPromptProvenance.fromJson(
        Map<String, dynamic>.from(provenanceJson as Map? ?? const {}),
      ),
      effectiveCanonProvenance: json['effectiveCanonProvenance'] is Map
          ? ExactLorebookEffectiveCanonProvenance.fromJson(
              Map<String, dynamic>.from(
                json['effectiveCanonProvenance'] as Map,
              ),
            )
          : null,
      providerMessagesHash: json['providerMessagesHash'] as String? ?? '',
    );
    if (strict) _validateDurable(manifest, json);
    return manifest;
  }
}

ExactLorebookManifest buildExactLorebookManifest({
  required List<LorebookEntry> entries,
  required String characterId,
  required String personaId,
  required String sessionId,
  required String presetSnapshotHash,
  required MacroContext macroContext,
  required Map<String, String> sourceByEntryKey,
  required Map<String, String> classificationByEntryKey,
  ExactLorebookEffectiveCanonProvenance? effectiveCanonProvenance,
}) {
  final manifestEntries = <ExactLorebookManifestEntry>[];
  for (var index = 0; index < entries.length; index++) {
    final entry = entries[index];
    final key = '${entry.lorebookId}_${entry.id}';
    manifestEntries.add(
      ExactLorebookManifestEntry.fromMergedEntry(
        entry: entry,
        source: sourceByEntryKey[key] ?? 'unknown',
        classification: classificationByEntryKey[key] ?? entry.position,
        injectionIndex: index,
        renderedContent: replaceMacros(entry.content, macroContext).text,
      ),
    );
  }

  return ExactLorebookManifest(
    entries: manifestEntries,
    promptProvenance: ExactLorebookPromptProvenance(
      characterId: characterId,
      personaId: personaId,
      sessionId: sessionId,
      presetSnapshotHash: presetSnapshotHash,
    ),
    effectiveCanonProvenance: effectiveCanonProvenance,
    providerMessagesHash: '',
  );
}

void _validateDurable(ExactLorebookManifest value, Map<String, dynamic> json) {
  _require(value.promptProvenance.characterId.isNotEmpty, 'characterId');
  _require(
    value.promptProvenance.presetSnapshotHash.isNotEmpty,
    'presetSnapshotHash',
  );
  _require(value.canonicalHash == json['canonicalHash'], 'canonicalHash');
  final ids = <String>{};
  for (var index = 0; index < value.entries.length; index++) {
    final entry = value.entries[index];
    _require(
      entry.lorebookId.isNotEmpty && entry.entryId.isNotEmpty,
      'entry ids',
    );
    _require(ids.add(entry.namespacedId), 'duplicate namespacedId');
    _require(entry.injectionIndex == index, 'injectionIndex');
    _require(_sources.contains(entry.source), 'source');
    _require(_classifications.contains(entry.classification), 'classification');
    _require(_positions.contains(entry.position), 'position');
  }
}

List<ExactLorebookManifestEntry> _ordered(
  Iterable<ExactLorebookManifestEntry> values,
) {
  final entries = values.toList()
    ..sort((a, b) => a.injectionIndex.compareTo(b.injectionIndex));
  for (var index = 0; index < entries.length; index++) {
    if (entries[index].injectionIndex != index) {
      throw ArgumentError('injection indexes must be contiguous');
    }
  }
  return entries;
}

Map<String, dynamic> _map(Map<String, dynamic> value) =>
    Map.unmodifiable(SplayTreeMap<String, dynamic>.from(value));
dynamic _canonicalize(dynamic value) {
  if (value is Map) {
    final sorted = SplayTreeMap<String, dynamic>();
    for (final entry in value.entries) {
      sorted[entry.key.toString()] = _canonicalize(entry.value);
    }
    return sorted;
  }
  if (value is Iterable) {
    return value.map(_canonicalize).toList(growable: false);
  }
  return value;
}

String _hash(String value) => sha256.convert(utf8.encode(value)).toString();
void _checkHash(Map<String, dynamic> value, String key, String expected) {
  final supplied = value[key];
  if (supplied != null && supplied != expected) {
    throw FormatException('$key does not match manifest content');
  }
}

void _require(bool condition, String field) {
  if (!condition) {
    throw FormatException('Invalid durable lorebook manifest: $field');
  }
}
