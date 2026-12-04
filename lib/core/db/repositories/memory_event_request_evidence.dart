part of 'memory_event_registry_repo.dart';

extension on MemoryEventRegistryRepo {
  Future<String?> _captureRequestEvidence(
    MemoryConsolidationSourcePack pack,
    String sessionId,
    Map<String, MemoryEntry> entries,
    List<ChatMessage> history,
  ) async {
    // Opaque obligation references without their context have no footprint.
    if (pack.sessionId != sessionId ||
        pack.branchId != sessionId ||
        pack.unexaminedOpenObligationIds.isNotEmpty) {
      return null;
    }
    final stamps = <MemorySourceStamp>[];
    for (final source in pack.sources) {
      if (source.sessionId != sessionId || source.branchId != sessionId) {
        return null;
      }
      final revision = MemoryEventRegistryRepo._currentSourceRevision(
        MemoryEventSourceRow(
          id: source.ref,
          eventId: '',
          sessionId: sessionId,
          branchId: sessionId,
          memoryEntryId: source.memoryEntryId,
          revisionId: source.revisionId,
          fingerprint: source.fingerprint,
          sourceManifestJson: jsonEncode(
            source.sourceManifest.toSourceIdentityJson(),
          ),
          messageIdsJson: jsonEncode(source.messageIds),
          sourceSwipeId: source.sourceSwipeId,
          sourceAgentSwipeId: source.sourceAgentSwipeId,
        ),
        entries[source.memoryEntryId],
        history,
      );
      if (revision == null ||
          !MemoryEntryRevisions.hasGeneratedStory(revision) ||
          revision.title != source.title ||
          revision.content != source.content) {
        return null;
      }
      final ids = source.messageIds.toSet();
      final sceneTime = history
          .where((message) => ids.contains(message.id))
          .map((message) => message.time?.trim())
          .firstWhereOrNull((time) => time?.isNotEmpty == true);
      if (sceneTime != source.sceneTime) return null;
      stamps.addAll(source.sourceManifest.messages);
    }
    if (pack.candidates.isNotEmpty) {
      final candidates = {
        for (final row in await getActiveEvents(
          sessionId: sessionId,
          branchId: sessionId,
        ))
          row.id: row,
      };
      final frozenLinkIds = pack.frozenLinkIds?.toSet();
      final links = (await getActiveLinks(
        sessionId: sessionId,
        branchId: sessionId,
      )).where((link) => frozenLinkIds?.contains(link.id) == true).toList();
      if (frozenLinkIds != null && links.length != frozenLinkIds.length) {
        return null;
      }
      for (final candidate in pack.candidates) {
        final row = candidates[candidate.id];
        if (row == null ||
            row.description != candidate.description ||
            row.kind != candidate.kind ||
            row.state != candidate.state ||
            !MemoryEventForkEvidence.verifies(row.forkEvidenceJson, history)) {
          return null;
        }
        stamps.addAll(MemoryEventForkEvidence.decode(row.forkEvidenceJson)!);
        for (final linkedId in candidate.linkedEventIds) {
          final connecting = links.where(
            (link) =>
                (link.fromEventId == candidate.id &&
                    link.toEventId == linkedId) ||
                (link.toEventId == candidate.id &&
                    link.fromEventId == linkedId),
          );
          if (connecting.isEmpty) return null;
          for (final link in connecting) {
            if (!MemoryEventForkEvidence.verifies(
              link.forkEvidenceJson,
              history,
            )) {
              return null;
            }
            stamps.addAll(
              MemoryEventForkEvidence.decode(link.forkEvidenceJson)!,
            );
          }
        }
      }
    }
    return MemoryEventForkEvidence.encode(history, stamps);
  }
}
