import 'dart:convert';

import '../../models/character_knowledge_fact.dart';
import '../studio_ledger_export_parser.dart';

/// Output syntax and validation constraints only; semantic rules live in Studio.
/// Does not alter parsing or the deterministic format-repair security boundary.
abstract final class LedgerWireContract {
  // Endpoint field contract for both installed and newly seeded presets.
  // Format-only repair must never be asked to make a new focus decision.
  static const sceneFocus =
      '''Endpoint field (exception to preserve-unchanged and durable-only rules):
Reassess scene.focus_npc at the end of every turn or review range, even if unchanged.
Set it only for one clearly evidenced present NPC who is the unique focus of
the closing interaction or viewpoint. Use one exact display name from the final
scene.present_entities (maintain the complete comma-separated roster). For this
set, evidence is required: quote a short verbatim passage naming that NPC and
showing the interaction or viewpoint in the final assistant narrative.
Never infer focus from order, mere presence, a mention, last speaker or old focus.
Never select the player. On ambiguity, group focus, departure, scene change without
fresh evidence or no clear focus, delete scene.focus_npc. Omission clears it.''';

  static const turnExportTemplate = '{"ops":[],"knowledgeFacts":[]}';

  static String turn({required String focalUserName}) =>
      _build(focalUserName: focalUserName, reconciliation: false);

  static String reconciliation({required String focalUserName}) =>
      _build(focalUserName: focalUserName, reconciliation: true);

  static String _build({
    required String focalUserName,
    required bool reconciliation,
  }) {
    final schema = {
      'mode': reconciliation ? 'reconciliation' : 'turn',
      'op': {
        'op': kAllowedOpCodes.toList(),
        'key': 'allowed tracker key',
        'value': 'string; required nonblank for set; max 1200 UTF-16 units',
        'evidence':
            'string; required for scene.focus_npc set, otherwise optional',
        'eventState': kAllowedEventStates.toList(),
      },
      'keys': _keys,
      'knowledgeFact': {
        'knowerKey': 'entity key; must identify knowerName exactly',
        'knowerName': 'required nonblank exact display name',
        'subjectKey': 'entity key; must identify subjectName exactly',
        'subjectName': 'required nonblank exact display name',
        'factClass': CharacterKnowledgeFactClass.values
            .map((value) => value.wireName)
            .toList(),
        'scopeKey': 'optional string, max 160 UTF-16 units',
        'predicate': 'nonblank string, max 120 UTF-16 units',
        'object': 'nonblank string',
        'epistemicState': CharacterKnowledgeEpistemicState.values
            .map((value) => value.wireName)
            .toList(),
        'confidence': 'optional number 0..1, default 0.5',
        'importance': 'optional number 0..1, default 0.5',
        'entities': 'optional string[]',
        'topics': 'optional string[]',
        'supersedesId': 'optional string or null',
      },
      'focalUserName': focalUserName,
      'cleanup': {
        'required': reconciliation,
        'retract': reconciliation
            ? {'op': 'retract', 'factId': 'offered fact ID only'}
            : 'not allowed: no fact IDs offered on turn',
        'rename_entity': {
          'op': 'rename_entity',
          'fromKey': reconciliation
              ? 'descriptive alias among offered fact entity keys'
              : 'descriptive alias among supplied entity alias keys',
          'toKey': r'entity:[a-z0-9_:-]+; different from fromKey',
          'canonicalName': reconciliation
              ? 'nonblank string, max 100 UTF-16 units; substring of review text'
              : 'nonblank string, max 100 UTF-16 units; substring of recent chat or final response',
        },
        'max_ops': 50,
      },
    };
    final clock = reconciliation
        ? 'Reconciliation: knowledgeFacts must be []; all world:time, world:date '
              'and world:day writes (including delete) are rejected.'
        : 'Turn clock writes are optional and set-only, with no duplicate keys. '
              'They require a complete current clock; omitted components inherit '
              'current values. Formats: world:time=24h HH:MM, world:date=valid '
              'DD.MM.YYYY, world:day=nonnegative integer. Date and day must '
              'advance equally; total time cannot move backward. Invalid clock '
              'updates are rejected atomically.';
    final cleanupTemplate = reconciliation
        ? '\n<glaze_knowledge_cleanup>\n{"ops":[]}\n</glaze_knowledge_cleanup>'
        : '';
    return '''<ledger_wire_contract>
Schema below describes fields, not data to copy. set replaces the entire value;
delete may omit value. eventState is optional (default empty); factClass defaults
to knowledge and epistemicState to observed.
Focal identity matches focalUserName or {{user}}, ignoring case, surrounding
whitespace and an entity: prefix. npc/arc writes owned by that identity are
forbidden. Facts with that knowerKey must have factClass=knowledge and epistemicState
observed, heard_claim or confirmed.
${jsonEncode(schema)}
$clock
Response template: empty arrays mean no writes except focus expiry; populate arrays with schema
objects when needed. Cleanup is optional on turn, required on reconciliation.
Optional <studio_ledger>text</studio_ledger> is display-only.
<glaze_memory_export>
$turnExportTemplate
</glaze_memory_export>$cleanupTemplate
</ledger_wire_contract>''';
  }

  static const _keys = {
    'npc:<name>.<field>': [
      'relationship_to_user',
      'attitude_to_user',
      'trust_to_user',
      'boundaries',
      'card_overrides',
      'location',
      'current_emotional_residue',
      'current_goal',
      'persistent_condition',
    ],
    'relationship:<name>:<name>.<field>': [
      'trust',
      'status',
      'relationship',
      'attitude',
      'boundaries',
      'card_override',
    ],
    'arc:<id>.<field>': [
      'status',
      'title',
      'summary',
      'do_not_reopen',
      'card_override',
    ],
    'world:<field>': [
      'location',
      'time',
      'date',
      'day',
      'active_threats',
      'current_conditions',
    ],
    'scene.<field>': [
      'present_entities',
      'focus_npc',
      'absent_backstory_entities',
      'immediate_thread',
      'active_tensions',
    ],
  };
}
