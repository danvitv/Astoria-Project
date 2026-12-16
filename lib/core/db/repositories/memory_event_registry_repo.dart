import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';

import '../../models/memory_book.dart';
import '../../models/chat_message.dart';
import '../../models/memory_entry_revisions.dart';
import '../../models/memory_consolidation.dart';
import '../../models/memory_event_fork_evidence.dart';
import '../../models/memory_event_semantics.dart';
import '../../models/memory_source_manifest.dart';
import '../../models/session_branch_identity.dart';
import '../app_db.dart';
import 'chat_message_storage_repo.dart';

part 'memory_event_branch_transfer.dart';
part 'memory_event_request_evidence.dart';

class MemoryEventSourceInput {
  final String id;
  final String memoryEntryId;
  final String revisionId;
  final String fingerprint;
  final List<String> messageIds;
  final int sourceSwipeId;
  final int sourceAgentSwipeId;

  const MemoryEventSourceInput({
    required this.id,
    required this.memoryEntryId,
    required this.revisionId,
    required this.fingerprint,
    this.messageIds = const [],
    this.sourceSwipeId = 0,
    this.sourceAgentSwipeId = 0,
  });
}

class MemoryEventInput {
  final String id;
  final String sessionId;
  final String branchId;
  final String kind;
  final String description;
  final String state;
  final String? boundaryMessageId;
  final int? boundarySwipeId;
  final int? boundaryAgentSwipeId;
  final int? boundaryOrdinal;
  final List<MemoryEventSourceInput> sources;
  final MemoryEventSemantics? semantics;

  const MemoryEventInput({
    required this.id,
    required this.sessionId,
    required this.branchId,
    required this.kind,
    required this.description,
    required this.state,
    required this.sources,
    this.boundaryMessageId,
    this.boundarySwipeId,
    this.boundaryAgentSwipeId,
    this.boundaryOrdinal,
    this.semantics,
  });
}

class MemoryEventLinkInput {
  final String id;
  final String fromEventId;
  final String toEventId;
  final String relation;

  const MemoryEventLinkInput({
    required this.id,
    required this.fromEventId,
    required this.toEventId,
    required this.relation,
  });
}

class _PackageAcceptAborted implements Exception {
  const _PackageAcceptAborted();
}

/// Persistence boundary for accepted event-registry facts. Model output must
/// be parsed and reviewed before it reaches this repository.
class MemoryEventRegistryRepo {
  final AppDatabase db;

  const MemoryEventRegistryRepo(this.db);

  /// Clears accepted history and old package requests together so a fresh scan
  /// can enqueue the same sources. Remote application uses the sync repo's
  /// narrower deletion instead.
  Future<void> clearForRebuild(String sessionId) => db.transaction(() async {
    final session = await (db.select(
      db.chatSessions,
    )..where((row) => row.sessionId.equals(sessionId))).getSingleOrNull();
    if (session == null) throw StateError('Chat session no longer exists');

    final jobs = db.selectOnly(db.memoryConsolidationJobRows)
      ..addColumns([db.memoryConsolidationJobRows.id])
      ..where(db.memoryConsolidationJobRows.sessionId.equals(sessionId));
    await (db.delete(
      db.memoryConsolidationJobItemRows,
    )..where((row) => row.jobId.isInQuery(jobs))).go();
    await (db.delete(
      db.memoryConsolidationJobRows,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await deleteAcceptedHistory(sessionId);
  });

  Future<void> deleteAcceptedHistory(String sessionId) =>
      db.transaction(() async {
        await (db.delete(
          db.memoryEventReplacementRows,
        )..where((row) => row.sessionId.equals(sessionId))).go();
        await (db.delete(
          db.memoryEventInvalidationRows,
        )..where((row) => row.sessionId.equals(sessionId))).go();
        await (db.delete(
          db.memoryEventLinkRows,
        )..where((row) => row.sessionId.equals(sessionId))).go();
        await (db.delete(
          db.memoryEventSourceRows,
        )..where((row) => row.sessionId.equals(sessionId))).go();
        await (db.delete(
          db.memoryEventRows,
        )..where((row) => row.sessionId.equals(sessionId))).go();
      });

  static const eventKinds = {
    'promise',
    'agreement',
    'action',
    'result',
    'cancellation',
    'change',
  };
  static const eventStates = {
    'open',
    'completed',
    'cancelled',
    'continuing',
    'contradiction',
  };
  static const relations = {
    'continues',
    'fulfills',
    'cancels',
    'contradicts',
    'confirms',
    'independent_similarity',
  };

  /// The boundary stamp must be among the event's verified sources. The
  /// ordinal is model metadata, not a durable index into the transcript.
  static bool boundaryMatchesSources(
    MemoryEventRow event,
    Iterable<MemorySourceManifest> manifests,
  ) {
    if (event.boundaryMessageId == null) {
      return event.boundarySwipeId == null &&
          event.boundaryAgentSwipeId == null &&
          event.boundaryOrdinal == null;
    }
    return (event.boundaryOrdinal ?? -1) >= 0 &&
        manifests
            .expand((manifest) => manifest.messages)
            .any(
              (stamp) =>
                  stamp.messageId == event.boundaryMessageId &&
                  stamp.swipeId == event.boundarySwipeId &&
                  stamp.agentSwipeId == event.boundaryAgentSwipeId,
            );
  }

  Future<List<MemoryEventRow>> getActiveEvents({
    required String sessionId,
    required String branchId,
    Set<String>? eventIds,
  }) async {
    final rows =
        await (db.select(db.memoryEventRows)
              ..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.branchId.equals(branchId) &
                    row.status.equals('active') &
                    (eventIds == null
                        ? const Constant(true)
                        : row.id.isIn(eventIds)),
              )
              ..orderBy([(row) => OrderingTerm(expression: row.acceptedAt)]))
            .get();
    final invalidated = await _invalidatedIds(sessionId, branchId, 'event');
    return rows.where((row) => !invalidated.contains(row.id)).toList();
  }

  /// Accepted coverage excludes invalidated events, just like retrieval.
  Future<Set<String>> getCoveredEntryIds({
    required String sessionId,
    required String branchId,
  }) async {
    final events = await getActiveEvents(
      sessionId: sessionId,
      branchId: branchId,
    );
    if (events.isEmpty) return const <String>{};
    final rows =
        await (db.select(db.memoryEventSourceRows)..where(
              (row) =>
                  row.sessionId.equals(sessionId) &
                  row.branchId.equals(branchId) &
                  row.eventId.isIn(events.map((event) => event.id)),
            ))
            .get();
    return rows.map((row) => row.memoryEntryId).toSet();
  }

  /// Accepted events keep no message timeline of their own: their sources do.
  /// This groups the source rows by event so a read-only viewer can caption
  /// each event with the message range it was consolidated from. Coverage
  /// questions stay with [getCoveredEntryIds]; this is display data.
  Future<Map<String, List<MemoryEventSourceRow>>> getActiveEventSources({
    required String sessionId,
    required String branchId,
  }) async {
    final events = await getActiveEvents(
      sessionId: sessionId,
      branchId: branchId,
    );
    if (events.isEmpty) return const {};
    final rows =
        await (db.select(db.memoryEventSourceRows)..where(
              (row) =>
                  row.sessionId.equals(sessionId) &
                  row.branchId.equals(branchId) &
                  row.eventId.isIn(events.map((event) => event.id)),
            ))
            .get();
    return {
      for (final event in events)
        event.id: rows.where((row) => row.eventId == event.id).toList(),
    };
  }

  Future<List<MemoryEventLinkRow>> getActiveLinks({
    required String sessionId,
    required String branchId,
    Set<String>? linkIds,
  }) async {
    final rows =
        await (db.select(db.memoryEventLinkRows)
              ..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.branchId.equals(branchId) &
                    row.status.equals('active') &
                    (linkIds == null
                        ? const Constant(true)
                        : row.id.isIn(linkIds)),
              )
              ..orderBy([(row) => OrderingTerm(expression: row.acceptedAt)]))
            .get();
    final invalidatedLinks = await _invalidatedIds(sessionId, branchId, 'link');
    final invalidatedEvents = await _invalidatedIds(
      sessionId,
      branchId,
      'event',
    );
    return rows
        .where(
          (row) =>
              !invalidatedLinks.contains(row.id) &&
              !invalidatedEvents.contains(row.fromEventId) &&
              !invalidatedEvents.contains(row.toEventId),
        )
        .toList();
  }

  Future<List<MemoryEventInvalidationRow>> getInvalidations({
    required String sessionId,
    required String branchId,
  }) =>
      (db.select(db.memoryEventInvalidationRows)
            ..where(
              (row) =>
                  row.sessionId.equals(sessionId) &
                  row.branchId.equals(branchId),
            )
            ..orderBy([
              (row) => OrderingTerm.asc(row.createdAt),
              (row) => OrderingTerm.asc(row.id),
            ]))
          .get();

  /// Historical-only, even when the successor has since been invalidated.
  Future<List<MemoryEventReplacementRow>> getReplacementEdges({
    required String sessionId,
    required String branchId,
  }) async {
    final replacements = db.memoryEventReplacementRows;
    final original = db.alias(db.memoryEventRows, 'replacement_original');
    final successor = db.alias(db.memoryEventRows, 'replacement_successor');
    final invalidation = db.memoryEventInvalidationRows;
    final invalidated = db.selectOnly(invalidation)
      ..addColumns([invalidation.targetId])
      ..where(
        invalidation.sessionId.equals(sessionId) &
            invalidation.branchId.equals(branchId) &
            invalidation.targetType.equals('event'),
      );
    final query =
        db.select(replacements).join([
            innerJoin(
              original,
              original.id.equalsExp(replacements.originalEventId) &
                  original.sessionId.equals(sessionId) &
                  original.branchId.equals(branchId) &
                  original.status.equals('active'),
            ),
            innerJoin(
              successor,
              successor.id.equalsExp(replacements.successorEventId) &
                  successor.sessionId.equals(sessionId) &
                  successor.branchId.equals(branchId) &
                  successor.status.equals('active'),
            ),
          ])
          ..where(
            replacements.sessionId.equals(sessionId) &
                replacements.branchId.equals(branchId) &
                replacements.originalEventId.isInQuery(invalidated),
          )
          ..orderBy([
            OrderingTerm.asc(replacements.acceptedAt),
            OrderingTerm.asc(replacements.successorEventId),
          ]);
    return [for (final row in await query.get()) row.readTable(replacements)];
  }

  /// Historical accepted rows with their recorded event invalidations. Links
  /// have separate invalidation records, and shared sources imply no lineage.
  Future<
    List<
      ({
        MemoryEventRow event,
        List<MemoryEventInvalidationRow> invalidations,
        List<MemoryEventRow> replacements,
      })
    >
  >
  getInvalidatedEventHistory({
    required String sessionId,
    required String branchId,
  }) => db.transaction(() async {
    final byEvent = <String, List<MemoryEventInvalidationRow>>{};
    for (final invalidation in await getInvalidations(
      sessionId: sessionId,
      branchId: branchId,
    )) {
      if (invalidation.targetType == 'event') {
        byEvent.putIfAbsent(invalidation.targetId, () => []).add(invalidation);
      }
    }
    if (byEvent.isEmpty) return [];
    final events =
        await (db.select(db.memoryEventRows)
              ..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.branchId.equals(branchId),
              )
              ..orderBy([
                (row) => OrderingTerm.desc(row.acceptedAt),
                (row) => OrderingTerm.asc(row.id),
              ]))
            .get();
    final eventsById = {for (final event in events) event.id: event};
    final replacementsByOriginal = <String, List<MemoryEventRow>>{};
    for (final edge in await getReplacementEdges(
      sessionId: sessionId,
      branchId: branchId,
    )) {
      if (eventsById[edge.successorEventId] case final successor?) {
        replacementsByOriginal
            .putIfAbsent(edge.originalEventId, () => [])
            .add(successor);
      }
    }
    return [
      for (final event in events)
        if (byEvent[event.id] case final invalidations?)
          (
            event: event,
            invalidations: List.unmodifiable(invalidations),
            replacements: List.unmodifiable(
              replacementsByOriginal[event.id] ?? [],
            ),
          ),
    ];
  });

  /// The recorded source identities of one invalidated event, without reading
  /// any historic entry revision as current evidence.
  Future<List<String>> getInvalidatedEventSourceEntryIds({
    required String sessionId,
    required String branchId,
    required String eventId,
  }) async {
    final events = db.memoryEventRows;
    final invalidations = db.memoryEventInvalidationRows;
    final sources = db.memoryEventSourceRows;
    final query = db.selectOnly(sources, distinct: true)
      ..addColumns([sources.memoryEntryId])
      ..join([
        innerJoin(
          events,
          events.id.equalsExp(sources.eventId) &
              events.sessionId.equalsExp(sources.sessionId) &
              events.branchId.equalsExp(sources.branchId),
        ),
        innerJoin(
          invalidations,
          invalidations.targetId.equalsExp(events.id) &
              invalidations.sessionId.equalsExp(events.sessionId) &
              invalidations.branchId.equalsExp(events.branchId) &
              invalidations.targetType.equals('event'),
        ),
      ])
      ..where(
        sources.sessionId.equals(sessionId) &
            sources.branchId.equals(branchId) &
            sources.eventId.equals(eventId),
      )
      ..orderBy([OrderingTerm.asc(sources.memoryEntryId)]);
    return [
      for (final row in await query.get()) row.read(sources.memoryEntryId)!,
    ];
  }

  /// Records provenance invalidation for accepted events that reference any
  /// of [memoryEntryIds]. The registry rows remain immutable; this method is
  /// intentionally safe to call inside the caller's transaction.
  Future<void> invalidateForMemoryEntries({
    required String sessionId,
    required String branchId,
    required Iterable<String> memoryEntryIds,
    required String reason,
  }) async {
    final entryIds = memoryEntryIds.where((id) => id.isNotEmpty).toSet();
    if (sessionId.isEmpty || branchId.isEmpty || entryIds.isEmpty) return;
    final sourceRows =
        await (db.select(db.memoryEventSourceRows)..where(
              (row) =>
                  row.sessionId.equals(sessionId) &
                  row.branchId.equals(branchId) &
                  row.memoryEntryId.isIn(entryIds),
            ))
            .get();
    if (sourceRows.isEmpty) return;
    final affectedEventIds = sourceRows.map((row) => row.eventId).toSet();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    for (final source in sourceRows) {
      await _insertInvalidation(
        sessionId: sessionId,
        branchId: branchId,
        targetType: 'event',
        targetId: source.eventId,
        causeMemoryEntryId: source.memoryEntryId,
        reason: reason,
        createdAt: now,
      );
    }
    final links =
        await (db.select(db.memoryEventLinkRows)..where(
              (row) =>
                  row.sessionId.equals(sessionId) &
                  row.branchId.equals(branchId) &
                  (row.fromEventId.isIn(affectedEventIds) |
                      row.toEventId.isIn(affectedEventIds)),
            ))
            .get();
    for (final link in links) {
      await _insertInvalidation(
        sessionId: sessionId,
        branchId: branchId,
        targetType: 'link',
        targetId: link.id,
        reason: 'endpoint_$reason',
        createdAt: now,
      );
    }
  }

  /// Rechecks immutable accepted sources after cloud chat/Memory Book apply.
  /// Rows remain historical evidence; only their active projection is
  /// invalidated when the current source snapshot no longer proves them.
  Future<void> reconcileCurrentSources(String sessionId) =>
      db.transaction(() async {
        final session = await (db.select(
          db.chatSessions,
        )..where((row) => row.sessionId.equals(sessionId))).getSingleOrNull();
        if (session == null) return;
        final branchIdentity = SessionBranchIdentity.fromSessionVarsJson(
          sessionId: sessionId,
          sessionVarsJson: session.sessionVarsJson,
        );
        if (branchIdentity == null) return;
        final branchId = branchIdentity.branchId;
        final history = await ChatMessageStorageRepo(
          db,
        ).loadMessagesBySessionId(sessionId);
        final entries = await _readEntries(sessionId);
        final events =
            await (db.select(db.memoryEventRows)..where(
                  (row) =>
                      row.sessionId.equals(sessionId) &
                      row.branchId.equals(branchId) &
                      row.status.equals('active'),
                ))
                .get();
        final invalidated = await _invalidatedIds(sessionId, branchId, 'event');
        for (final event in events) {
          if (invalidated.contains(event.id)) continue;
          final sources =
              await (db.select(db.memoryEventSourceRows)..where(
                    (row) =>
                        row.eventId.equals(event.id) &
                        row.sessionId.equals(sessionId) &
                        row.branchId.equals(branchId),
                  ))
                  .get();
          if (sources.isEmpty) continue;
          final current =
              history != null &&
              entries != null &&
              await _hasCurrentEventSources(
                event: event,
                entries: entries,
                history: history,
              );
          if (current) continue;
          final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
          await _insertInvalidation(
            sessionId: sessionId,
            branchId: branchId,
            targetType: 'event',
            targetId: event.id,
            reason: 'source_context_changed',
            createdAt: now,
          );
          final links =
              await (db.select(db.memoryEventLinkRows)..where(
                    (row) =>
                        row.sessionId.equals(sessionId) &
                        row.branchId.equals(branchId) &
                        (row.fromEventId.equals(event.id) |
                            row.toEventId.equals(event.id)),
                  ))
                  .get();
          for (final link in links) {
            await _insertInvalidation(
              sessionId: sessionId,
              branchId: branchId,
              targetType: 'link',
              targetId: link.id,
              reason: 'endpoint_source_context_changed',
              createdAt: now,
            );
          }
        }
      });

  Future<void> _insertInvalidation({
    required String sessionId,
    required String branchId,
    required String targetType,
    required String targetId,
    String? causeMemoryEntryId,
    required String reason,
    required int createdAt,
  }) => db
      .into(db.memoryEventInvalidationRows)
      .insert(
        MemoryEventInvalidationRowsCompanion.insert(
          sessionId: sessionId,
          branchId: branchId,
          targetType: targetType,
          targetId: targetId,
          causeMemoryEntryId: Value(causeMemoryEntryId),
          reason: reason,
          createdAt: createdAt,
        ),
        mode: InsertMode.insertOrIgnore,
      );

  Future<Set<String>> _invalidatedIds(
    String sessionId,
    String branchId,
    String targetType,
  ) async =>
      (await (db.select(db.memoryEventInvalidationRows)..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.branchId.equals(branchId) &
                    row.targetType.equals(targetType),
              ))
              .get())
          .map((row) => row.targetId)
          .toSet();

  /// Rechecks every source inside the same transaction that inserts the event.
  /// Returns false if a source changed or an ID is already occupied.
  Future<bool> accept({
    required MemoryEventInput event,
    List<MemoryEventLinkInput> links = const [],
    required bool Function() isCurrent,
    String acceptedBy = 'user',
    MemoryConsolidationSourcePack? boundedRequest,
  }) => _accept(
    event: event,
    links: links,
    isCurrent: isCurrent,
    acceptedBy: acceptedBy,
    boundedRequest: boundedRequest,
  );

  Future<bool> _accept({
    required MemoryEventInput event,
    List<MemoryEventLinkInput> links = const [],
    required bool Function() isCurrent,
    required String acceptedBy,
    MemoryConsolidationSourcePack? boundedRequest,
    String? packageEvidence,
  }) async {
    _validateEvent(event, links);
    final normalizedAcceptedBy = acceptedBy.trim();
    if (normalizedAcceptedBy.isEmpty || normalizedAcceptedBy.length > 128) {
      throw ArgumentError('Invalid event acceptor.');
    }
    return db.transaction(() async {
      if (!isCurrent()) return false;
      final session =
          await (db.select(db.chatSessions)
                ..where((row) => row.sessionId.equals(event.sessionId)))
              .getSingleOrNull();
      final branchIdentity = SessionBranchIdentity.fromSessionVarsJson(
        sessionId: event.sessionId,
        sessionVarsJson: session?.sessionVarsJson,
      );
      if (session == null ||
          branchIdentity == null ||
          branchIdentity.branchId != event.branchId ||
          !isCurrent()) {
        return false;
      }
      final history = await ChatMessageStorageRepo(
        db,
      ).loadMessagesBySessionId(event.sessionId);
      if (history == null) return false;
      final existing = await (db.select(
        db.memoryEventRows,
      )..where((row) => row.id.equals(event.id))).getSingleOrNull();
      if (existing != null) return false;

      final entries = await _readEntries(event.sessionId);
      if (entries == null || !isCurrent()) return false;
      final forkEvidence = boundedRequest == null
          ? packageEvidence
          : await _captureRequestEvidence(
              boundedRequest,
              event.sessionId,
              entries,
              history,
            );
      final sourceMessageIds = <String>{};
      final citedSourceTexts = <String, String>{};
      for (final source in event.sources) {
        final entry = entries[source.memoryEntryId];
        if (entry == null ||
            entry.status != 'active' ||
            entry.sourceManifest?.invalidated == true ||
            !MemoryEntryRevisions.isUsable(entry) ||
            (MemoryEntryRevisions.isInherited(entry, event.sessionId) &&
                !MemoryEntryRevisions.verifiesStoryAt(entry, history))) {
          return false;
        }
        final revision = MemoryEntryRevisions.findActive(
          entry,
          source.revisionId,
        );
        final manifest = revision?.sourceManifest;
        if (revision == null ||
            !const ListEquality<String>().equals(
              revision.messageIds,
              source.messageIds,
            ) ||
            !MemoryEntryRevisions.hasMatchingMessageIds(entry, revision) ||
            manifest == null ||
            manifest.originSessionId.isEmpty ||
            manifest.invalidated ||
            manifest != entry.sourceManifest ||
            manifest.validate(source.messageIds, history) !=
                MemorySourceValidity.verified ||
            !const ListEquality<String>().equals(
              manifest.messages.map((stamp) => stamp.messageId).toList(),
              source.messageIds,
            ) ||
            source.sourceSwipeId != entry.sourceSwipeId ||
            source.sourceAgentSwipeId != entry.sourceAgentSwipeId ||
            _fingerprint(
                  revision,
                  sourceSwipeId: source.sourceSwipeId,
                  sourceAgentSwipeId: source.sourceAgentSwipeId,
                ) !=
                source.fingerprint) {
          return false;
        }
        sourceMessageIds.addAll(source.messageIds);
        citedSourceTexts[source.fingerprint] = revision.content;
      }
      final semantics = event.semantics;
      if (semantics != null && !semantics.isSupportedBy(citedSourceTexts)) {
        return false;
      }
      if (event.boundaryMessageId != null &&
          (!sourceMessageIds.contains(event.boundaryMessageId) ||
              event.boundarySwipeId == null ||
              event.boundaryAgentSwipeId == null ||
              event.boundaryOrdinal == null ||
              event.boundaryOrdinal! < 0 ||
              !event.sources.any((source) {
                final manifest = entries[source.memoryEntryId]!.sourceManifest!;
                return manifest.messages.any(
                  (stamp) =>
                      stamp.messageId == event.boundaryMessageId &&
                      stamp.swipeId == event.boundarySwipeId &&
                      stamp.agentSwipeId == event.boundaryAgentSwipeId,
                );
              }))) {
        return false;
      }
      final expectedStamps = MemoryEventForkEvidence.decode(
        forkEvidence,
      )?.map((stamp) => stamp.messageId).toSet();
      final verifiedForkEvidence =
          expectedStamps?.containsAll(sourceMessageIds) == true
          ? forkEvidence
          : null;
      for (final link in links) {
        final ids = {link.fromEventId, link.toEventId};
        if (!ids.contains(event.id)) return false;
        final otherId = ids.firstWhere((id) => id != event.id);
        final endpoints =
            await (db.select(db.memoryEventRows)..where(
                  (row) =>
                      row.id.equals(otherId) &
                      row.sessionId.equals(event.sessionId) &
                      row.branchId.equals(event.branchId) &
                      row.status.equals('active'),
                ))
                .get();
        if (!isCurrent() ||
            endpoints.length != 1 ||
            endpoints.single.id != otherId ||
            !await _hasCurrentEventSources(
              event: endpoints.single,
              entries: entries,
              history: history,
            )) {
          return false;
        }
      }
      if (!isCurrent()) return false;
      final sourceIds = event.sources.map((source) => source.id).toSet();
      final linkIds = links.map((link) => link.id).toSet();
      final occupiedSourceIds = await (db.select(
        db.memoryEventSourceRows,
      )..where((row) => row.id.isIn(sourceIds))).get();
      final occupiedLinkIds = await (db.select(
        db.memoryEventLinkRows,
      )..where((row) => row.id.isIn(linkIds))).get();
      if (occupiedSourceIds.isNotEmpty ||
          occupiedLinkIds.isNotEmpty ||
          sourceIds.length != event.sources.length ||
          linkIds.length != links.length ||
          sourceIds.intersection(linkIds).isNotEmpty ||
          sourceIds.contains(event.id) ||
          linkIds.contains(event.id)) {
        return false;
      }
      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      await db
          .into(db.memoryEventRows)
          .insert(
            MemoryEventRowsCompanion.insert(
              id: event.id,
              sessionId: event.sessionId,
              branchId: event.branchId,
              kind: event.kind,
              description: event.description.trim(),
              semanticsJson: Value(
                semantics == null ? null : jsonEncode(semantics.toJson()),
              ),
              state: event.state,
              boundaryMessageId: Value(event.boundaryMessageId),
              boundarySwipeId: Value(event.boundarySwipeId),
              boundaryAgentSwipeId: Value(event.boundaryAgentSwipeId),
              boundaryOrdinal: Value(event.boundaryOrdinal),
              acceptedAt: now,
              acceptedBy: Value(normalizedAcceptedBy),
              forkEvidenceJson: Value(verifiedForkEvidence),
              createdAt: now,
            ),
          );
      for (final source in event.sources) {
        final revision = MemoryEntryRevisions.find(
          entries[source.memoryEntryId]!,
          source.revisionId,
        )!;
        await db
            .into(db.memoryEventSourceRows)
            .insert(
              MemoryEventSourceRowsCompanion.insert(
                id: source.id,
                eventId: event.id,
                sessionId: event.sessionId,
                branchId: event.branchId,
                memoryEntryId: source.memoryEntryId,
                revisionId: source.revisionId,
                fingerprint: _fingerprint(
                  revision,
                  sourceSwipeId: source.sourceSwipeId,
                  sourceAgentSwipeId: source.sourceAgentSwipeId,
                ),
                sourceManifestJson: Value(
                  jsonEncode(revision.sourceManifest!.toSourceIdentityJson()),
                ),
                messageIdsJson: Value(jsonEncode(source.messageIds)),
                sourceSwipeId: Value(source.sourceSwipeId),
                sourceAgentSwipeId: Value(source.sourceAgentSwipeId),
              ),
            );
      }
      for (final link in links) {
        await db
            .into(db.memoryEventLinkRows)
            .insert(
              MemoryEventLinkRowsCompanion.insert(
                id: link.id,
                sessionId: event.sessionId,
                branchId: event.branchId,
                fromEventId: link.fromEventId,
                toEventId: link.toEventId,
                relation: link.relation,
                acceptedAt: now,
                forkEvidenceJson: Value(verifiedForkEvidence),
              ),
            );
      }
      return true;
    });
  }

  /// Atomically accepts a reviewed package containing several independent
  /// events and links between those events or existing current endpoints.
  Future<bool> acceptPackage({
    required List<MemoryEventInput> events,
    required List<MemoryEventLinkInput> links,
    required bool Function() isCurrent,
    String acceptedBy = 'user',
    MemoryConsolidationSourcePack? boundedRequest,
  }) async {
    try {
      return await db.transaction(() async {
        if (events.isEmpty || events.length > 100) {
          throw ArgumentError('Package must contain between 1 and 100 events.');
        }
        final eventIds = events.map((event) => event.id).toSet();
        if (eventIds.length != events.length ||
            events.any(
              (event) =>
                  event.sessionId != events.first.sessionId ||
                  event.branchId != events.first.branchId,
            )) {
          throw ArgumentError(
            'Package events must be unique and share one branch.',
          );
        }
        final linkIds = links.map((link) => link.id).toSet();
        final sourceIds = {
          for (final event in events)
            for (final source in event.sources) source.id,
        };
        if (linkIds.length != links.length ||
            sourceIds.length !=
                events.fold<int>(
                  0,
                  (count, event) => count + event.sources.length,
                ) ||
            linkIds.intersection(eventIds).isNotEmpty ||
            linkIds.intersection(sourceIds).isNotEmpty ||
            eventIds.intersection(sourceIds).isNotEmpty ||
            links.any(
              (link) =>
                  link.fromEventId == link.toEventId ||
                  !eventIds.contains(link.fromEventId) &&
                      !eventIds.contains(link.toEventId) ||
                  !relations.contains(link.relation),
            )) {
          throw ArgumentError('Package contains an invalid link operation.');
        }
        if (!isCurrent()) return false;
        final existingEvents = await (db.select(
          db.memoryEventRows,
        )..where((row) => row.id.isIn(eventIds))).get();
        final existingLinks = await (db.select(
          db.memoryEventLinkRows,
        )..where((row) => row.id.isIn(linkIds))).get();
        final existingSources = await (db.select(
          db.memoryEventSourceRows,
        )..where((row) => row.id.isIn(sourceIds))).get();
        if (existingEvents.isNotEmpty ||
            existingLinks.isNotEmpty ||
            existingSources.isNotEmpty) {
          return false;
        }

        String? forkEvidence;
        if (boundedRequest != null) {
          final owner = events.first.sessionId;
          final entries = await _readEntries(owner);
          final history = await ChatMessageStorageRepo(
            db,
          ).loadMessagesBySessionId(owner);
          if (entries != null && history != null) {
            forkEvidence = await _captureRequestEvidence(
              boundedRequest,
              owner,
              entries,
              history,
            );
          }
        }
        for (final event in events) {
          if (!await _accept(
            event: event,
            isCurrent: isCurrent,
            acceptedBy: acceptedBy,
            packageEvidence: forkEvidence,
          )) {
            throw const _PackageAcceptAborted();
          }
        }

        final session =
            await (db.select(
                  db.chatSessions,
                )..where((row) => row.sessionId.equals(events.first.sessionId)))
                .getSingleOrNull();
        if (session == null) throw const _PackageAcceptAborted();
        final branchIdentity = SessionBranchIdentity.fromSessionVarsJson(
          sessionId: events.first.sessionId,
          sessionVarsJson: session.sessionVarsJson,
        );
        if (branchIdentity?.branchId != events.first.branchId) {
          throw const _PackageAcceptAborted();
        }
        final history = await ChatMessageStorageRepo(
          db,
        ).loadMessagesBySessionId(events.first.sessionId);
        final entries = await _readEntries(events.first.sessionId);
        if (history == null || entries == null) {
          throw const _PackageAcceptAborted();
        }
        for (final link in links) {
          final endpoints =
              await (db.select(db.memoryEventRows)..where(
                    (row) =>
                        row.id.isIn({link.fromEventId, link.toEventId}) &
                        row.sessionId.equals(events.first.sessionId) &
                        row.branchId.equals(events.first.branchId) &
                        row.status.equals('active'),
                  ))
                  .get();
          if (endpoints.length != 2 || !isCurrent()) {
            throw const _PackageAcceptAborted();
          }
          for (final endpoint in endpoints) {
            if (!await _hasCurrentEventSources(
              event: endpoint,
              entries: entries,
              history: history,
            )) {
              throw const _PackageAcceptAborted();
            }
          }
        }
        if (!isCurrent()) throw const _PackageAcceptAborted();
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        for (final link in links) {
          await db
              .into(db.memoryEventLinkRows)
              .insert(
                MemoryEventLinkRowsCompanion.insert(
                  id: link.id,
                  sessionId: events.first.sessionId,
                  branchId: events.first.branchId,
                  fromEventId: link.fromEventId,
                  toEventId: link.toEventId,
                  relation: link.relation,
                  acceptedAt: now,
                  forkEvidenceJson: Value(forkEvidence),
                ),
              );
        }
        return true;
      });
    } on _PackageAcceptAborted {
      return false;
    }
  }

  /// Stable source fingerprint over the exact revision text and provenance.
  static String sourceFingerprint(
    MemoryEntryRevision revision, {
    required int sourceSwipeId,
    required int sourceAgentSwipeId,
  }) => _fingerprint(
    revision,
    sourceSwipeId: sourceSwipeId,
    sourceAgentSwipeId: sourceAgentSwipeId,
  );

  static String _fingerprint(
    MemoryEntryRevision revision, {
    required int sourceSwipeId,
    required int sourceAgentSwipeId,
  }) => sha256
      .convert(
        utf8.encode(
          jsonEncode({
            'id': revision.id,
            'title': revision.title,
            'content': revision.content,
            'keys': revision.keys,
            'keyParagraphs': revision.keyParagraphs,
            'ledgerRange': revision.ledgerRange,
            'messageIds': revision.messageIds,
            'sourceManifest': revision.sourceManifest?.toSourceIdentityJson(),
            'sourceSwipeId': sourceSwipeId,
            'sourceAgentSwipeId': sourceAgentSwipeId,
          }),
        ),
      )
      .toString();

  Future<Map<String, MemoryEntry>?> _readEntries(String sessionId) async {
    final row = await (db.select(
      db.memoryBookRows,
    )..where((item) => item.sessionId.equals(sessionId))).getSingleOrNull();
    if (row == null) return null;
    try {
      final decoded = jsonDecode(row.entriesJson) as List;
      final entries = <String, MemoryEntry>{};
      for (final item in decoded) {
        if (item is! Map) return null;
        final entry = MemoryEntry.fromJson(Map<String, dynamic>.from(item));
        if (entries.containsKey(entry.id)) return null;
        entries[entry.id] = entry;
      }
      return entries;
    } catch (_) {
      return null;
    }
  }

  Future<bool> _hasCurrentEventSources({
    required MemoryEventRow event,
    required Map<String, MemoryEntry> entries,
    required List<ChatMessage> history,
  }) async {
    if ((await _invalidatedIds(
      event.sessionId,
      event.branchId,
      'event',
    )).contains(event.id)) {
      return false;
    }
    final rows =
        await (db.select(db.memoryEventSourceRows)..where(
              (row) =>
                  row.eventId.equals(event.id) &
                  row.sessionId.equals(event.sessionId) &
                  row.branchId.equals(event.branchId),
            ))
            .get();
    if (rows.isEmpty) return false;
    final memoryEntryIds = <String>{};
    final manifests = <MemorySourceManifest>[];
    for (final row in rows) {
      if (!memoryEntryIds.add(row.memoryEntryId)) return false;
      final revision = _currentSourceRevision(
        row,
        entries[row.memoryEntryId],
        history,
      );
      if (revision == null ||
          (MemoryEntryRevisions.isInherited(
                entries[row.memoryEntryId]!,
                event.sessionId,
              ) &&
              !MemoryEntryRevisions.hasGeneratedStory(revision))) {
        return false;
      }
      manifests.add(revision.sourceManifest!);
    }
    return boundaryMatchesSources(event, manifests);
  }

  static MemoryEntryRevision? _currentSourceRevision(
    MemoryEventSourceRow row,
    MemoryEntry? entry,
    List<ChatMessage> history,
  ) {
    if (entry == null ||
        entry.status != 'active' ||
        !MemoryEntryRevisions.isUsable(entry)) {
      return null;
    }
    final revision = MemoryEntryRevisions.findActive(entry, row.revisionId);
    final manifest = revision?.sourceManifest;
    final messageIds = _decodeStringList(row.messageIdsJson);
    if (revision == null ||
        manifest == null ||
        manifest.originSessionId.isEmpty ||
        manifest != entry.sourceManifest ||
        _decodeManifest(row.sourceManifestJson)?.sameSourceIdentity(manifest) !=
            true ||
        messageIds == null ||
        !const ListEquality<String>().equals(messageIds, revision.messageIds) ||
        !MemoryEntryRevisions.hasMatchingMessageIds(entry, revision) ||
        manifest.validate(messageIds, history) !=
            MemorySourceValidity.verified ||
        row.sourceSwipeId != entry.sourceSwipeId ||
        row.sourceAgentSwipeId != entry.sourceAgentSwipeId ||
        row.fingerprint !=
            _fingerprint(
              revision,
              sourceSwipeId: row.sourceSwipeId,
              sourceAgentSwipeId: row.sourceAgentSwipeId,
            )) {
      return null;
    }
    return revision;
  }

  static MemorySourceManifest? _decodeManifest(String json) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      return MemorySourceManifest.fromJson(Map<String, dynamic>.from(decoded));
    } on Object {
      return null;
    }
  }

  static List<String>? _decodeStringList(String json) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is! List || decoded.any((value) => value is! String)) {
        return null;
      }
      return decoded.cast<String>();
    } on Object {
      return null;
    }
  }

  static void _validateEvent(
    MemoryEventInput event,
    List<MemoryEventLinkInput> links,
  ) {
    final description = event.description.trim();
    if (event.id.isEmpty ||
        event.id != event.id.trim() ||
        event.sessionId.isEmpty ||
        event.branchId.isEmpty ||
        event.branchId != event.sessionId ||
        description.isEmpty ||
        description.length > 2000 ||
        (event.boundaryMessageId == null &&
            (event.boundarySwipeId != null ||
                event.boundaryAgentSwipeId != null ||
                event.boundaryOrdinal != null)) ||
        !eventKinds.contains(event.kind) ||
        !eventStates.contains(event.state) ||
        event.sources.isEmpty ||
        event.sources.map((source) => source.id).toSet().length !=
            event.sources.length ||
        event.sources.map((source) => source.memoryEntryId).toSet().length !=
            event.sources.length) {
      throw ArgumentError('Invalid memory event.');
    }
    if (event.sources.any(
      (source) =>
          source.id.isEmpty ||
          source.id != source.id.trim() ||
          source.memoryEntryId.isEmpty ||
          source.revisionId.isEmpty ||
          source.fingerprint.length != 64,
    )) {
      throw ArgumentError('Invalid memory event source.');
    }
    for (final link in links) {
      if (link.id.isEmpty ||
          link.id != link.id.trim() ||
          link.id == event.id ||
          link.fromEventId == link.toEventId ||
          !{link.fromEventId, link.toEventId}.contains(event.id) ||
          !relations.contains(link.relation)) {
        throw ArgumentError('Invalid memory event link.');
      }
    }
  }
}
