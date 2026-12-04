part of 'memory_event_registry_repo.dart';

extension MemoryEventBranchTransfer on MemoryEventRegistryRepo {
  /// Snapshots accepted canon at a real fork, after the child MemoryBook has
  /// been copied and before the enclosing chat branch transaction commits.
  /// No reader follows ancestry metadata or fetches subsequent parent writes.
  Future<void> copyAcceptedForForkInTransaction({
    required ChatSession parent,
    required ChatSession child,
  }) async {
    final forkInstance = SessionBranchIdentity.validateForkInstance(
      child.sessionVars[SessionBranchIdentity.forkInstanceKey],
    );
    final parentIdentity = SessionBranchIdentity.resolve(
      sessionId: parent.id,
      sessionVars: parent.sessionVars,
    );
    final childIdentity = SessionBranchIdentity.resolve(
      sessionId: child.id,
      sessionVars: child.sessionVars,
    );
    if (forkInstance == null ||
        parentIdentity == null ||
        childIdentity == null ||
        childIdentity.parentSessionId != parent.id ||
        childIdentity.rootSessionId != parentIdentity.rootSessionId ||
        child.messages.isEmpty ||
        child.messages.length > parent.messages.length ||
        !const ListEquality<ChatMessage>().equals(
          child.messages,
          parent.messages.take(child.messages.length).toList(),
        )) {
      return;
    }
    final fork = child.messages.last;
    if (childIdentity.forkMessageId != fork.id ||
        childIdentity.forkSwipeId != fork.swipeId ||
        childIdentity.forkAgentSwipeId != fork.agentSwipeId) {
      return;
    }

    final events = await getActiveEvents(
      sessionId: parent.id,
      branchId: parent.id,
    );
    if (events.isEmpty) return;
    final parentEntries = await _readEntries(parent.id);
    final childEntries = await _readEntries(child.id);
    if (parentEntries == null || childEntries == null) return;

    final seen = <String>{};
    final ambiguous = <String>{''};
    for (final message in parent.messages) {
      if (!seen.add(message.id)) ambiguous.add(message.id);
    }
    if (ambiguous.contains(fork.id)) return;

    final sourceRows =
        await (db.select(db.memoryEventSourceRows)..where(
              (row) =>
                  row.sessionId.equals(parent.id) &
                  row.branchId.equals(parent.id) &
                  row.eventId.isIn(events.map((event) => event.id)),
            ))
            .get();
    final sourcesByEvent = groupBy(sourceRows, (row) => row.eventId);
    final inheritedEvents = <String, MemoryEventRow>{};
    final inheritedSources = <MemoryEventSourceRow>[];
    for (final event in events) {
      if (!MemoryEventForkEvidence.verifies(
            event.forkEvidenceJson,
            child.messages,
          ) ||
          MemoryEventForkEvidence.decode(
            event.forkEvidenceJson,
          )!.any((stamp) => ambiguous.contains(stamp.messageId))) {
        continue;
      }
      final sources = sourcesByEvent[event.id];
      if (sources == null) continue;
      final eventId = _forkRowId('event', event.id, forkInstance);
      final copies = <MemoryEventSourceRow>[];
      final manifests = <MemorySourceManifest>[];
      final entryIds = <String>{};
      for (final source in sources) {
        final childEntryId = '${source.memoryEntryId}@${child.id}';
        final revision = MemoryEventRegistryRepo._currentSourceRevision(
          source,
          parentEntries[source.memoryEntryId],
          child.messages,
        );
        // The child's history is the verified parent prefix, in transcript
        // order. Message IDs, wall-clock times, and the model's ordinal are
        // not evidence of position. Reject ambiguous IDs even in the suffix.
        if (revision == null ||
            revision.messageIds.any(ambiguous.contains) ||
            !entryIds.add(source.memoryEntryId) ||
            MemoryEventRegistryRepo._currentSourceRevision(
                  source,
                  childEntries[childEntryId],
                  child.messages,
                ) !=
                revision) {
          break;
        }
        manifests.add(revision.sourceManifest!);
        copies.add(
          source.copyWith(
            id: _forkRowId('source', source.id, forkInstance),
            eventId: eventId,
            sessionId: child.id,
            branchId: child.id,
            memoryEntryId: childEntryId,
          ),
        );
      }
      if (copies.length != sources.length ||
          !MemoryEventRegistryRepo.boundaryMatchesSources(event, manifests)) {
        continue;
      }
      inheritedEvents[event.id] = event.copyWith(
        id: eventId,
        sessionId: child.id,
        branchId: child.id,
      );
      inheritedSources.addAll(copies);
    }
    if (inheritedEvents.isEmpty) return;

    final links = await getActiveLinks(
      sessionId: parent.id,
      branchId: parent.id,
    );
    final inheritedLinks = <MemoryEventLinkRow>[];
    for (final link in links) {
      final from = inheritedEvents[link.fromEventId];
      final to = inheritedEvents[link.toEventId];
      if (from == null ||
          to == null ||
          !MemoryEventForkEvidence.verifies(
            link.forkEvidenceJson,
            child.messages,
          ) ||
          MemoryEventForkEvidence.decode(
            link.forkEvidenceJson,
          )!.any((stamp) => ambiguous.contains(stamp.messageId))) {
        continue;
      }
      inheritedLinks.add(
        link.copyWith(
          id: _forkRowId('link', link.id, forkInstance),
          sessionId: child.id,
          branchId: child.id,
          fromEventId: from.id,
          toEventId: to.id,
        ),
      );
    }
    await db.batch((batch) {
      batch.insertAll(db.memoryEventRows, inheritedEvents.values);
      batch.insertAll(db.memoryEventSourceRows, inheritedSources);
      batch.insertAll(db.memoryEventLinkRows, inheritedLinks);
    });
  }

  static String _forkRowId(String kind, String sourceId, String forkInstance) =>
      'fork-$kind-${sha256.convert(utf8.encode(jsonEncode([forkInstance, sourceId])))}';
}
