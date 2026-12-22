import 'glaze_matcher.dart';

/// Lexical evidence only: a shared term never establishes provenance.
abstract final class MemoryTheme {
  static final _word = RegExp(r'\p{L}{4,}', unicode: true);
  static const _noise = {
    'это',
    'этот',
    'этого',
    'этой',
    'было',
    'была',
    'были',
    'будет',
    'чтобы',
    'когда',
    'если',
    'только',
    'после',
    'потом',
    'снова',
    'сказал',
    'сказала',
    'который',
    'которые',
    'тогда',
    'через',
    'this',
    'that',
    'with',
    'from',
    'they',
    'them',
    'their',
    'have',
    'were',
    'would',
    'could',
    'about',
    'said',
    'when',
    'then',
    'into',
  };

  static Set<String> terms(String text) => {
    for (final match in _word.allMatches(text.toLowerCase()))
      if (!_noise.contains(match[0])) glazeNormalizeSearchToken(match[0]!),
  };

  /// A single name may span unrelated episodes. Require a second shared
  /// term and substantial coverage before assigning a repeat slot.
  static bool repeats(Set<String> candidate, Set<String> previous) {
    if (candidate.length < 2 || previous.length < 2) return false;
    final shared = candidate.where(previous.contains).length;
    return shared >= 2 && shared * 3 >= candidate.length;
  }

  /// One vote per layer regardless of repetitions inside it. Keep this
  /// local to diagnostics; terms can contain private source vocabulary.
  static Map<String, int> saturation(Iterable<String> layers) {
    final counts = <String, int>{};
    for (final layer in layers) {
      for (final term in terms(layer)) {
        counts[term] = (counts[term] ?? 0) + 1;
      }
    }
    counts.removeWhere((_, count) => count < 2);
    return Map.unmodifiable(counts);
  }
}
