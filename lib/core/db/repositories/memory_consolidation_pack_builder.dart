import 'dart:convert';

import 'package:drift/drift.dart';

import '../../llm/vector_math.dart';
import '../../llm/tokenizer.dart';
import '../../llm/memory_consolidation_follow_up.dart';
import '../../llm/memory_retrieval_mode.dart';
import '../app_db.dart';
import '../../models/memory_book.dart';
import '../../models/chat_message.dart';
import '../../models/memory_consolidation.dart';
import '../../models/memory_entry_revisions.dart';
import '../../models/memory_event_fork_evidence.dart';
import '../../models/memory_source_manifest.dart';
import '../../models/session_branch_identity.dart';
import 'embedding_repo.dart';
import 'memory_event_registry_repo.dart';
import 'chat_message_storage_repo.dart';

part 'memory_consolidation_pack_currentness.dart';

/// Builds the bounded, immutable input for one consolidation request.
///
/// Candidates are gathered through five independent channels, in plan
/// priority: direct registry links, participant/subject overlap between the
/// requested entry keys and event source entry keys, open obligations,
/// key/full-text hits, and vector similarity of the underlying memory
/// embeddings. Requested active MemoryBook entries are always included, and
/// anything that could not fit or could not be verified is explicit in
/// [MemoryConsolidationSourcePack.unexaminedOpenObligationIds].
class MemoryConsolidationPackBuilder {
  final AppDatabase db;

  const MemoryConsolidationPackBuilder(this.db);

  Future<({Map<String, MemoryEntry> entries, List<ChatMessage> history})?>
  _readSourceContext(
    String sessionId,
    String branchId, {
    bool requireRebuildMode = false,
  }) async {
    final row = await (db.select(
      db.memoryBookRows,
    )..where((item) => item.sessionId.equals(sessionId))).getSingleOrNull();
    if (row == null || (requireRebuildMode && !_isRebuildModeEnabled(row))) {
      return null;
    }
    final session = await (db.select(
      db.chatSessions,
    )..where((item) => item.sessionId.equals(sessionId))).getSingleOrNull();
    final identity = SessionBranchIdentity.fromSessionVarsJson(
      sessionId: sessionId,
      sessionVarsJson: session?.sessionVarsJson,
    );
    if (session == null || identity?.branchId != branchId) return null;
    final history = await ChatMessageStorageRepo(
      db,
    ).loadMessagesBySessionId(sessionId);
    final entries = _decodeEntries(row.entriesJson);
    if (history == null || entries == null) return null;
    return (entries: entries, history: history);
  }

  static bool _isRebuildModeEnabled(MemoryBookRow book) {
    try {
      final settings = MemoryBookSettings.fromJson(
        jsonDecode(book.settingsJson) as Map<String, dynamic>,
      );
      return settings.enabled &&
          MemoryRetrievalMode.fromValue(
            settings.memoryMode,
          ).isConsolidationMode;
    } on Object {
      return false;
    }
  }

  /// Looks up only branch-local entry identities and verifies the revisions
  /// against the branch's current transcript. Call inside the enqueue snapshot.
  Future<List<MemoryConsolidationSource>> getRebuildSources({
    required String sessionId,
    required String branchId,
    required List<String> memoryEntryIds,
  }) async {
    final context = await _readSourceContext(
      sessionId,
      branchId,
      requireRebuildMode: true,
    );
    if (context == null) return [];
    return [
      for (final entryId in memoryEntryIds)
        ?_sourceFromEntry(
          entry: context.entries[entryId],
          sessionId: sessionId,
          branchId: branchId,
          history: context.history,
          ref: 'entry:$entryId',
        ),
    ];
  }

  /// Preflight using the same transcript checks as pack creation. Explicit
  /// scans and their retries may use verified inherited entries in this book.
  Future<Map<String, MemoryConsolidationSource>> getVerifiedScanSources({
    required String sessionId,
    required String branchId,
    required Iterable<String> memoryEntryIds,
    bool includeInherited = false,
    bool requireConsolidationMode = false,
  }) async {
    if (branchId != sessionId || memoryEntryIds.isEmpty) return {};
    final context = await _readSourceContext(
      sessionId,
      branchId,
      requireRebuildMode: requireConsolidationMode,
    );
    if (context == null) return {};
    final sources = <String, MemoryConsolidationSource>{};
    for (final id in memoryEntryIds.toSet()) {
      final entry = context.entries[id];
      if (!includeInherited &&
          entry?.sourceManifest?.originSessionId != sessionId) {
        continue;
      }
      final source = _sourceFromEntry(
        entry: entry,
        sessionId: sessionId,
        branchId: branchId,
        history: context.history,
        ref: 'entry:$id',
      );
      if (source != null) sources[id] = source;
    }
    return sources;
  }

  Future<MemoryConsolidationSourcePack?> build({
    required String sessionId,
    required String branchId,
    required String proposedEventId,
    List<String>? proposedEventIds,
    required List<String> memoryEntryIds,
    int maxCandidates = 12,
    int maxContextCharacters = 120000,
    int? maxContextTokens,
    double vectorSimilarityThreshold = 0.4,
    bool selectedSourcesOnly = false,
    void Function(MemoryConsolidationFollowUp)? onFollowUp,
  }) async {
    if (sessionId.isEmpty ||
        branchId.isEmpty ||
        branchId != sessionId ||
        proposedEventId.isEmpty ||
        proposedEventId != proposedEventId.trim() ||
        maxCandidates < 1 ||
        maxContextCharacters < 1 ||
        !(vectorSimilarityThreshold >= 0 && vectorSimilarityThreshold <= 1)) {
      throw ArgumentError('Invalid consolidation pack bounds.');
    }
    final eventIds = proposedEventIds ?? [proposedEventId];
    if (eventIds.isEmpty ||
        eventIds.length > memoryEntryIds.length ||
        eventIds.toSet().length != eventIds.length ||
        eventIds.any((id) => id.trim().isEmpty || id != id.trim())) {
      throw ArgumentError('Invalid proposed event ID set.');
    }
    final context = await _readSourceContext(
      sessionId,
      branchId,
      requireRebuildMode: selectedSourcesOnly,
    );
    if (context == null) return null;
    final (:entries, :history) = context;

    final selectedSources = <MemoryConsolidationSource>[];
    final sourceRefs = <String>{};
    final sourceRefByIdentity = <String, String>{};
    for (final entryId in memoryEntryIds) {
      final source = _sourceFromEntry(
        entry: entries[entryId],
        sessionId: sessionId,
        branchId: branchId,
        history: history,
        ref: 'entry:$entryId',
      );
      if (source == null || !sourceRefs.add(source.ref)) return null;
      selectedSources.add(source);
      sourceRefByIdentity[_sourceIdentity(source)] = source.ref;
    }
    if (selectedSources.isEmpty) return null;
    final contextPackId =
        'consolidation:$sessionId:${DateTime.now().microsecondsSinceEpoch}';
    if (_exceedsContext(
      packId: contextPackId,
      sessionId: sessionId,
      branchId: branchId,
      proposedEventId: proposedEventId,
      proposedEventIds: eventIds,
      sources: selectedSources,
      candidates: const [],
      unexaminedOpenObligationIds: const [],
      maxContextCharacters: maxContextCharacters,
      maxContextTokens: maxContextTokens,
    )) {
      throw const MemoryConsolidationPackTooLargeException();
    }
    if (selectedSourcesOnly) {
      return MemoryConsolidationSourcePack(
        packId: contextPackId,
        sessionId: sessionId,
        branchId: branchId,
        proposedEventId: eventIds.first,
        proposedEventIds: eventIds,
        sources: selectedSources,
        candidates: const [],
        unexaminedOpenObligationIds: const [],
      );
    }

    final events = await MemoryEventRegistryRepo(
      db,
    ).getActiveEvents(sessionId: sessionId, branchId: branchId);
    final allocatedEventIds = _allocateEventIds(
      eventIds,
      existingIds: events.map((event) => event.id).toSet(),
    );
    final links =
        (await MemoryEventRegistryRepo(
              db,
            ).getActiveLinks(sessionId: sessionId, branchId: branchId))
            .where(
              (link) =>
                  !link.id.startsWith('fork-link-') ||
                  MemoryEventForkEvidence.verifies(
                    link.forkEvidenceJson,
                    history,
                  ),
            )
            .toList();
    final sourceRows = events.isEmpty
        ? const <MemoryEventSourceRow>[]
        : await (db.select(db.memoryEventSourceRows)..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.branchId.equals(branchId) &
                    row.eventId.isIn(
                      events.map((event) => event.id).toList(growable: false),
                    ),
              ))
              .get();

    final sourceByEvent = <String, List<MemoryConsolidationSource>>{};
    final incompleteEventIds = <String>{};
    for (final sourceRow in sourceRows) {
      final entry = entries[sourceRow.memoryEntryId];
      final source = _sourceFromRow(
        row: sourceRow,
        entry: entry,
        sessionId: sessionId,
        branchId: branchId,
        history: history,
      );
      if (source == null) {
        incompleteEventIds.add(sourceRow.eventId);
        continue;
      }
      sourceByEvent.putIfAbsent(sourceRow.eventId, () => []).add(source);
    }
    for (final event in events) {
      final sources = sourceByEvent[event.id];
      if (event.id.startsWith('fork-event-') &&
              !MemoryEventForkEvidence.verifies(
                event.forkEvidenceJson,
                history,
              ) ||
          incompleteEventIds.contains(event.id) ||
          sources == null ||
          sources.map((source) => source.memoryEntryId).toSet().length !=
              sources.length ||
          !MemoryEventRegistryRepo.boundaryMatchesSources(
            event,
            sources.map((source) => source.sourceManifest),
          )) {
        sourceByEvent.remove(event.id);
      }
    }

    final open = events.where(_isOpenObligation).toList();
    final allOpenIds = open.map((event) => event.id).toSet();
    final unavailableOpenObligations = <String>{};
    final directIds = <String>{};
    for (final link in links) {
      directIds
        ..add(link.fromEventId)
        ..add(link.toEventId);
    }
    final scoresByEvent = await _channelScores(
      memoryEntryIds: memoryEntryIds,
      entries: entries,
      sourceByEvent: sourceByEvent,
      vectorSimilarityThreshold: vectorSimilarityThreshold,
    );
    final baseOrder = <String, int>{
      for (var i = 0; i < events.length; i++) events[i].id: i,
    };
    int channelRank(MemoryEventRow event) {
      final score = scoresByEvent[event.id];
      if (directIds.contains(event.id)) return 0;
      if (score != null && score.sharedKeys > 0) return 1;
      if (_isOpenObligation(event)) return 2;
      if (score != null && score.fullTextHit) return 3;
      if (score != null && score.vectorScore >= vectorSimilarityThreshold) {
        return 4;
      }
      return 5;
    }

    final ordered = [...events]
      ..sort((a, b) {
        final rankA = channelRank(a);
        final rankB = channelRank(b);
        if (rankA != rankB) return rankA.compareTo(rankB);
        final scoreA = scoresByEvent[a.id];
        final scoreB = scoresByEvent[b.id];
        if (rankA == 1) {
          return (scoreB?.sharedKeys ?? 0).compareTo(scoreA?.sharedKeys ?? 0);
        }
        if (rankA == 2) {
          final byDate = a.createdAt.compareTo(b.createdAt);
          if (byDate != 0) return byDate;
          return (baseOrder[a.id] ?? 0).compareTo(baseOrder[b.id] ?? 0);
        }
        if (rankA == 4) {
          return (scoreB?.vectorScore ?? 0).compareTo(scoreA?.vectorScore ?? 0);
        }
        return (baseOrder[a.id] ?? 0).compareTo(baseOrder[b.id] ?? 0);
      });
    final candidates = <MemoryConsolidationEventCandidate>[];
    final selectedEventIds = <String>{};
    for (final event in ordered) {
      final sourcesForEvent = sourceByEvent[event.id];
      if (sourcesForEvent == null || sourcesForEvent.isEmpty) {
        if (_isOpenObligation(event)) unavailableOpenObligations.add(event.id);
        continue;
      }
      if (candidates.length >= maxCandidates) continue;
      final candidateSources = <String>{};
      final sourcesToAdd = <MemoryConsolidationSource>[];
      for (final source in sourcesForEvent) {
        final identity = _sourceIdentity(source);
        final existingRef = sourceRefByIdentity[identity];
        if (existingRef != null) {
          candidateSources.add(existingRef);
          continue;
        }
        sourcesToAdd.add(source);
        candidateSources.add(source.ref);
      }
      final linkedEventIds = [
        for (final link in links)
          if (link.fromEventId == event.id &&
              selectedEventIds.contains(link.toEventId))
            link.toEventId
          else if (link.toEventId == event.id &&
              selectedEventIds.contains(link.fromEventId))
            link.fromEventId,
      ];
      final candidate = MemoryConsolidationEventCandidate(
        id: event.id,
        kind: event.kind,
        description: event.description,
        state: event.state,
        sourceRefs: List.unmodifiable(candidateSources),
        linkedEventIds: linkedEventIds,
      );
      final prospectiveSources = [...selectedSources, ...sourcesToAdd];
      final prospectiveCandidates = [...candidates, candidate];
      final prospectiveSelectedOpenIds = {
        ...selectedEventIds.where(allOpenIds.contains),
        if (_isOpenObligation(event)) event.id,
      };
      final prospectiveUnexamined = {
        ...unavailableOpenObligations,
        ...allOpenIds.difference(prospectiveSelectedOpenIds),
      }.toList()..sort();
      if (_exceedsContext(
        packId: contextPackId,
        sessionId: sessionId,
        branchId: branchId,
        proposedEventId: proposedEventId,
        proposedEventIds: allocatedEventIds,
        sources: prospectiveSources,
        candidates: prospectiveCandidates,
        unexaminedOpenObligationIds: prospectiveUnexamined,
        maxContextCharacters: maxContextCharacters,
        maxContextTokens: maxContextTokens,
      )) {
        if (_isOpenObligation(event)) unavailableOpenObligations.add(event.id);
        continue;
      }
      selectedSources
        ..clear()
        ..addAll(prospectiveSources);
      for (final source in sourcesToAdd) {
        sourceRefs.add(source.ref);
        sourceRefByIdentity[_sourceIdentity(source)] = source.ref;
      }
      selectedEventIds.add(event.id);
      candidates.add(candidate);
    }

    final selectedOpenIds = candidates
        .where(
          (candidate) =>
              candidate.state == 'open' || candidate.state == 'continuing',
        )
        .map((candidate) => candidate.id)
        .toSet();
    final unexamined = <String>{
      ...unavailableOpenObligations,
      ...allOpenIds.difference(selectedOpenIds),
    };
    final unexaminedIds = unexamined.toList()..sort();
    if (_exceedsContext(
      packId: contextPackId,
      sessionId: sessionId,
      branchId: branchId,
      proposedEventId: proposedEventId,
      proposedEventIds: allocatedEventIds,
      sources: selectedSources,
      candidates: candidates,
      unexaminedOpenObligationIds: unexaminedIds,
      maxContextCharacters: maxContextCharacters,
      maxContextTokens: maxContextTokens,
    )) {
      throw const MemoryConsolidationPackTooLargeException();
    }
    bool relevantForRead(MemoryEventRow event) {
      final score = scoresByEvent[event.id];
      return _isOpenObligation(event) ||
          (score != null &&
              (score.sharedKeys > 0 ||
                  score.fullTextHit ||
                  score.vectorScore >= vectorSimilarityThreshold));
    }

    final remainder = onFollowUp == null
        ? <MemoryEventRow>[]
        : ordered
              .where(
                (event) =>
                    !selectedEventIds.contains(event.id) &&
                    relevantForRead(event),
              )
              .toList();
    final pack = MemoryConsolidationSourcePack(
      packId: contextPackId,
      sessionId: sessionId,
      branchId: branchId,
      proposedEventId: allocatedEventIds.first,
      proposedEventIds: allocatedEventIds,
      sources: selectedSources,
      candidates: candidates,
      unexaminedOpenObligationIds: unexaminedIds,
      unexaminedRelatedCandidateCount: remainder.length,
      frozenLinkIds: [
        for (final link in links)
          if (selectedEventIds.contains(link.fromEventId) &&
              selectedEventIds.contains(link.toEventId))
            link.id,
      ],
    );
    if (onFollowUp != null &&
        pack.sources.every(
          (source) => source.sourceManifest.originSessionId == sessionId,
        )) {
      final options = <MemoryConsolidationReadOption>[];
      final frozenByIdentity = {
        for (final source in pack.sources) _sourceIdentity(source): source,
      };
      var extraSourceCount = 0;
      for (final event in remainder) {
        if (options.length >= MemoryConsolidationFollowUp.maxOptions) break;
        final sources = sourceByEvent[event.id];
        if (sources == null ||
            sources.every(
              (source) =>
                  sourceRefByIdentity.containsKey(_sourceIdentity(source)),
            ) ||
            sources.any(
              (source) => source.sourceManifest.originSessionId != sessionId,
            )) {
          continue;
        }
        final newSources = sources
            .where(
              (source) =>
                  !frozenByIdentity.containsKey(_sourceIdentity(source)),
            )
            .toList();
        if (extraSourceCount + newSources.length >
            MemoryConsolidationFollowUp.maxNewSources) {
          continue;
        }
        final optionSources = [
          for (final source in sources)
            frozenByIdentity[_sourceIdentity(source)] ?? source,
        ];
        final option = MemoryConsolidationReadOption(
          MemoryConsolidationEventCandidate(
            id: event.id,
            kind: event.kind,
            description: event.description,
            state: event.state,
            sourceRefs: [for (final source in optionSources) source.ref],
          ),
          // Retain reused sources too: a model can select this option without
          // selecting an earlier option that shared the source.
          optionSources,
        );
        final trial = [...options, option];
        final expanded = MemoryConsolidationFollowUp(
          pack,
          trial,
        ).expand(trial, keepRemainderForBudget: true).toJsonString();
        if (expanded.length > maxContextCharacters ||
            (maxContextTokens != null &&
                estimateLiteralTextTokens(expanded) > maxContextTokens)) {
          continue;
        }
        options.add(option);
        extraSourceCount += newSources.length;
        for (final source in newSources) {
          frozenByIdentity[_sourceIdentity(source)] = source;
        }
      }
      if (options.isNotEmpty) {
        onFollowUp(MemoryConsolidationFollowUp(pack, options));
      }
    }
    return pack;
  }

  static List<String> _allocateEventIds(
    List<String> proposedIds, {
    required Set<String> existingIds,
  }) {
    final reserved = {...existingIds};
    return [
      for (final proposedId in proposedIds)
        _allocateEventId(proposedId, reserved),
    ];
  }

  static String _allocateEventId(String proposedId, Set<String> reserved) {
    if (reserved.add(proposedId)) return proposedId;
    var suffix = 1;
    while (true) {
      final ending = '-r$suffix';
      final maxBaseLength = 128 - ending.length;
      final base = proposedId.length <= maxBaseLength
          ? proposedId
          : proposedId.substring(0, maxBaseLength);
      final candidate = '$base$ending';
      if (reserved.add(candidate)) return candidate;
      suffix++;
    }
  }

  /// Scores every event through the participant/subject, full-text and vector
  /// channels. Direct links and open obligations are ranked separately in
  /// [build]; this method only computes the overlap-driven channels.
  Future<Map<String, _ChannelScore>> _channelScores({
    required List<String> memoryEntryIds,
    required Map<String, MemoryEntry> entries,
    required Map<String, List<MemoryConsolidationSource>> sourceByEvent,
    required double vectorSimilarityThreshold,
  }) async {
    final selectedKeys = <String>{};
    final selectedTokens = <String>{};
    for (final entryId in memoryEntryIds) {
      final entry = entries[entryId];
      if (entry == null) continue;
      for (final key in entry.keys) {
        final normalized = _normalizeText(key);
        if (normalized.isEmpty) continue;
        if (normalized.length >= 3) selectedKeys.add(normalized);
        for (final word in normalized.split(RegExp(r'[^a-z0-9а-яё]+'))) {
          if (word.length >= 4) selectedTokens.add(word);
        }
      }
    }
    final embeddingRepo = EmbeddingRepo(db);
    final selectedVectors = <List<List<double>>>[];
    for (final entryId in memoryEntryIds) {
      final row = await embeddingRepo.getByEntryId(entryId);
      final vectors = row == null ? null : embeddingRepo.decodeVectors(row);
      if (vectors != null && vectors.isNotEmpty) selectedVectors.add(vectors);
    }
    final vectorsByEntryId = <String, List<List<double>>?>{};

    Future<List<List<double>>?> entryVectors(String entryId) async {
      if (vectorsByEntryId.containsKey(entryId)) {
        return vectorsByEntryId[entryId];
      }
      final row = await embeddingRepo.getByEntryId(entryId);
      final vectors = row == null ? null : embeddingRepo.decodeVectors(row);
      final result = vectors == null || vectors.isEmpty ? null : vectors;
      vectorsByEntryId[entryId] = result;
      return result;
    }

    final scores = <String, _ChannelScore>{};
    for (final entry in sourceByEvent.entries) {
      var sharedKeys = 0;
      var fullTextHit = false;
      var vectorScore = 0.0;
      for (final source in entry.value) {
        final eventEntry = entries[source.memoryEntryId];
        if (eventEntry == null) continue;
        sharedKeys += eventEntry.keys
            .map(_normalizeText)
            .where(selectedKeys.contains)
            .length;
        if (!fullTextHit) {
          final haystack = '${eventEntry.title}\n${eventEntry.content}'
              .toLowerCase();
          fullTextHit = selectedTokens.any(haystack.contains);
        }
        if (selectedVectors.isNotEmpty) {
          final vectors = await entryVectors(source.memoryEntryId);
          if (vectors != null) {
            for (final selected in selectedVectors) {
              for (final query in selected) {
                for (final candidate in vectors) {
                  final score = cosineSimilarity(query, candidate);
                  if (score > vectorScore) vectorScore = score;
                }
              }
            }
          }
        }
      }
      scores[entry.key] = _ChannelScore(
        sharedKeys: sharedKeys,
        fullTextHit: fullTextHit,
        vectorScore: vectorScore,
      );
    }
    return scores;
  }

  static String _normalizeText(String value) => value.trim().toLowerCase();

  static Map<String, MemoryEntry>? _decodeEntries(String json) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is! List) return null;
      final entries = <String, MemoryEntry>{};
      for (final item in decoded) {
        if (item is! Map) return null;
        final entry = MemoryEntry.fromJson(Map<String, dynamic>.from(item));
        if (entries.containsKey(entry.id)) return null;
        entries[entry.id] = entry;
      }
      return entries;
    } on Object {
      return null;
    }
  }

  static MemoryConsolidationSource? _sourceFromEntry({
    required MemoryEntry? entry,
    required String sessionId,
    required String branchId,
    required List<ChatMessage> history,
    required String ref,
  }) {
    if (entry == null || entry.status != 'active') return null;
    if (MemoryEntryRevisions.isInherited(entry, sessionId) &&
        !MemoryEntryRevisions.verifiesStoryAt(entry, history)) {
      return null;
    }
    final revision = _activeRevision(entry);
    if (revision == null) return null;
    final manifest = revision.sourceManifest;
    if (manifest == null ||
        !_validManifest(entry, revision, manifest) ||
        manifest.validate(revision.messageIds, history) !=
            MemorySourceValidity.verified) {
      return null;
    }
    return MemoryConsolidationSource(
      ref: ref,
      sessionId: sessionId,
      branchId: branchId,
      memoryEntryId: entry.id,
      revisionId: revision.id,
      fingerprint: MemoryEventRegistryRepo.sourceFingerprint(
        revision,
        sourceSwipeId: entry.sourceSwipeId,
        sourceAgentSwipeId: entry.sourceAgentSwipeId,
      ),
      title: revision.title,
      content: revision.content,
      messageIds: revision.messageIds,
      sceneTime: _sceneTime(revision.messageIds, history),
      sourceSwipeId: entry.sourceSwipeId,
      sourceAgentSwipeId: entry.sourceAgentSwipeId,
      sourceManifest: manifest,
    );
  }

  static MemoryConsolidationSource? _sourceFromRow({
    required MemoryEventSourceRow row,
    required MemoryEntry? entry,
    required String sessionId,
    required String branchId,
    required List<ChatMessage> history,
  }) {
    if (entry == null || entry.status != 'active') return null;
    if (MemoryEntryRevisions.isInherited(entry, sessionId) &&
        !MemoryEntryRevisions.verifiesStoryAt(entry, history)) {
      return null;
    }
    final revision = MemoryEntryRevisions.findActive(entry, row.revisionId);
    if (revision == null) return null;
    final manifest = revision.sourceManifest;
    final storedManifest = _decodeManifest(row.sourceManifestJson);
    if (manifest == null ||
        !_validManifest(entry, revision, manifest) ||
        manifest.validate(revision.messageIds, history) !=
            MemorySourceValidity.verified ||
        storedManifest == null ||
        !storedManifest.sameSourceIdentity(manifest) ||
        row.fingerprint !=
            MemoryEventRegistryRepo.sourceFingerprint(
              revision,
              sourceSwipeId: row.sourceSwipeId,
              sourceAgentSwipeId: row.sourceAgentSwipeId,
            ) ||
        row.sourceSwipeId != entry.sourceSwipeId ||
        row.sourceAgentSwipeId != entry.sourceAgentSwipeId) {
      return null;
    }
    final messageIds = _decodeStringList(row.messageIdsJson);
    if (messageIds == null ||
        messageIds.length != revision.messageIds.length ||
        messageIds.asMap().entries.any(
          (item) => item.value != revision.messageIds[item.key],
        )) {
      return null;
    }
    return MemoryConsolidationSource(
      ref: 'event:${row.eventId}:source:${row.id}',
      sessionId: sessionId,
      branchId: branchId,
      memoryEntryId: entry.id,
      revisionId: revision.id,
      fingerprint: row.fingerprint,
      title: revision.title,
      content: revision.content,
      messageIds: messageIds,
      sceneTime: _sceneTime(messageIds, history),
      sourceSwipeId: row.sourceSwipeId,
      sourceAgentSwipeId: row.sourceAgentSwipeId,
      sourceManifest: manifest,
    );
  }

  /// The first durable Ledger clock stamp in story order is the source's scene
  /// point. Message IDs are opaque identifiers, so chronology comes from the
  /// session history rather than from parsing the IDs themselves.
  static String? _sceneTime(
    Iterable<String> messageIds,
    List<ChatMessage> history,
  ) {
    final selected = messageIds.toSet();
    for (final message in history) {
      if (!selected.contains(message.id)) continue;
      final time = message.time?.trim();
      if (time?.isNotEmpty == true) return time;
    }
    return null;
  }

  static MemoryEntryRevision? _activeRevision(MemoryEntry entry) {
    if (!MemoryEntryRevisions.isUsable(entry) ||
        entry.activeRevisionId == null) {
      return null;
    }
    return MemoryEntryRevisions.findActive(entry, entry.activeRevisionId!);
  }

  static bool _validManifest(
    MemoryEntry entry,
    MemoryEntryRevision revision,
    MemorySourceManifest manifest,
  ) =>
      manifest == entry.sourceManifest &&
      manifest.originSessionId.isNotEmpty &&
      !manifest.invalidated &&
      revision.messageIds.length == manifest.messages.length &&
      revision.messageIds.asMap().entries.every(
        (item) => manifest.messages[item.key].messageId == item.value,
      ) &&
      MemoryEntryRevisions.hasMatchingMessageIds(entry, revision);

  static String _sourceIdentity(MemoryConsolidationSource source) =>
      '${source.memoryEntryId}\u0000${source.revisionId}\u0000${source.fingerprint}';

  static int _serializedContextCharacters({
    required String packId,
    required String sessionId,
    required String branchId,
    required String proposedEventId,
    required List<String> proposedEventIds,
    required List<MemoryConsolidationSource> sources,
    required List<MemoryConsolidationEventCandidate> candidates,
    required List<String> unexaminedOpenObligationIds,
  }) => jsonEncode({
    'packId': packId,
    'sessionId': sessionId,
    'branchId': branchId,
    'proposedEventId': proposedEventId,
    'proposedEventIds': proposedEventIds,
    'proposedEventAllocations': [
      for (var i = 0; i < proposedEventIds.length; i++)
        {'eventId': proposedEventIds[i], 'sourceRef': sources[i].ref},
    ],
    'sources': sources.map((source) => source.toJson()).toList(),
    'candidates': candidates.map((candidate) => candidate.toJson()).toList(),
    'unexaminedOpenObligationIds': unexaminedOpenObligationIds,
  }).length;

  static bool _exceedsContext({
    required String packId,
    required String sessionId,
    required String branchId,
    required String proposedEventId,
    required List<String> proposedEventIds,
    required List<MemoryConsolidationSource> sources,
    required List<MemoryConsolidationEventCandidate> candidates,
    required List<String> unexaminedOpenObligationIds,
    required int maxContextCharacters,
    required int? maxContextTokens,
  }) {
    final chars = _serializedContextCharacters(
      packId: packId,
      sessionId: sessionId,
      branchId: branchId,
      proposedEventId: proposedEventId,
      proposedEventIds: proposedEventIds,
      sources: sources,
      candidates: candidates,
      unexaminedOpenObligationIds: unexaminedOpenObligationIds,
    );
    if (chars > maxContextCharacters) return true;
    if (maxContextTokens == null) return false;
    final json = jsonEncode({
      'packId': packId,
      'sessionId': sessionId,
      'branchId': branchId,
      'proposedEventId': proposedEventId,
      'proposedEventIds': proposedEventIds,
      'proposedEventAllocations': [
        for (var i = 0; i < proposedEventIds.length; i++)
          {'eventId': proposedEventIds[i], 'sourceRef': sources[i].ref},
      ],
      'sources': sources.map((source) => source.toJson()).toList(),
      'candidates': candidates.map((candidate) => candidate.toJson()).toList(),
      'unexaminedOpenObligationIds': unexaminedOpenObligationIds,
    });
    return estimateLiteralTextTokens(json) > maxContextTokens;
  }

  static List<String>? _decodeStringList(String json) {
    try {
      final value = jsonDecode(json);
      if (value is! List || value.any((item) => item is! String)) return null;
      return List<String>.from(value);
    } on Object {
      return null;
    }
  }

  static MemorySourceManifest? _decodeManifest(String json) {
    try {
      final value = jsonDecode(json);
      if (value is! Map) return null;
      return MemorySourceManifest.fromJson(Map<String, dynamic>.from(value));
    } on Object {
      return null;
    }
  }

  static bool _isOpenObligation(MemoryEventRow event) =>
      (event.kind == 'promise' || event.kind == 'agreement') &&
      (event.state == 'open' || event.state == 'continuing');
}

final class MemoryConsolidationPackTooLargeException implements Exception {
  const MemoryConsolidationPackTooLargeException();

  @override
  String toString() =>
      'A complete memory source does not fit the selected API context budget.';
}

class _ChannelScore {
  final int sharedKeys;
  final bool fullTextHit;
  final double vectorScore;

  const _ChannelScore({
    required this.sharedKeys,
    required this.fullTextHit,
    required this.vectorScore,
  });
}
