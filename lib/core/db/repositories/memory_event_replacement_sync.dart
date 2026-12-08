part of 'memory_event_registry_sync_repo.dart';

void _validateReplacementRows(
  String sessionId,
  List<MemoryEventRow> events,
  List<_PortableInvalidation> invalidations,
  List<MemoryEventReplacementRow> replacements,
) {
  if (replacements.isEmpty) return;
  final acceptedIds = events.map((row) => row.id).toSet();
  final invalidatedIds = {
    for (final row in invalidations)
      if (row.targetType == 'event') row.targetId,
  };
  final pairs = <(String, String)>{};
  for (final row in replacements) {
    if (row.sessionId != sessionId ||
        row.branchId != sessionId ||
        row.originalEventId == row.successorEventId ||
        !acceptedIds.contains(row.originalEventId) ||
        !acceptedIds.contains(row.successorEventId) ||
        !invalidatedIds.contains(row.originalEventId) ||
        row.acceptedAt < 0 ||
        !pairs.add((row.originalEventId, row.successorEventId))) {
      throw const FormatException('Invalid Memory replacement edge');
    }
  }
}

MemoryEventReplacementRow _rekeyReplacement(
  MemoryEventReplacementRow row,
  Map<String, String> eventIds,
) => row.copyWith(
  originalEventId: eventIds[row.originalEventId] ?? row.originalEventId,
  successorEventId: eventIds[row.successorEventId] ?? row.successorEventId,
);

Future<void> _rekeyLocalReplacementRows(
  AppDatabase db,
  Map<String, String> eventIds,
) async {
  final table = db.memoryEventReplacementRows;
  final affected =
      await (db.select(table)..where(
            (row) =>
                row.originalEventId.isIn(eventIds.keys) |
                row.successorEventId.isIn(eventIds.keys),
          ))
          .get();
  for (final old in affected) {
    final replacement = _rekeyReplacement(old, eventIds);
    await (db.update(table)..where((row) => _sameReplacement(row, old))).write(
      MemoryEventReplacementRowsCompanion(
        originalEventId: Value(replacement.originalEventId),
        successorEventId: Value(replacement.successorEventId),
      ),
    );
  }
}

Future<void> _mergeReplacementRows(
  AppDatabase db,
  List<MemoryEventReplacementRow> replacements,
) async {
  final table = db.memoryEventReplacementRows;
  for (final row in replacements) {
    final existing = await (db.select(
      table,
    )..where((item) => _sameReplacement(item, row))).getSingleOrNull();
    if (existing == null) {
      await db.into(table).insert(row);
    } else if (row.acceptedAt < existing.acceptedAt) {
      await (db.update(
        table,
      )..where((item) => _sameReplacement(item, row))).write(
        MemoryEventReplacementRowsCompanion(acceptedAt: Value(row.acceptedAt)),
      );
    }
  }
}

Expression<bool> _sameReplacement(
  $MemoryEventReplacementRowsTable table,
  MemoryEventReplacementRow row,
) =>
    table.sessionId.equals(row.sessionId) &
    table.branchId.equals(row.branchId) &
    table.originalEventId.equals(row.originalEventId) &
    table.successorEventId.equals(row.successorEventId);
