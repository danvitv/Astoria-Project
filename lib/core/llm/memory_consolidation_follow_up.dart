import 'dart:convert';

import '../models/memory_consolidation.dart';

/// Locally verified options bound to one initial pack. The model can select
/// these aliases, but never supplies IDs to a repository or search function.
final class MemoryConsolidationFollowUp {
  MemoryConsolidationFollowUp(
    this.initial,
    List<MemoryConsolidationReadOption> options,
  ) : options = Map.unmodifiable({
        for (var i = 0; i < options.length; i++) 'read:${i + 1}': options[i],
      });

  static const contract = 'memory_consolidation_read';
  static const maxOptions = 4;
  static const maxNewSources = 8;

  final MemoryConsolidationSourcePack initial;
  final Map<String, MemoryConsolidationReadOption> options;

  List<Map<String, String>> get offeredRefs => [
    for (final entry in options.entries)
      {
        'ref': entry.key,
        'eventId': entry.value.candidate.id,
        'kind': entry.value.candidate.kind,
        'state': entry.value.candidate.state,
        'description': entry.value.candidate.description,
      },
  ];

  /// The strict final response parser stays unchanged. Only this distinct,
  /// versioned envelope can request a read; it is never itself a draft.
  MemoryConsolidationSourcePack? parseRead(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map || decoded['contract'] != contract) return null;
    final refs = decoded['refs'];
    if (decoded.length != 3 ||
        decoded['version'] is! int ||
        decoded['version'] != 1 ||
        refs is! List ||
        refs.isEmpty ||
        refs.length > options.length ||
        refs.toSet().length != refs.length ||
        refs.any((ref) => ref is! String || !options.containsKey(ref))) {
      throw const FormatException('Invalid consolidation read request.');
    }
    return expand(
      options.entries
          .where((option) => refs.contains(option.key))
          .map((option) => option.value),
    );
  }

  MemoryConsolidationSourcePack expand(
    Iterable<MemoryConsolidationReadOption> selected, {
    bool keepRemainderForBudget = false,
  }) {
    final sources = {for (final source in initial.sources) source.ref: source};
    final candidates = [...initial.candidates];
    final unexamined = initial.unexaminedOpenObligationIds.toSet();
    for (final option in selected) {
      candidates.add(option.candidate);
      if (!keepRemainderForBudget) unexamined.remove(option.candidate.id);
      for (final source in option.sources) {
        sources[source.ref] = source;
      }
    }
    return MemoryConsolidationSourcePack(
      packId: '${initial.packId}:follow-up',
      sessionId: initial.sessionId,
      branchId: initial.branchId,
      proposedEventId: initial.proposedEventId,
      proposedEventIds: initial.proposedEventIds,
      sources: sources.values.toList(),
      candidates: candidates,
      unexaminedOpenObligationIds: unexamined.toList(),
      unexaminedRelatedCandidateCount:
          initial.unexaminedRelatedCandidateCount -
          (keepRemainderForBudget ? 0 : selected.length),
      frozenLinkIds: initial.frozenLinkIds,
    );
  }
}

final class MemoryConsolidationReadOption {
  MemoryConsolidationReadOption(
    this.candidate,
    List<MemoryConsolidationSource> sources,
  ) : sources = List.unmodifiable(sources);

  final MemoryConsolidationEventCandidate candidate;
  final List<MemoryConsolidationSource> sources;
}
