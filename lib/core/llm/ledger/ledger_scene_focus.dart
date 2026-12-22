import '../../models/studio_ledger_export.dart';
import '../../models/tracker.dart';
import '../canon_evidence_text.dart';

/// Resolve ephemeral focus against this anchor only, after literal repair checks
/// and before snapshot projection or reconciliation journaling.
StudioLedgerExport projectSceneFocus(
  StudioLedgerExport export,
  List<Tracker> base,
  String endpoint,
) {
  const focus = 'scene.focus_npc';
  const roster = 'scene.present_entities';
  final prior = {for (final row in base) row.name: row.value};
  final decisions = export.ops.where((op) => op.key == focus);
  if (decisions.isEmpty && !prior.containsKey(focus)) return export;

  final updates = export.ops.where((op) => op.key == roster);
  var present = prior[roster] ?? '';
  if (prior['canon_lock:$roster']?.trim().toLowerCase() != 'true') {
    for (final op in updates) {
      present = op.op == 'set' ? op.value : '';
    }
  }
  final decision = decisions.singleOrNull;
  final name = decision?.value.trim() ?? '';
  final quote = decision?.evidence.trim() ?? '';
  final supported =
      decision?.op == 'set' &&
      name.isNotEmpty &&
      updates.length <= 1 &&
      present.split(RegExp(r'[,;\n]+')).any((part) => part.trim() == name) &&
      quote.length > name.length &&
      RegExp(
        '(?<![\\p{L}\\p{N}_])${RegExp.escape(name)}(?![\\p{L}\\p{N}_])',
        unicode: true,
      ).hasMatch(quote) &&
      CanonEvidenceText.assistantNarrative(endpoint).contains(quote);
  return export.copyWith(
    ops: [
      ...export.ops.where((op) => op.key != focus),
      if (supported)
        decision!.copyWith(value: name)
      else if (prior.containsKey(focus))
        const LedgerOp(op: 'delete', key: focus),
    ],
  );
}
