import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/db/repositories/reconciliation_state_delta_codec.dart';

void main() {
  test('round-trips additions, removals and full-row changes', () {
    final beforeLedger = jsonEncode([
      {'name': 'clock', 'value': 'night', 'updatedAt': 1},
      {'name': 'weather', 'value': 'rain', 'updatedAt': 2},
    ]);
    final afterLedger = jsonEncode([
      {'name': 'clock', 'value': 'morning', 'updatedAt': 3},
      {'name': 'location', 'value': 'harbor', 'updatedAt': 4},
    ]);
    final beforeKnowledge = jsonEncode([
      {'id': 'fact-a', 'lifecycle': 'active', 'object': 'old'},
      {'id': 'fact-b', 'lifecycle': 'active', 'object': 'kept'},
    ]);
    final afterKnowledge = jsonEncode([
      {'id': 'fact-a', 'lifecycle': 'superseded', 'object': 'old'},
      {'id': 'fact-c', 'lifecycle': 'active', 'object': 'new'},
    ]);

    final delta = ReconciliationStateDeltaCodec.encode(
      beforeLedgerJson: beforeLedger,
      afterLedgerJson: afterLedger,
      beforeKnowledgeJson: beforeKnowledge,
      afterKnowledgeJson: afterKnowledge,
    );
    final reconstructed = ReconciliationStateDeltaCodec.apply(
      ledgerJson: beforeLedger,
      knowledgeJson: beforeKnowledge,
      deltaJson: delta,
    );

    expect(
      jsonDecode(reconstructed.ledgerJson),
      equals([
        {'name': 'clock', 'value': 'morning', 'updatedAt': 3},
        {'name': 'location', 'value': 'harbor', 'updatedAt': 4},
      ]),
    );
    expect(
      jsonDecode(reconstructed.knowledgeJson),
      equals([
        {'id': 'fact-a', 'lifecycle': 'superseded', 'object': 'old'},
        {'id': 'fact-c', 'lifecycle': 'active', 'object': 'new'},
      ]),
    );
  });

  test('supports state bridges and rejects a stale base', () {
    const first = '[{"id":"a","value":"1"}]';
    const external = '[{"id":"a","value":"2"},{"id":"b","value":"3"}]';
    const later = '[{"id":"a","value":"2"},{"id":"b","value":"4"}]';
    const emptyLedger = '[]';
    final bridge = ReconciliationStateDeltaCodec.encode(
      beforeLedgerJson: emptyLedger,
      afterLedgerJson: emptyLedger,
      beforeKnowledgeJson: first,
      afterKnowledgeJson: external,
    );
    final effect = ReconciliationStateDeltaCodec.encode(
      beforeLedgerJson: emptyLedger,
      afterLedgerJson: emptyLedger,
      beforeKnowledgeJson: external,
      afterKnowledgeJson: later,
    );
    final atRunBefore = ReconciliationStateDeltaCodec.apply(
      ledgerJson: emptyLedger,
      knowledgeJson: first,
      deltaJson: bridge,
    );
    final atRunAfter = ReconciliationStateDeltaCodec.apply(
      ledgerJson: atRunBefore.ledgerJson,
      knowledgeJson: atRunBefore.knowledgeJson,
      deltaJson: effect,
    );

    expect(atRunBefore.knowledgeJson, external);
    expect(atRunAfter.knowledgeJson, later);
    expect(
      () => ReconciliationStateDeltaCodec.apply(
        ledgerJson: emptyLedger,
        knowledgeJson: first,
        deltaJson: effect,
      ),
      throwsFormatException,
    );
  });

  test('rejects malformed and duplicate state identities', () {
    expect(
      () => ReconciliationStateDeltaCodec.encode(
        beforeLedgerJson: '[{"name":"same"},{"name":"same"}]',
        afterLedgerJson: '[]',
        beforeKnowledgeJson: '[]',
        afterKnowledgeJson: '[]',
      ),
      throwsFormatException,
    );
    expect(
      () => ReconciliationStateDeltaCodec.apply(
        ledgerJson: '[]',
        knowledgeJson: '[]',
        deltaJson: '{"version":2,"ledger":{},"knowledge":{}}',
      ),
      throwsFormatException,
    );
  });
}
