part of 'memory_consolidation_pack_builder.dart';

extension MemoryConsolidationPackCurrentness on MemoryConsolidationPackBuilder {
  /// Rechecks only the frozen pack's identities. History is used locally to
  /// validate provenance; no transcript text is returned to the caller.
  Future<bool> isPackCurrent(
    MemoryConsolidationSourcePack pack, {
    bool requireRebuildMode = false,
  }) => db.transaction(() async {
    final sessionId = pack.sessionId;
    final session = await (db.select(
      db.chatSessions,
    )..where((row) => row.sessionId.equals(sessionId))).getSingleOrNull();
    final identity = SessionBranchIdentity.fromSessionVarsJson(
      sessionId: sessionId,
      sessionVarsJson: session?.sessionVarsJson,
    );
    if (session == null || identity?.branchId != pack.branchId) return false;
    final book = await (db.select(
      db.memoryBookRows,
    )..where((row) => row.sessionId.equals(sessionId))).getSingleOrNull();
    if (book == null ||
        (requireRebuildMode &&
            !MemoryConsolidationPackBuilder._isRebuildModeEnabled(book))) {
      return false;
    }
    final entries = MemoryConsolidationPackBuilder._decodeEntries(
      book.entriesJson,
    );
    final history = await ChatMessageStorageRepo(
      db,
    ).loadMessagesBySessionId(sessionId);
    if (entries == null || history == null) return false;
    final sources = {for (final source in pack.sources) source.ref: source};
    for (final source in pack.sources) {
      final current = MemoryConsolidationPackBuilder._sourceFromEntry(
        entry: entries[source.memoryEntryId],
        sessionId: sessionId,
        branchId: pack.branchId,
        history: history,
        ref: source.ref,
      );
      if (current == null ||
          jsonEncode(current.toJson()) != jsonEncode(source.toJson())) {
        return false;
      }
    }
    if (pack.candidates.isEmpty) return true;
    final registry = MemoryEventRegistryRepo(db);
    final candidateIds = pack.candidates
        .map((candidate) => candidate.id)
        .toSet();
    final events = {
      for (final event in await registry.getActiveEvents(
        sessionId: sessionId,
        branchId: pack.branchId,
        eventIds: candidateIds,
      ))
        event.id: event,
    };
    final sourceRows =
        await (db.select(db.memoryEventSourceRows)..where(
              (row) =>
                  row.sessionId.equals(sessionId) &
                  row.branchId.equals(pack.branchId) &
                  row.eventId.isIn(candidateIds),
            ))
            .get();
    for (final candidate in pack.candidates) {
      final event = events[candidate.id];
      if (event == null ||
          event.description != candidate.description ||
          event.kind != candidate.kind ||
          event.state != candidate.state ||
          (event.id.startsWith('fork-event-') &&
              !MemoryEventForkEvidence.verifies(
                event.forkEvidenceJson,
                history,
              ))) {
        return false;
      }
      final expected = {
        for (final ref in candidate.sourceRefs)
          if (sources[ref] case final source?)
            MemoryConsolidationPackBuilder._sourceIdentity(source),
      };
      final manifests = <MemorySourceManifest>[];
      for (final row in sourceRows.where((row) => row.eventId == event.id)) {
        final current = MemoryConsolidationPackBuilder._sourceFromRow(
          row: row,
          entry: entries[row.memoryEntryId],
          sessionId: sessionId,
          branchId: pack.branchId,
          history: history,
        );
        if (current == null ||
            !expected.remove(
              MemoryConsolidationPackBuilder._sourceIdentity(current),
            )) {
          return false;
        }
        manifests.add(current.sourceManifest);
      }
      if (expected.isNotEmpty ||
          manifests.length != candidate.sourceRefs.length ||
          !MemoryEventRegistryRepo.boundaryMatchesSources(event, manifests)) {
        return false;
      }
    }
    final linkIds = pack.frozenLinkIds?.toSet() ?? const <String>{};
    if (linkIds.isEmpty) return true;
    final links = await registry.getActiveLinks(
      sessionId: sessionId,
      branchId: pack.branchId,
      linkIds: linkIds,
    );
    return links.length == linkIds.length &&
        links.every(
          (link) =>
              !link.id.startsWith('fork-link-') ||
              MemoryEventForkEvidence.verifies(link.forkEvidenceJson, history),
        );
  });
}
