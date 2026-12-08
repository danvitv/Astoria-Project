enum RecallRetrievalDecision {
  dimensionMismatch('dimension_mismatch'),
  nonFiniteSimilarity('non_finite_similarity'),
  belowThreshold('below_threshold'),
  semantic('semantic'),
  lexical('lexical'),
  verificationRejected('verification_rejected'),
  continuityPair('continuity_pair'),
  continuityOverlap('continuity_overlap');

  const RecallRetrievalDecision(this.wireName);
  final String wireName;
}

/// A request-local prefix of actual ranking outcomes. Positions are ordinals,
/// not source positions or identifiers.
final class RecallRetrievalDecisions {
  static const maxCandidates = 16;

  final int consideredCount;
  final List<({RecallRetrievalDecision decision, int? rankedPosition})> _rows;

  RecallRetrievalDecisions._(this.consideredCount, this._rows);

  static RecallRetrievalDecisions? finish({
    required int consideredCount,
    required List<RecallRetrievalDecision> admissions,
    required Iterable<int> verifiedPositions,
    required Iterable<int?> finalInputPositions,
    int? pairedPosition,
  }) {
    if (admissions.isEmpty) return null;
    final verified = verifiedPositions.toSet();
    final positions = {
      for (final (index, inputPosition) in finalInputPositions.indexed)
        ?inputPosition: index + 1,
    };
    return RecallRetrievalDecisions._(consideredCount, [
      for (final (index, admission) in admissions.indexed)
        (
          decision: switch (admission) {
            RecallRetrievalDecision.semantic || RecallRetrievalDecision.lexical
                when pairedPosition == index + 1 =>
              RecallRetrievalDecision.continuityPair,
            RecallRetrievalDecision.semantic || RecallRetrievalDecision.lexical
                when !verified.contains(index + 1) =>
              RecallRetrievalDecision.verificationRejected,
            RecallRetrievalDecision.semantic || RecallRetrievalDecision.lexical
                when !positions.containsKey(index + 1) =>
              RecallRetrievalDecision.continuityOverlap,
            _ => admission,
          },
          rankedPosition: positions[index + 1],
        ),
    ]);
  }

  Map<String, Object?> toJson() => {
    'consideredCount': consideredCount,
    'candidates': [
      for (final (index, row) in _rows.indexed)
        {
          'candidatePosition': index + 1,
          'retrievalDecision': row.decision.wireName,
          'rankedPosition': ?row.rankedPosition,
        },
    ],
  };
}
