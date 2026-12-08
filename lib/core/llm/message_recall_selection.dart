import 'dart:math' as math;

import '../models/chat_message.dart';
import 'glaze_matcher.dart';
import 'message_recall_decisions.dart';
import 'message_recall_result.dart';
import 'vector_math.dart';

class MessageRecallCandidate {
  final String entryId;
  final int chunkIndex;
  final String text;
  final List<double> vector;
  final List<String> messageIds;
  final List<MessageRecallSourceSpan> sourceSpans;
  final int sourceOrdinal;

  const MessageRecallCandidate({
    required this.entryId,
    required this.chunkIndex,
    required this.text,
    required this.vector,
    required this.messageIds,
    this.sourceSpans = const [],
    this.sourceOrdinal = -1,
  });
}

/// Scores indexed substrings independently, without spending the request budget.
/// Packing belongs to the consumer, after its visible history window is frozen.
abstract final class MessageRecallSelection {
  static List<MessageRecallMatch> rank({
    required List<MessageRecallCandidate> candidates,
    required List<List<double>> queryVectors,
    required double threshold,
    required Map<String, int> counters,
    String queryText = '',
    Set<String> participantAliases = const {},
    List<RecallRetrievalDecision>? recordedAdmissions,
  }) {
    final querySignals = _ContinuitySignals.from(queryText, participantAliases);
    var normalizedOnlyOverlap = 0;
    var lexicalAdmissions = 0;
    final maxOrdinal = candidates.fold<int>(
      -1,
      (max, candidate) => math.max(max, candidate.sourceOrdinal),
    );
    final scored =
        <
          ({
            MessageRecallCandidate candidate,
            double score,
            double continuity,
            int? rankingInputPosition,
          })
        >[];
    for (var index = 0; index < candidates.length; index++) {
      final candidate = candidates[index];
      final decisions = index < RecallRetrievalDecisions.maxCandidates
          ? recordedAdmissions
          : null;
      if (candidate.vector.length != queryVectors.first.length) {
        counters['dimensionMismatch'] = counters['dimensionMismatch']! + 1;
        decisions?.add(RecallRetrievalDecision.dimensionMismatch);
        continue;
      }
      var semanticScore = -1.0;
      for (final query in queryVectors) {
        semanticScore = math.max(
          semanticScore,
          cosineSimilarity(query, candidate.vector),
        );
      }
      if (!semanticScore.isFinite) {
        decisions?.add(RecallRetrievalDecision.nonFiniteSimilarity);
        continue;
      }
      final continuity = querySignals.score(candidate.text);
      if (continuity.normalizedOnlyOverlap) normalizedOnlyOverlap++;
      // Participant identity is compatibility evidence, not evidence that two
      // scenes describe the same action or situation. It may rerank a semantic
      // match, but cannot independently admit an otherwise unrelated episode.
      if (semanticScore < threshold && continuity.nonAliasScore < 0.20) {
        decisions?.add(RecallRetrievalDecision.belowThreshold);
        continue;
      }
      final lexicalAdmission = semanticScore < threshold;
      if (lexicalAdmission) lexicalAdmissions++;
      decisions?.add(
        lexicalAdmission
            ? RecallRetrievalDecision.lexical
            : RecallRetrievalDecision.semantic,
      );
      final recency = _recency(candidate.sourceOrdinal, maxOrdinal);
      // Semantic similarity remains the primary signal. Strong same-actor,
      // same-action lexical evidence can lift a source above merely topical
      // matches, while recency only breaks otherwise-close candidates.
      final score =
          semanticScore + continuity.totalScore * 0.45 + recency * 0.025;
      scored.add((
        candidate: candidate,
        score: score,
        continuity: continuity.totalScore,
        rankingInputPosition: decisions == null ? null : index + 1,
      ));
    }
    counters['aboveThreshold'] = scored.length;
    counters['normalizedOnlyOverlapCandidates'] = normalizedOnlyOverlap;
    counters['lexicalAdmissionsBelowThreshold'] = lexicalAdmissions;
    return [
      for (final item in scored)
        _match(
          item.candidate,
          item.score,
          item.continuity,
          rankingInputPosition: item.rankingInputPosition,
        ),
    ]..sort(_compareMatches);
  }

  /// Admission is independent of source positions. Do not publish the
  /// provisional matches: the verified candidates supply actual attribution.
  static List<MessageRecallMatch> finalizeVerified(
    List<MessageRecallMatch> admitted,
    List<MessageRecallCandidate> verified,
  ) {
    final byChunk = {
      for (final item in admitted) (item.entryId, item.chunkIndex): item,
    };
    final maxOrdinal = verified.fold<int>(
      -1,
      (max, candidate) => math.max(max, candidate.sourceOrdinal),
    );
    final matches = <MessageRecallMatch>[];
    for (final candidate in verified) {
      final provisional = byChunk[(candidate.entryId, candidate.chunkIndex)];
      if (provisional == null) continue;
      final recency = _recency(candidate.sourceOrdinal, maxOrdinal);
      matches.add(
        _match(
          candidate,
          provisional.score + recency * 0.025,
          provisional.continuityScore,
          rankingInputPosition: provisional.rankingInputPosition,
        ),
      );
    }
    return matches..sort(_compareMatches);
  }

  static double _recency(int ordinal, int maxOrdinal) =>
      maxOrdinal <= 0 || ordinal < 0 ? 0.0 : ordinal / maxOrdinal;

  static int _compareMatches(MessageRecallMatch a, MessageRecallMatch b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    final byId = a.entryId.compareTo(b.entryId);
    return byId != 0 ? byId : a.chunkIndex.compareTo(b.chunkIndex);
  }

  static MessageRecallMatch _match(
    MessageRecallCandidate candidate,
    double score,
    double continuity, {
    int? rankingInputPosition,
  }) => MessageRecallMatch(
    entryId: candidate.entryId,
    chunkIndex: candidate.chunkIndex,
    text: _attributedText(candidate),
    rawText: candidate.text,
    score: score,
    continuityScore: continuity,
    messageIds: candidate.messageIds,
    sourceSpans: candidate.sourceSpans,
    rankingInputPosition: rankingInputPosition,
  );

  static String _attributedText(MessageRecallCandidate candidate) {
    if (candidate.sourceSpans.isEmpty) {
      return '[Raw excerpt; source role/offsets unverified]\n${candidate.text}';
    }
    final sources = candidate.sourceSpans.map(
      (span) =>
          '${span.role} message=${span.messageId} '
          'source=${span.sourceStart}..${span.sourceEnd} '
          'excerpt=${span.excerptStart}..${span.excerptEnd}',
    );
    return '[Verified raw source: ${sources.join('; ')}]\n${candidate.text}';
  }

  /// Called only after the complete formatted group passes its exact textHash
  /// guard. Repeated substrings are ambiguous: never guess their source role.
  static List<MessageRecallSourceSpan> recoverSources(
    String groupedText,
    String excerpt,
    List<ChatMessage> messages, {
    int? groupStart,
  }) {
    final start = groupStart ?? groupedText.indexOf(excerpt);
    if (start < 0 ||
        start + excerpt.length > groupedText.length ||
        groupedText.substring(start, start + excerpt.length) != excerpt ||
        (groupStart == null && groupedText.indexOf(excerpt, start + 1) >= 0)) {
      return const [];
    }
    final end = start + excerpt.length;
    final spans = <MessageRecallSourceSpan>[];
    var offset = 0;
    for (final message in messages) {
      final contentStart = offset + message.role.length + 2;
      final contentEnd = contentStart + message.content.length;
      final overlapStart = math.max(start, contentStart);
      final overlapEnd = math.min(end, contentEnd);
      if (overlapStart < overlapEnd) {
        spans.add(
          MessageRecallSourceSpan(
            messageId: message.id,
            role: message.role,
            sourceStart: overlapStart - contentStart,
            sourceEnd: overlapEnd - contentStart,
            excerptStart: overlapStart - start,
            excerptEnd: overlapEnd - start,
          ),
        );
      }
      offset = contentEnd + 2;
    }
    return spans;
  }

  static final _wordPattern = RegExp(r'[\p{L}\p{N}]+', unicode: true);
}

final class _ContinuitySignals {
  final Set<String> terms;
  final Set<String> ngrams;
  final Set<String> aliases;
  final Map<String, Set<String>> queryForms;

  const _ContinuitySignals(
    this.terms,
    this.ngrams,
    this.aliases,
    this.queryForms,
  );

  factory _ContinuitySignals.from(String text, Set<String> knownAliases) {
    final lower = text.toLowerCase();
    final aliases = knownAliases
        .map((alias) => alias.trim().toLowerCase())
        .where((alias) => alias.length >= 2 && _containsWhole(lower, alias))
        .toSet();
    final aliasTerms = aliases
        .expand(MessageRecallSelection._wordPattern.allMatches)
        .map((match) => _stem(match.group(0)!))
        .toSet();
    final forms = <String, Set<String>>{};
    for (final match in MessageRecallSelection._wordPattern.allMatches(lower)) {
      final word = match.group(0)!;
      final term = _stem(word);
      if (term.length >= 4 &&
          !_stopwords.contains(term) &&
          !aliasTerms.contains(term)) {
        (forms[term] ??= {}).add(word);
      }
    }
    final terms = forms.keys.toSet();
    return _ContinuitySignals(terms, _ngrams(terms), aliases, forms);
  }

  _ContinuityScore score(String candidateText) {
    if (terms.isEmpty && aliases.isEmpty) {
      return const _ContinuityScore(totalScore: 0, nonAliasScore: 0);
    }
    final lower = candidateText.toLowerCase();
    final candidateTerms = <String>{};
    final exactTerms = <String>{};
    for (final match in MessageRecallSelection._wordPattern.allMatches(lower)) {
      final word = match.group(0)!;
      final term = _stem(word);
      if (term.length < 4 || _stopwords.contains(term)) continue;
      candidateTerms.add(term);
      if (queryForms[term]?.contains(word) == true) exactTerms.add(term);
    }
    final termOverlap = terms.intersection(candidateTerms).length;
    final queryNgrams = ngrams;
    final candidateNgrams = _ngrams(candidateTerms);
    final ngramOverlap = queryNgrams.isEmpty
        ? 0.0
        : queryNgrams.intersection(candidateNgrams).length / queryNgrams.length;
    final aliasHits = aliases
        .where((alias) => _containsWhole(lower, alias))
        .length;
    final aliasCoverage = aliases.isEmpty ? 0.0 : aliasHits / aliases.length;
    final termCoverage = terms.isEmpty
        ? 0.0
        : termOverlap / math.min(terms.length, 6);
    final nonAliasScore =
        (termCoverage.clamp(0.0, 1.0) * 0.25 +
                ngramOverlap.clamp(0.0, 1.0) * 0.30)
            .clamp(0.0, 0.55);
    return _ContinuityScore(
      totalScore: (aliasCoverage * 0.45 + nonAliasScore).clamp(0.0, 1.0),
      nonAliasScore: nonAliasScore,
      normalizedOnlyOverlap: termOverlap > exactTerms.length,
    );
  }

  static bool _containsWhole(String text, String value) => RegExp(
    '(^|[^\\p{L}\\p{N}_])${RegExp.escape(value)}([^\\p{L}\\p{N}_]|\$)',
    unicode: true,
  ).hasMatch(text);

  static String _stem(String value) {
    return glazeNormalizeSearchToken(value);
  }

  static Set<String> _ngrams(Set<String> terms) {
    final result = <String>{};
    for (final term in terms) {
      if (term.length < 3) continue;
      for (var i = 0; i <= term.length - 3; i++) {
        result.add(term.substring(i, i + 3));
      }
    }
    return result;
  }

  static const _stopwords = <String>{
    'этот',
    'того',
    'котор',
    'свой',
    'тебя',
    'меня',
    'было',
    'будет',
    'просто',
    'когда',
    'после',
    'тогда',
    'здесь',
    'очень',
    'снова',
    'with',
    'that',
    'this',
    'from',
    'have',
    'were',
    'when',
    'then',
  };
}

final class _ContinuityScore {
  const _ContinuityScore({
    required this.totalScore,
    required this.nonAliasScore,
    this.normalizedOnlyOverlap = false,
  });

  final double totalScore;
  final double nonAliasScore;
  final bool normalizedOnlyOverlap;
}
