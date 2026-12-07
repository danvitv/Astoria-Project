import '../models/memory_book.dart';
import 'game_time.dart';
import 'memory_excerpt_selector.dart';
import 'memory_temporal_context.dart';

/// Formats [MemoryInjectionItem]s into the canonical memory block text used
/// by the prompt builder, memory injection service, and isolate worker.
///
/// Set [includeContextHeader] to `true` to prepend a `Memory context:` header
/// (used for the `{{memory}}` macro / hard-block injection).
String formatMemoryItems(
  List<MemoryInjectionItem> items, {
  required bool includeContextHeader,
  GameTimeState gameTime = const GameTimeState(),
}) {
  final parts = <String>[];
  if (includeContextHeader) {
    parts.add('Memory context:');
  }
  if (items.isNotEmpty) parts.add(historicalMemoryHeader(gameTime));
  if (items.any((item) => item.eventAnnotations.isNotEmpty)) {
    parts.add(
      'Accepted events and links are historical narrator evidence. These records '
      'are not shared character knowledge or permission to act. Participants, '
      'subjects, and witnesses are distinct: participation or observation does '
      'not establish hearing or understanding. Understanding refers only to the '
      'named person and speech in this episode; it never transfers to another '
      'character or establishes current knowledge. Missing facts are unknown.',
    );
  }
  if (items.any((item) => item.excerpt)) {
    parts.add(
      'Memory Book excerpts are incomplete historical records. Omitted text '
      'does not prove that an event never happened, a character did not know '
      'something, or a promise remained unfulfilled. Treat missing outcomes '
      'as unknown, not as current Ledger facts.',
    );
  }
  for (final item in items) {
    final title = item.entry.title.isNotEmpty
        ? item.entry.title
        : formatMemoryRange(item.entry) ?? 'Memory';
    final range = formatMemoryRange(item.entry);
    final heading = range == null || range == title
        ? 'Memory: $title'
        : 'Memory: $title ($range)';
    final ledger = item.entry.ledgerRange.trim();
    final metadata = '\n${memoryOccurrence(ledger)}';
    final annotationText = item.eventAnnotations
        .map((event) {
          final scene = event.sceneTime == null
              ? ''
              : ' scene ${event.sceneTime!};';
          final semantics = event.semantics;
          return '[Accepted event ${event.kind}; ${event.state}; '
              '${event.relation};$scene]: ${event.description}'
              '${semantics == null ? '' : '\nExplicit episode evidence: ${semantics.promptText}'}';
        })
        .join('\n');
    final injectedText = [
      item.text.trim(),
      annotationText,
    ].where((text) => text.isNotEmpty).join('\n');
    if (item.excerpt) {
      parts.add(
        '$heading$metadata\n$injectedText\n[Excerpted from a larger Memory Book entry]',
      );
    } else {
      parts.add('$heading$metadata\n$injectedText');
    }
  }
  return parts.where((part) => part.trim().isNotEmpty).join('\n\n');
}

/// Returns the `start-end` string for [entry.messageRange], or `null` when the
/// entry has no range.
String? formatMemoryRange(MemoryEntry entry) {
  final range = entry.messageRange;
  if (range == null) return null;
  return '${range.start}-${range.end}';
}
