import 'dart:convert';

/// Explicit claims about this historical episode only. In particular, a
/// witness is not necessarily a listener, and understanding one utterance
/// establishes neither general fluency nor present knowledge.
enum MemoryEventClaimKind {
  participant('participant', 'participant'),
  subject('subject', 'subject'),
  witness('witness', 'witness'),
  language('language', 'spoken language'),
  understood('understood', 'explicitly understood speech'),
  didNotUnderstand(
    'did_not_understand',
    'explicitly did not understand speech',
  );

  const MemoryEventClaimKind(this.wireName, this.label);

  final String wireName;
  final String label;
}

typedef MemoryEventClaim = ({
  MemoryEventClaimKind kind,
  String value,
  String sourceFingerprint,
  String quote,
});

/// A separately versioned annotation, attached to an accepted event rather
/// than to actors, relations, or the current scene. Source fingerprints remain
/// stable when the registry copies source rows into a verified child branch.
class MemoryEventSemantics {
  static const version = 1;
  static const maxClaims = 8;
  static final _fingerprint = RegExp(r'^[0-9a-f]{64}$');
  static final _lineBreakOrControl = RegExp(r'[\x00-\x1f\x7f\u2028\u2029]');

  final List<MemoryEventClaim> claims;

  bool get isSpeech => claims.any(
    (claim) => switch (claim.kind) {
      MemoryEventClaimKind.language ||
      MemoryEventClaimKind.understood ||
      MemoryEventClaimKind.didNotUnderstand => true,
      _ => false,
    },
  );

  bool visibleToAll(List<String> subjects) =>
      subjects.isNotEmpty && subjects.every(visibleTo);

  /// Episode-local evidence only. A subject need not have been present;
  /// participation alone does not establish comprehension of speech.
  bool visibleTo(String characterName) {
    final name = characterName.trim().toLowerCase();
    bool matches(MemoryEventClaimKind kind) => claims.any(
      (claim) => claim.kind == kind && claim.value.trim().toLowerCase() == name,
    );
    if (matches(MemoryEventClaimKind.didNotUnderstand)) return false;
    if (isSpeech) {
      return matches(MemoryEventClaimKind.understood);
    }
    return matches(MemoryEventClaimKind.participant) ||
        matches(MemoryEventClaimKind.witness);
  }

  MemoryEventSemantics._(List<MemoryEventClaim> claims)
    : claims = List.unmodifiable(claims);

  static MemoryEventSemantics? read(
    Object? raw, {
    Map<String, String>? draftSourceTexts,
  }) {
    if (raw == null) return null;
    if (raw is! Map ||
        raw.length != 2 ||
        raw['version'] is! int ||
        raw['version'] != version ||
        raw['claims'] is! List) {
      throw const FormatException('Unsupported memory event semantics.');
    }
    final items = raw['claims'] as List;
    if (items.isEmpty || items.length > maxClaims) {
      throw const FormatException('Invalid semantic claim count.');
    }
    final claims = <MemoryEventClaim>[];
    final identities = <(MemoryEventClaimKind, String)>{};
    final ambiguous = <(MemoryEventClaimKind, String)>{};
    for (final item in items) {
      if (item is! Map || item.length != 4) {
        throw const FormatException('Invalid semantic claim shape.');
      }
      final kind = MemoryEventClaimKind.values
          .where((kind) => kind.wireName == item['kind'])
          .firstOrNull;
      final value = _text(item['value'], 80);
      final fingerprint = item['sourceFingerprint'];
      final quote = _text(item['quote'], 240);
      if (kind == null ||
          fingerprint is! String ||
          !_fingerprint.hasMatch(fingerprint) ||
          !quote.contains(value)) {
        throw const FormatException('Invalid semantic claim.');
      }
      if (draftSourceTexts != null &&
          draftSourceTexts[fingerprint]?.contains(quote) != true) {
        throw const FormatException('Semantic quote is not in a cited source.');
      }
      if (!identities.add((kind, value))) ambiguous.add((kind, value));
      claims.add((
        kind: kind,
        value: value,
        sourceFingerprint: fingerprint,
        quote: quote,
      ));
    }
    for (final (kind, value) in identities) {
      if (kind == MemoryEventClaimKind.understood &&
          identities.contains((MemoryEventClaimKind.didNotUnderstand, value))) {
        ambiguous.add((MemoryEventClaimKind.understood, value));
        ambiguous.add((MemoryEventClaimKind.didNotUnderstand, value));
      }
    }
    if (ambiguous.isNotEmpty) {
      if (draftSourceTexts == null) {
        throw const FormatException('Duplicate or ambiguous semantic claims.');
      }
      // Only a new draft may omit ambiguous optional evidence. Stored
      // annotations must round-trip intact or fail closed.
      claims.removeWhere(
        (claim) => ambiguous.contains((claim.kind, claim.value)),
      );
      if (claims.isEmpty) return null;
    }
    // Ordering does not change semantics or create a new sync identity.
    claims.sort((a, b) {
      final kindOrder = a.kind.index.compareTo(b.kind.index);
      return kindOrder == 0 ? a.value.compareTo(b.value) : kindOrder;
    });
    return MemoryEventSemantics._(claims);
  }

  static MemoryEventSemantics? decode(String? json) =>
      json == null ? null : read(jsonDecode(json));

  bool isSupportedBy(Map<String, String> citedSourceTexts) => claims.every(
    (claim) =>
        citedSourceTexts[claim.sourceFingerprint]?.contains(claim.quote) ==
        true,
  );

  String get reviewText => claims
      .map((claim) => '${claim.kind.label}: ${claim.value} — “${claim.quote}”')
      .join('\n');

  // Delimit untrusted values and omit the evidence quotes from the prompt.
  String get promptText => jsonEncode({
    for (final kind in MemoryEventClaimKind.values)
      if (claims.any((claim) => claim.kind == kind))
        kind.wireName: [
          for (final claim in claims)
            if (claim.kind == kind) claim.value,
        ],
  });

  Map<String, Object> toJson() => {
    'version': version,
    'claims': [
      for (final claim in claims)
        {
          'kind': claim.kind.wireName,
          'value': claim.value,
          'sourceFingerprint': claim.sourceFingerprint,
          'quote': claim.quote,
        },
    ],
  };

  static String _text(Object? value, int limit) {
    if (value is! String ||
        value.isEmpty ||
        value.length > limit ||
        value.trim() != value ||
        _lineBreakOrControl.hasMatch(value)) {
      throw const FormatException('Invalid semantic claim text.');
    }
    return value;
  }
}
