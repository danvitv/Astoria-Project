import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../db/repositories/memory_event_prompt_annotation_loader.dart';
import '../../models/character_knowledge_fact.dart';
import '../../models/chat_message.dart';
import '../../models/historical_message_window.dart';
import '../../models/tracker.dart';
import '../../services/card_rewriter/effective_canon_context_loader.dart';
import '../prompt/effective_canon_prompt_formatter.dart';

/// A subtraction from the already fenced snapshot, never an alternative way
/// to load canon. Only the result crosses the worker / Studio boundary.
EffectiveCanonPromptProjection projectPromptKnowledge(
  EffectiveCanonContext context, {
  required List<String> subjects,
  required PromptKnowledgeExclusions exclusions,
  required List<ChatMessage> messages,
  void Function(int, int, int)? onExclusions,
}) {
  if (subjects.isEmpty) {
    return EffectiveCanonPromptProjection.fromContext(context);
  }
  final window = HistoricalMessageWindow(messages);
  final audience = subjects.map((s) => s.trim().toLowerCase()).toSet();
  bool allowed(String id, int swipe, int agent) =>
      !exclusions.messageIds.contains(id) &&
      window.containsAnchor(id, swipe, agent);

  bool keepFact(CharacterKnowledgeFact f) {
    if (!allowed(f.sourceMessageId, f.sourceSwipeId, f.sourceAgentSwipeId)) {
      return false;
    }
    // A private acquisition isn't shared by a crowd. Other canon classes
    // (conditions, relationships, commitments...) remain scoped as written.
    if (f.factClass != CharacterKnowledgeFactClass.knowledge) return true;
    final owner = f.knowerName.trim().isEmpty ? f.knowerKey : f.knowerName;
    return audience.length == 1 &&
        audience.single.isNotEmpty &&
        audience.single == owner.trim().toLowerCase();
  }

  bool keepTracker(Tracker row) {
    // Legacy unanchored state is not evidence of any particular episode.
    // Never interpret the free-text evidence suffix as a source tuple.
    if (!row.provenance.startsWith('source=studio_ledger|')) return true;
    final match = _anchor.firstMatch(row.provenance);
    if (match == null) return false;
    final swipe = int.tryParse(match[2]!);
    final agent = int.tryParse(match[3]!);
    return swipe != null && agent != null && allowed(match[1]!, swipe, agent);
  }

  final deniedFacts = <String>{
    for (final f in [
      ...context.resolution.activeFacts,
      ...context.resolution.historicalFacts,
    ])
      if (!keepFact(f)) f.id,
  };
  final deniedKeys = <String>{
    for (final row in context.committedTrackers)
      if (!keepTracker(row)) row.name,
  };
  final deniedTransitions = <String>{
    for (final scope in context.resolution.scopes.values)
      if (scope.referencedFactIds.any(deniedFacts.contains) ||
          scope.transition.affectedTrackerKeys.any(deniedKeys.contains))
        scope.transition.id,
  };
  onExclusions?.call(
    deniedFacts.length,
    deniedKeys.length,
    deniedTransitions.length,
  );
  final digest = sha256.convert(
    utf8.encode(
      jsonEncode([
        audience.toList()..sort(),
        deniedFacts.toList()..sort(),
        deniedKeys.toList()..sort(),
        deniedTransitions.toList()..sort(),
      ]),
    ),
  );
  return EffectiveCanonPromptProjection.fromContext(
    context,
    deniedFacts: deniedFacts,
    deniedKeys: deniedKeys,
    deniedTransitions: deniedTransitions,
    knowledgeIdentity: '/knowledge/$digest',
  );
}

final _anchor = RegExp(
  r'^source=studio_ledger\|message=([^|]+)\|swipe=(\d+)\|agentSwipe=(\d+)(?:$|\|evidence=)',
);
