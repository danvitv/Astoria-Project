import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../core/application/sync_reconciliation_source.dart';
import '../../../core/db/app_db.dart';
import '../../../core/db/repositories/card_evolution_collector_run_repo.dart';
import '../../../core/db/repositories/chat_message_storage_repo.dart';
import '../../../core/db/repositories/ledger_reconciliation_run_repo.dart';
import '../../../core/db/repositories/lorebook_manifest_storage.dart';
import '../../../core/db/repositories/reconciliation_state_delta_codec.dart';
import '../../../core/utils/cast_helpers.dart';

part 'reconciliation_paged_source.dart';

/// Merge-only adapter for immutable reconciliation history and its derived
/// Card Evolution collector lane. Stale devices may contribute a prefix, but
/// can never truncate or replace a chain that reaches farther in the chat.
class ReconciliationStateSyncStore
    implements
        SyncPagedReconciliationStateStore,
        SyncCompactReconciliationStateStore {
  ReconciliationStateSyncStore(this._db);

  final AppDatabase _db;

  @override
  Future<bool> hasCompactStorage(String sessionId) async {
    final marker = await (_db.select(
      _db.reconciliationStateStorageRows,
    )..where((row) => row.sessionId.equals(sessionId))).getSingleOrNull();
    return marker != null &&
        marker.isPublished &&
        marker.formatVersion == ReconciliationStateDeltaCodec.version;
  }

  @override
  Future<bool> hasBySessionId(String sessionId) async {
    final runs = _db.ledgerReconciliationSuccessfulRuns;
    // Presence checks don't need to read the stored run/checkpoint payload.
    final query = _db.selectOnly(runs)
      ..addColumns([runs.sessionId])
      ..where(runs.sessionId.equals(sessionId))
      ..limit(1);
    return await query.getSingleOrNull() != null;
  }

  @override
  Future<ReconciliationFingerprint?> fingerprintBySessionId(String sessionId) =>
      withExportSnapshot(sessionId, ReconciliationJsonCodec.fingerprint);

  @override
  Future<T?> withExportSnapshot<T>(
    String sessionId,
    Future<T> Function(ReconciliationStateSource source) consume,
  ) => _db.transaction(() async {
    if (!await hasBySessionId(sessionId)) return null;
    final source = _ReconciliationDatabaseSource(_db, sessionId);
    try {
      return await consume(source);
    } finally {
      source.close();
    }
  });

  @override
  Future<List<String>> getAllSessionIds() async {
    final rows = await _db
        .customSelect(
          'SELECT DISTINCT session_id FROM reconciliation_successful_runs',
        )
        .get();
    return rows.map((row) => row.read<String>('session_id')).toList();
  }

  @override
  Future<Map<String, dynamic>?> getBySessionId(String sessionId) async {
    final runs =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((row) => row.sessionId.equals(sessionId))
              ..orderBy([(row) => OrderingTerm.asc(row.ordinal)]))
            .get();
    if (runs.isEmpty) return null;
    final invalidations = await (_db.select(
      _db.ledgerReconciliationRunInvalidations,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    invalidations.sort((a, b) {
      final run = a.runId.compareTo(b.runId);
      if (run != 0) return run;
      final message = a.causeMessageId.compareTo(b.causeMessageId);
      return message != 0 ? message : a.reason.compareTo(b.reason);
    });
    final runRepo = LedgerReconciliationRunRepo(_db);
    final effects = <LedgerReconciliationEffectRow>[];
    for (final run in runs) {
      final validation = await runRepo.validateEffect(run);
      if (validation is ReconciliationEffectValid) {
        final effect = await runRepo.readEffect(run.id);
        if (effect != null) effects.add(effect);
      }
    }
    final manifests = await (_db.select(
      _db.lorebookUseManifests,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    manifests.sort((a, b) => _manifestKey(a).compareTo(_manifestKey(b)));
    final manifestEntries = await (_db.select(
      _db.lorebookUseManifestEntries,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    manifestEntries.sort(
      (a, b) => _manifestEntryKey(a).compareTo(_manifestEntryKey(b)),
    );
    final acceptances = await (_db.select(
      _db.lorebookUseAcceptanceRecords,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    acceptances.sort((a, b) => a.acceptanceId.compareTo(b.acceptanceId));
    final collectors =
        await (_db.select(_db.cardEvolutionCollectorRuns)
              ..where((row) => row.sessionId.equals(sessionId))
              ..where((row) => row.status.equals('completed'))
              ..orderBy([(row) => OrderingTerm.asc(row.collectorOrdinal)]))
            .get();
    final observations = await (_db.select(
      _db.cardEvolutionObservations,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    observations.sort(
      (a, b) => a.semanticScopeKey.compareTo(b.semanticScopeKey),
    );
    final claims =
        await (_db.select(_db.cardEvolutionClaims)
              ..where((row) => row.sessionId.equals(sessionId))
              ..where((row) => row.status.equals('completed')))
            .get();
    final completedCollectorBoundaries = {
      for (final row in collectors)
        (row.collectorOrdinal, row.reconciliationChainHash),
    };
    claims.removeWhere(
      (row) => !completedCollectorBoundaries.contains((
        row.predecessorRunOrdinal,
        row.predecessorCursorHash,
      )),
    );
    claims.sort((a, b) => a.inputHash.compareTo(b.inputHash));
    return {
      '__reconciliationState': true,
      'schemaVersion': 2,
      'sessionId': sessionId,
      'runs': runs.map((row) => row.toJson()).toList(),
      'effects': effects.map((row) => row.toJson()).toList(),
      'invalidations': invalidations.map(_invalidationForSync).toList(),
      'manifests': await _logicalManifests(manifests),
      'manifestEntries': await _logicalEntries(manifestEntries),
      'acceptances': acceptances.map((row) => row.toJson()).toList(),
      'collectors': collectors.map(_collectorForSync).toList(),
      'observations': observations.map(_observationForSync).toList(),
      'completedClaims': claims.map(_claimForSync).toList(),
    };
  }

  /// The exact logical rows, whatever the stored form is.
  Future<List<Map<String, dynamic>>> _logicalManifests(
    List<LorebookUseManifestRow> rows,
  ) async {
    final storage = LorebookManifestStorage(_db, cacheSnapshots: true);
    return [
      for (final row in rows)
        {...row.toJson(), 'manifestJson': await storage.logicalManifestJson(row)},
    ];
  }

  Future<List<Map<String, dynamic>>> _logicalEntries(
    List<LorebookUseManifestEntryRow> rows,
  ) async {
    final storage = LorebookManifestStorage(_db, cacheSnapshots: true);
    final evidence = await storage.logicalEvidence(rows);
    return [
      for (var i = 0; i < rows.length; i++)
        {...rows[i].toJson(), 'evidenceJson': evidence[i]},
    ];
  }

  @override
  Future<Map<String, dynamic>> mergeBySessionId(
    String sessionId,
    Map<String, dynamic> data,
  ) async {
    final schemaVersion = data['schemaVersion'];
    if (data['__reconciliationState'] != true ||
        !ReconciliationJsonCodec.isSupportedSchemaVersion(schemaVersion) ||
        data['sessionId'] != sessionId) {
      throw const FormatException('Invalid reconciliation sync payload');
    }
    await mergeFromSource(sessionId, MapReconciliationStateSource(data));
    return await getBySessionId(sessionId) ?? _emptyPayload(sessionId);
  }

  @override
  Future<void> mergeFromSource(
    String sessionId,
    ReconciliationStateSource source,
  ) async {
    if (source.sessionId != sessionId ||
        !ReconciliationJsonCodec.isSupportedSchemaVersion(
          source.schemaVersion,
        )) {
      throw const FormatException('Invalid reconciliation sync source');
    }
    final bounded = _BoundedReconciliationSource(source);
    await _db.transaction(() async {
      final ReconciliationSourceGuard? guard =
          source is ReconciliationSourceGuard
          ? source as ReconciliationSourceGuard
          : null;
      guard?.checkCurrent();
      await _checkLocalMetadataBudget(sessionId);
      await LedgerReconciliationRunRepo(_db).withSyncEvidence(sessionId, (
        repo,
      ) async {
        final normalized = await _normalizeIncomingRuns(
          sessionId,
          await _readReconciliationMetadata(
            bounded,
            ReconciliationSection.runs,
          ),
          await _readReconciliationMetadata(
            bounded,
            ReconciliationSection.invalidations,
          ),
        );
        final runDecision = await _resolveRunMerge(
          sessionId,
          normalized.runs,
          normalized.invalidations,
          repo,
        );
        if (runDecision == _RunMergeDecision.keepLocal) return;
        if (runDecision == _RunMergeDecision.replaceLocal) {
          await _clearReconciliationLane(sessionId);
        }
        await _mergeSourceRows(
          sessionId,
          bounded,
          await _readAcceptingUsers(sessionId),
        );
        final importedComplete = await _mergeRuns(
          sessionId,
          normalized.runs,
          normalized.invalidations,
          repo,
        );
        if (importedComplete) {
          await _mergeEffects(
            sessionId,
            source.schemaVersion == 1
                ? const Stream<_LogicalEffect>.empty()
                : source.schemaVersion == 2
                ? _logicalEffects(
                    bounded.readSection(ReconciliationSection.effects),
                  )
                : _decodeEffects(
                    bounded.readSection(ReconciliationSection.effects),
                  ),
            normalized.idMap,
          );
        }
        await _mergeInvalidations(
          sessionId,
          normalized.invalidations,
          ignoreUnknown: !importedComplete,
        );
        await _checkLocalMetadataBudget(sessionId);
        final collectors = normalized.identitiesChanged
            ? <Map<String, dynamic>>[]
            : await _readReconciliationMetadata(
                bounded,
                ReconciliationSection.collectors,
              );
        final resetDerivedLane = await _resetDerivedLaneForInvalidations(
          sessionId,
          collectors,
          repo,
        );
        if (importedComplete) {
          final mergeableCollectors = resetDerivedLane
              ? await _withoutInvalidatedCollectors(sessionId, collectors, repo)
              : collectors;
          final collectorsValid = await _mergeCollectors(
            sessionId,
            mergeableCollectors,
            repo,
          );
          if (collectorsValid) {
            await _checkLocalMetadataBudget(sessionId);
            if (!resetDerivedLane && !normalized.identitiesChanged) {
              await _mergeObservations(
                sessionId,
                bounded.readSection(ReconciliationSection.observations),
              );
              await _mergeCompletedClaims(
                sessionId,
                bounded.readSection(ReconciliationSection.completedClaims),
              );
            }
          }
        }
      });
      // Compatible inputs can form a union larger than either input. Enforce
      // the exact exported record/count/byte budgets BEFORE committing that
      // union, reusing the same streaming encoder instead of a second schema.
      guard?.checkCurrent();
      final resultSource = _ReconciliationDatabaseSource(_db, sessionId);
      try {
        await ReconciliationJsonCodec.fingerprint(
          resultSource,
          onRow: (_, _) async => guard?.checkCurrent(),
        );
      } finally {
        resultSource.close();
      }
      guard?.checkCurrent();
    });
  }

  Future<void> _checkLocalMetadataBudget(String sessionId) async {
    for (final table in [
      _db.ledgerReconciliationSuccessfulRuns.actualTableName,
      _db.ledgerReconciliationRunInvalidations.actualTableName,
      _db.cardEvolutionCollectorRuns.actualTableName,
    ]) {
      final row = await _db
          .customSelect(
            'SELECT COUNT(*) AS count FROM $table WHERE session_id = ?',
            variables: [Variable.withString(sessionId)],
          )
          .getSingle();
      if (row.read<int>('count') > ReconciliationJsonCodec.maxRunRows) {
        throw const FormatException(
          'Reconciliation metadata exceeds row budget',
        );
      }
    }
    var bytes = 0;
    final source = _ReconciliationDatabaseSource(_db, sessionId);
    try {
      // Raw SQL string lengths miss JSON escaping. Stream one local record at
      // a time to check the EXACT encoded budget before any bulk metadata read.
      for (final section in [
        ReconciliationSection.runs,
        ReconciliationSection.invalidations,
        ReconciliationSection.collectors,
      ]) {
        await for (final row in source.readLocalMetadata(section)) {
          bytes += ReconciliationJsonCodec.encodeRow(row).length;
          if (bytes > ReconciliationJsonCodec.maxMetadataBytes) {
            throw const FormatException(
              'Reconciliation metadata exceeds memory budget',
            );
          }
        }
      }
    } finally {
      source.close();
    }
  }

  Future<_NormalizedReconciliationPayload> _normalizeIncomingRuns(
    String sessionId,
    List<Map<String, dynamic>> incoming,
    List<Map<String, dynamic>> invalidations,
  ) async {
    incoming.sort(
      (a, b) => (a['ordinal'] as int).compareTo(b['ordinal'] as int),
    );
    final normalized = <Map<String, dynamic>>[];
    final idMap = <String, String>{};
    var predecessor = '';
    var changed = false;
    for (var index = 0; index < incoming.length; index++) {
      final row = LedgerReconciliationSuccessfulRunRow.fromJson(
        incoming[index],
      );
      _requireSession(sessionId, row.sessionId);
      final decoded = _runFromRow(row);
      final occupied = await (_db.select(
        _db.ledgerReconciliationSuccessfulRuns,
      )..where((item) => item.id.equals(row.id))).getSingleOrNull();
      final canonical = LedgerReconciliationRun(
        id: '',
        sessionId: sessionId,
        ordinal: index + 1,
        anchors: decoded.anchors,
        acceptedManifestRefs: decoded.acceptedManifestRefs,
        effectiveCanonStamp: decoded.effectiveCanonStamp,
        effectiveCanonRevision: decoded.effectiveCanonRevision,
        effectiveCanonHash: decoded.effectiveCanonHash,
        canonicalResult: decoded.canonicalResult,
        predecessorChainHash: predecessor,
        contractVersion: decoded.contractVersion,
        opsApplied: decoded.opsApplied,
        createdAt: decoded.createdAt,
      );
      final canonicalId = await LedgerReconciliationRunRepo(
        _db,
      ).allocateId(sessionId, canonical.contentHash);
      final storedCanonical =
          row.ordinal != canonical.ordinal ||
          row.contentHash != canonical.contentHash ||
          row.predecessorChainHash != canonical.predecessorChainHash ||
          row.chainHash != canonical.chainHash;
      final foreignIdentity =
          occupied != null && occupied.sessionId != sessionId;
      final legacyBranchCopy =
          foreignIdentity &&
          row.contentHash == occupied.contentHash &&
          row.predecessorChainHash == occupied.predecessorChainHash &&
          row.chainHash == occupied.chainHash;
      if (storedCanonical && !legacyBranchCopy) {
        changed = true;
        break;
      }
      final needsNormalization = storedCanonical || foreignIdentity;
      final outputId = needsNormalization ? canonicalId : row.id;
      if (needsNormalization && canonical.acceptedManifestRefs.isNotEmpty) {
        changed = true;
        break;
      }
      final output = needsNormalization
          ? {
              ...row.toJson(),
              'id': outputId,
              'ordinal': canonical.ordinal,
              'contentHash': canonical.contentHash,
              'predecessorChainHash': canonical.predecessorChainHash,
              'chainHash': canonical.chainHash,
            }
          : row.toJson();
      normalized.add(output);
      idMap[row.id] = output['id'] as String;
      predecessor = output['chainHash'] as String;
      changed = changed || needsNormalization;
    }
    final remappedInvalidations = <Map<String, dynamic>>[];
    for (final invalidation in invalidations) {
      final oldId = invalidation['runId'] as String;
      final newId = idMap[oldId];
      if (newId == null) {
        changed = true;
        continue;
      }
      remappedInvalidations.add({...invalidation, 'runId': newId});
      changed = changed || newId != oldId;
    }
    return _NormalizedReconciliationPayload(
      runs: normalized,
      invalidations: remappedInvalidations,
      idMap: idMap,
      identitiesChanged: changed,
    );
  }

  Future<_RunMergeDecision> _resolveRunMerge(
    String sessionId,
    List<Map<String, dynamic>> incoming,
    List<Map<String, dynamic>> incomingInvalidations,
    LedgerReconciliationRunRepo repo,
  ) async {
    incoming.sort(
      (a, b) => (a['ordinal'] as int).compareTo(b['ordinal'] as int),
    );
    final local =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((row) => row.sessionId.equals(sessionId))
              ..orderBy([(row) => OrderingTerm.asc(row.ordinal)]))
            .get();
    final overlap = local.length < incoming.length
        ? local.length
        : incoming.length;
    var divergent = false;
    for (var i = 0; i < overlap; i++) {
      final cloud = LedgerReconciliationSuccessfulRunRow.fromJson(incoming[i]);
      _requireSession(sessionId, cloud.sessionId);
      if (!_sameDataClass(local[i], cloud)) {
        divergent = true;
        break;
      }
    }
    if (!divergent) return _RunMergeDecision.merge;

    final localVisible = await repo.readSession(sessionId);
    final incomingInvalidatedIds = incomingInvalidations
        .map((row) => row['runId'] as String)
        .toSet();
    final incomingVisible = incoming
        .map(LedgerReconciliationSuccessfulRunRow.fromJson)
        .where((run) => !incomingInvalidatedIds.contains(run.id))
        .toList();
    for (final row in incomingVisible) {
      if (!await repo.anchorsMatchSession(_runFromRow(row))) {
        return localVisible.isNotEmpty
            ? _RunMergeDecision.keepLocal
            : _RunMergeDecision.replaceLocal;
      }
    }
    if (localVisible.isEmpty || incomingVisible.isEmpty) {
      if (incomingVisible.isNotEmpty) return _RunMergeDecision.replaceLocal;
      if (localVisible.isNotEmpty) return _RunMergeDecision.keepLocal;
      throw StateError('Divergent reconciliation chains have no live head');
    }

    final messages = await ChatMessageStorageRepo(
      _db,
    ).loadMessagesBySessionId(sessionId);
    if (messages == null) {
      throw StateError('Cannot resolve reconciliation chains without chat');
    }
    final messageIds = messages.map((message) => message.id).toList();
    return _chooseDivergentRunHead(
      messageIds: messageIds,
      localHead: localVisible.last,
      incomingHead: incomingVisible.last,
    );
  }

  /// Prefer coverage of the current transcript, then use a stable tie break.
  static _RunMergeDecision _chooseDivergentRunHead({
    required List<String> messageIds,
    required LedgerReconciliationSuccessfulRunRow localHead,
    required LedgerReconciliationSuccessfulRunRow incomingHead,
  }) {
    final localEndpoint = messageIds.indexOf(localHead.endMessageId);
    final incomingEndpoint = messageIds.indexOf(incomingHead.endMessageId);
    if (localEndpoint < 0 && incomingEndpoint >= 0) {
      return _RunMergeDecision.replaceLocal;
    }
    if (incomingEndpoint < 0) return _RunMergeDecision.keepLocal;
    if (incomingEndpoint > localEndpoint) {
      return _RunMergeDecision.replaceLocal;
    }
    if (localEndpoint > incomingEndpoint) {
      return _RunMergeDecision.keepLocal;
    }
    if (incomingHead.createdAt != localHead.createdAt) {
      return incomingHead.createdAt > localHead.createdAt
          ? _RunMergeDecision.replaceLocal
          : _RunMergeDecision.keepLocal;
    }
    return incomingHead.chainHash.compareTo(localHead.chainHash) > 0
        ? _RunMergeDecision.replaceLocal
        : _RunMergeDecision.keepLocal;
  }

  Future<void> _clearReconciliationLane(String sessionId) async {
    await (_db.delete(
      _db.reconciliationStateStorageRows,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.ledgerReconciliationCheckpoints,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.cardEvolutionCollectorRuns,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.cardEvolutionObservations,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.cardEvolutionWriterCalls,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.cardEvolutionClaims,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.ledgerReconciliationRunInvalidations,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.ledgerReconciliationEffects,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.ledgerReconciliationSuccessfulRuns,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.lorebookUseAcceptanceRecords,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.lorebookUseManifestEntries,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.lorebookUseManifests,
    )..where((row) => row.sessionId.equals(sessionId))).go();
  }

  Future<void> _mergeSourceRows(
    String sessionId,
    ReconciliationStateSource source,
    Map<String, String?> acceptingUsers,
  ) async {
    final manifests = LorebookManifestStorage(_db);
    await for (final json in source.readSection(
      ReconciliationSection.manifests,
    )) {
      final row = LorebookUseManifestRow.fromJson(json);
      _requireSession(sessionId, row.sessionId);
      final existing =
          await (_db.select(_db.lorebookUseManifests)..where(
                (table) =>
                    table.sessionId.equals(row.sessionId) &
                    table.messageId.equals(row.messageId) &
                    table.swipeId.equals(row.swipeId) &
                    table.agentSwipeId.equals(row.agentSwipeId),
              ))
              .getSingleOrNull();
      // The stored row may be compact: compare it as the logical row.
      if (existing != null &&
          !await manifests.sameManifest(existing, row)) {
        throw StateError('Conflicting immutable sync row');
      }
      if (existing == null) await manifests.insertManifestRow(row);
    }
    await for (final json in source.readSection(
      ReconciliationSection.manifestEntries,
    )) {
      final row = LorebookUseManifestEntryRow.fromJson(json);
      _requireSession(sessionId, row.sessionId);
      final existing =
          await (_db.select(_db.lorebookUseManifestEntries)..where(
                (table) =>
                    table.sessionId.equals(row.sessionId) &
                    table.messageId.equals(row.messageId) &
                    table.swipeId.equals(row.swipeId) &
                    table.agentSwipeId.equals(row.agentSwipeId) &
                    table.lorebookId.equals(row.lorebookId) &
                    table.entryId.equals(row.entryId) &
                    table.entryOrder.equals(row.entryOrder),
              ))
              .getSingleOrNull();
      if (existing != null && !await manifests.sameEvidence(existing, row)) {
        throw StateError('Conflicting immutable sync row');
      }
      if (existing == null) await manifests.insertEntryRow(row);
    }
    // Replaying the complete section twice guarantees that every variation
    // exists before any selection, irrespective of physical page boundaries.
    for (final variations in [true, false]) {
      await for (final json in source.readSection(
        ReconciliationSection.acceptances,
      )) {
        if ((json['acceptanceKind'] == 'variation') != variations) continue;
        final row = LorebookUseAcceptanceRecordRow.fromJson(json);
        _requireSession(sessionId, row.sessionId);
        final existingById =
            await (_db.select(_db.lorebookUseAcceptanceRecords)..where(
                  (table) => table.acceptanceId.equals(row.acceptanceId),
                ))
                .getSingleOrNull();
        _requireExact(existingById, row);

        if (row.acceptanceKind == 'variation') {
          final acceptingUserId = acceptingUsers[row.messageId];
          final incomingValid = row.acceptedByUserMessageId == acceptingUserId;
          if (existingById != null) {
            if (incomingValid) continue;
            await (_db.delete(_db.lorebookUseAcceptanceRecords)..where(
                  (table) => table.acceptanceId.equals(row.acceptanceId),
                ))
                .go();
            await _deleteSelectionsAtCoordinate(row);
            continue;
          }
          final existingAtCoordinate =
              await (_db.select(_db.lorebookUseAcceptanceRecords)..where(
                    (table) =>
                        table.sessionId.equals(row.sessionId) &
                        table.messageId.equals(row.messageId) &
                        table.swipeId.equals(row.swipeId) &
                        table.agentSwipeId.equals(row.agentSwipeId) &
                        table.acceptanceKind.equals('variation'),
                  ))
                  .getSingleOrNull();
          if (existingAtCoordinate != null) {
            final localValid =
                existingAtCoordinate.acceptedByUserMessageId == acceptingUserId;
            if (localValid && !incomingValid) continue;
            if (localValid &&
                incomingValid &&
                existingAtCoordinate.acceptanceId.compareTo(row.acceptanceId) <=
                    0) {
              continue;
            }
            await (_db.delete(_db.lorebookUseAcceptanceRecords)..where(
                  (table) => table.acceptanceId.equals(
                    existingAtCoordinate.acceptanceId,
                  ),
                ))
                .go();
            if (!incomingValid) {
              await _deleteSelectionsAtCoordinate(row);
              continue;
            }
          } else if (!incomingValid) {
            await _deleteSelectionsAtCoordinate(row);
            continue;
          }
        } else if (existingById != null) {
          continue;
        } else if (!await _hasVariationAtCoordinate(row)) {
          continue;
        }
        await _db.into(_db.lorebookUseAcceptanceRecords).insert(row);
      }
    }
  }

  Future<bool> _hasVariationAtCoordinate(
    LorebookUseAcceptanceRecordRow row,
  ) async =>
      await (_db.select(_db.lorebookUseAcceptanceRecords)..where(
            (table) =>
                table.sessionId.equals(row.sessionId) &
                table.messageId.equals(row.messageId) &
                table.swipeId.equals(row.swipeId) &
                table.agentSwipeId.equals(row.agentSwipeId) &
                table.acceptanceKind.equals('variation'),
          ))
          .getSingleOrNull() !=
      null;

  Future<void> _deleteSelectionsAtCoordinate(
    LorebookUseAcceptanceRecordRow row,
  ) =>
      (_db.delete(_db.lorebookUseAcceptanceRecords)..where(
            (table) =>
                table.sessionId.equals(row.sessionId) &
                table.messageId.equals(row.messageId) &
                table.swipeId.equals(row.swipeId) &
                table.agentSwipeId.equals(row.agentSwipeId) &
                table.acceptanceKind.equals('selection'),
          ))
          .go();

  Future<Map<String, String?>> _readAcceptingUsers(String sessionId) async {
    final result = <String, String?>{};
    try {
      final messages = await ChatMessageStorageRepo(
        _db,
      ).loadMessagesBySessionId(sessionId);
      if (messages == null) return result;
      for (var i = 0; i < messages.length; i++) {
        final message = messages[i];
        final id = message.id;
        if (result.containsKey(id)) continue;
        final next = i + 1 < messages.length ? messages[i + 1] : null;
        result[id] = next != null && next.role == 'user' ? next.id : null;
      }
    } catch (_) {}
    return result;
  }

  Future<bool> _mergeRuns(
    String sessionId,
    List<Map<String, dynamic>> incoming,
    List<Map<String, dynamic>> incomingInvalidations,
    LedgerReconciliationRunRepo repo,
  ) async {
    incoming.sort(
      (a, b) => (a['ordinal'] as int).compareTo(b['ordinal'] as int),
    );
    final local =
        await (_db.select(_db.ledgerReconciliationSuccessfulRuns)
              ..where((row) => row.sessionId.equals(sessionId))
              ..orderBy([(row) => OrderingTerm.asc(row.ordinal)]))
            .get();
    final overlap = local.length < incoming.length
        ? local.length
        : incoming.length;
    for (var i = 0; i < overlap; i++) {
      final cloud = LedgerReconciliationSuccessfulRunRow.fromJson(incoming[i]);
      if (!_sameDataClass(local[i], cloud)) {
        throw StateError('Divergent reconciliation chains for $sessionId');
      }
    }
    final invalidations = {
      for (final json in incomingInvalidations)
        json['runId'] as String:
            LedgerReconciliationRunInvalidationRow.fromJson(json),
    };
    for (var i = local.length; i < incoming.length; i++) {
      final row = LedgerReconciliationSuccessfulRunRow.fromJson(incoming[i]);
      _requireSession(sessionId, row.sessionId);
      final invalidation = invalidations[row.id];
      final result = invalidation == null
          ? await repo.append(_runFromRow(row))
          : await repo.restoreInvalidatedRun(_runFromRow(row), invalidation);
      if (result is ReconciliationRunMalformed) return false;
      if (result is! ReconciliationRunAppended &&
          result is! ReconciliationRunIdempotent) {
        throw StateError(
          'Invalid reconciliation chain import: ${_integrityReason(result)}',
        );
      }
    }
    return true;
  }

  /// A compact record set is stored compactly only while the local session can
  /// still replay it. Any break (existing effect, remapped history, a full
  /// record without a following checkpoint) stores the rest as full rows; the
  /// ordinary chat migration compacts those later.
  Future<void> _mergeEffects(
    String sessionId,
    Stream<_LogicalEffect> incoming,
    Map<String, String> runIdMap,
  ) async {
    var compactBroken = false;
    await for (final imported in incoming) {
      final original = imported.row;
      _requireSession(sessionId, original.sessionId);
      final mappedRunId = runIdMap[original.runId];
      final run = mappedRunId == null
          ? null
          : await (_db.select(_db.ledgerReconciliationSuccessfulRuns)..where(
                  (row) =>
                      row.sessionId.equals(sessionId) &
                      row.id.equals(mappedRunId),
                ))
                .getSingleOrNull();
      if (mappedRunId == null || run == null) {
        throw StateError('Reconciliation effect references an unknown run');
      }
      final row = original.copyWith(runId: mappedRunId);
      final repo = LedgerReconciliationRunRepo(_db);
      final existing = await repo.readEffect(mappedRunId);
      _requireExact(existing, row);
      final compact = imported.compact;
      if (existing == null) {
        var storedCompact = false;
        if (compact != null && !compactBroken) {
          storedCompact = await repo.importCompactEffect(
            run: run,
            effect: row,
            bridgeDeltaJson: compact.bridge,
            effectDeltaJson: compact.delta,
            checkpoint: compact.checkpoint,
          );
        }
        if (storedCompact) {
          continue;
        }
        compactBroken = true;
        await _db.into(_db.ledgerReconciliationEffects).insert(row);
      } else if (compact == null || compact.checkpoint == null) {
        // No stored predecessor state can carry the next transition.
        compactBroken = true;
      }
      final validation = repo.validateEffectRow(run, row);
      if (validation is! ReconciliationEffectValid) {
        throw StateError('Invalid reconciliation effect payload');
      }
    }
  }

  Future<void> _mergeInvalidations(
    String sessionId,
    List<Map<String, dynamic>> incoming, {
    bool ignoreUnknown = false,
  }) async {
    final runIds =
        (await (_db.select(
              _db.ledgerReconciliationSuccessfulRuns,
            )..where((row) => row.sessionId.equals(sessionId))).get())
            .map((row) => row.id)
            .toSet();
    for (final json in incoming) {
      final row = LedgerReconciliationRunInvalidationRow.fromJson(json);
      _requireSession(sessionId, row.sessionId);
      if (!runIds.contains(row.runId)) {
        if (ignoreUnknown) continue;
        throw StateError('Invalidation references an unknown run');
      }
      await _db
          .into(_db.ledgerReconciliationRunInvalidations)
          .insert(
            LedgerReconciliationRunInvalidationsCompanion.insert(
              sessionId: row.sessionId,
              runId: row.runId,
              causeMessageId: row.causeMessageId,
              reason: row.reason,
              createdAt: row.createdAt,
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }
  }

  Future<bool> _resetDerivedLaneForInvalidations(
    String sessionId,
    List<Map<String, dynamic>> incomingCollectors,
    LedgerReconciliationRunRepo repo,
  ) async {
    final invalidations = await (_db.select(
      _db.ledgerReconciliationRunInvalidations,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    if (invalidations.isEmpty) return false;
    final batches = await _currentCollectorBatches(sessionId, repo);
    final localCollectors = await (_db.select(
      _db.cardEvolutionCollectorRuns,
    )..where((row) => row.sessionId.equals(sessionId))).get();
    final affectedCollector = localCollectors.any(
      (row) => batches[row.reconciliationRunId]?.rangeHash != row.rangeHash,
    );
    final incomingAffected = incomingCollectors.any(
      (row) =>
          batches[row['reconciliationRunId']]?.rangeHash != row['rangeHash'],
    );
    if (!affectedCollector && !incomingAffected) return false;
    await (_db.delete(
      _db.cardEvolutionCollectorRuns,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    await (_db.delete(
      _db.cardEvolutionObservations,
    )..where((row) => row.sessionId.equals(sessionId))).go();
    return true;
  }

  Future<List<Map<String, dynamic>>> _withoutInvalidatedCollectors(
    String sessionId,
    List<Map<String, dynamic>> incoming,
    LedgerReconciliationRunRepo repo,
  ) async {
    final batches = await _currentCollectorBatches(sessionId, repo);
    return incoming
        .where(
          (row) =>
              batches[row['reconciliationRunId']]?.rangeHash ==
              row['rangeHash'],
        )
        .toList(growable: false);
  }

  Future<Map<String, CardEvolutionCollectorBatch>> _currentCollectorBatches(
    String sessionId,
    LedgerReconciliationRunRepo repo,
  ) async {
    final runs = await repo.readSession(sessionId);
    final result = <String, CardEvolutionCollectorBatch>{};
    for (
      var index = 0;
      index + collectorReconciliationBatchSize <= runs.length;
      index += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        runs.sublist(index, index + collectorReconciliationBatchSize),
      );
      result[batch.boundary.id] = batch;
    }
    return result;
  }

  Future<bool> _mergeCollectors(
    String sessionId,
    List<Map<String, dynamic>> incoming,
    LedgerReconciliationRunRepo runRepo,
  ) async {
    final runs = await runRepo.readSession(sessionId);
    final batches = <String, CardEvolutionCollectorBatch>{};
    for (
      var i = 0;
      i + collectorReconciliationBatchSize <= runs.length;
      i += collectorReconciliationBatchSize
    ) {
      final batch = CardEvolutionCollectorBatch(
        runs.sublist(i, i + collectorReconciliationBatchSize),
      );
      batches[batch.boundary.id] = batch;
    }
    final rows = incoming.map(CardEvolutionCollectorRunRow.fromJson).toList();
    for (final row in rows) {
      _requireSession(sessionId, row.sessionId);
      final batch = batches[row.reconciliationRunId];
      if (row.status != 'completed' ||
          batch == null ||
          batch.boundary.ordinal != row.reconciliationRunOrdinal ||
          batch.boundary.chainHash != row.reconciliationChainHash ||
          batch.rangeHash != row.rangeHash) {
        return false;
      }
    }
    for (final row in rows) {
      final conflicts =
          await (_db.select(_db.cardEvolutionCollectorRuns)..where(
                (table) =>
                    table.sessionId.equals(sessionId) &
                    (table.collectorOrdinal.equals(row.collectorOrdinal) |
                        table.reconciliationRunId.equals(
                          row.reconciliationRunId,
                        )),
              ))
              .get();
      final completed = conflicts
          .where((existing) => existing.status == 'completed')
          .toList();
      for (final existing in completed) {
        _requireExact(existing, row, normalize: _collectorForSync);
      }
      final replaceableIds = conflicts
          .where((existing) => existing.status != 'completed')
          .map((existing) => existing.id)
          .toList();
      if (replaceableIds.isNotEmpty) {
        await (_db.delete(
          _db.cardEvolutionCollectorRuns,
        )..where((item) => item.id.isIn(replaceableIds))).go();
      }
      if (completed.isEmpty) {
        await _db
            .into(_db.cardEvolutionCollectorRuns)
            .insert(row.copyWith(ownerId: 'cloud-sync', leaseExpiresAt: 0));
      }
    }
    return true;
  }

  Future<void> _mergeObservations(
    String sessionId,
    Stream<Map<String, dynamic>> incoming,
  ) async {
    await for (final json in incoming) {
      final cloud = CardEvolutionObservationRow.fromJson(json);
      _requireSession(sessionId, cloud.sessionId);
      final local =
          await (_db.select(_db.cardEvolutionObservations)..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.semanticScopeKey.equals(cloud.semanticScopeKey),
              ))
              .getSingleOrNull();
      if (local == null) {
        await _db
            .into(_db.cardEvolutionObservations)
            .insert(
              cloud.copyWith(
                id: _observationId(sessionId, cloud.semanticScopeKey),
              ),
            );
        continue;
      }
      if (cloud.firstSeenRun != local.firstSeenRun) {
        if (cloud.firstSeenRun > local.firstSeenRun) {
          await (_db.update(
            _db.cardEvolutionObservations,
          )..where((row) => row.id.equals(local.id))).write(
            CardEvolutionObservationsCompanion(
              characterId: Value(cloud.characterId),
              runOrdinal: Value(cloud.runOrdinal),
              semanticScopeKey: Value(cloud.semanticScopeKey),
              observedChange: Value(cloud.observedChange),
              canonicalClaim: Value(cloud.canonicalClaim),
              evidenceMessageIds: Value(cloud.evidenceMessageIds),
              evidenceClustersJson: Value(cloud.evidenceClustersJson),
              retrievalKeysJson: Value(cloud.retrievalKeysJson),
              targetKind: Value(cloud.targetKind),
              cardFieldPath: Value(cloud.cardFieldPath),
              lorebookEntryId: Value(cloud.lorebookEntryId),
              confidence: Value(cloud.confidence),
              status: Value(cloud.status),
              firstSeenRun: Value(cloud.firstSeenRun),
              repeatCount: Value(cloud.repeatCount),
              lastConfirmedRun: Value(cloud.lastConfirmedRun),
              updatedAt: Value(cloud.updatedAt),
            ),
          );
        }
        continue;
      }
      if (local.characterId != cloud.characterId ||
          local.targetKind != cloud.targetKind ||
          local.cardFieldPath != cloud.cardFieldPath ||
          local.lorebookEntryId != cloud.lorebookEntryId ||
          local.observedChange != cloud.observedChange ||
          local.canonicalClaim != cloud.canonicalClaim) {
        throw StateError('Divergent observation identity');
      }
      final clusters = _mergeClusters(
        local.evidenceClustersJson,
        cloud.evidenceClustersJson,
      );
      final evidence = <String>{for (final cluster in clusters) ...cluster};
      final retrievalKeys = <String>{
        ..._strings(local.retrievalKeysJson),
        ..._strings(cloud.retrievalKeysJson),
      }.toList()..sort();
      final update = CardEvolutionObservationsCompanion(
        evidenceClustersJson: Value(jsonEncode(clusters)),
        evidenceMessageIds: Value(jsonEncode(evidence.toList()..sort())),
        retrievalKeysJson: Value(jsonEncode(retrievalKeys)),
        runOrdinal: Value(
          local.runOrdinal < cloud.runOrdinal
              ? local.runOrdinal
              : cloud.runOrdinal,
        ),
        repeatCount: Value(clusters.length),
        firstSeenRun: Value(local.firstSeenRun),
        lastConfirmedRun: Value(
          _maxNullable(local.lastConfirmedRun, cloud.lastConfirmedRun),
        ),
        confidence: Value(
          local.confidence > cloud.confidence
              ? local.confidence
              : cloud.confidence,
        ),
        status: Value(_mergedObservationStatus(local.status, cloud.status)),
        updatedAt: Value(
          local.updatedAt > cloud.updatedAt ? local.updatedAt : cloud.updatedAt,
        ),
      );
      ReconciliationJsonCodec.encodeRow(
        _observationForSync(local.copyWithCompanion(update)),
      );
      await (_db.update(
        _db.cardEvolutionObservations,
      )..where((row) => row.id.equals(local.id))).write(update);
    }
  }

  Future<void> _mergeCompletedClaims(
    String sessionId,
    Stream<Map<String, dynamic>> incoming,
  ) async {
    await for (final json in incoming) {
      final row = CardEvolutionClaimRow.fromJson({
        ...json,
        'selectedInputJson': json['selectedInputJson'],
        'writerOptionsJson': json['writerOptionsJson'] ?? '{}',
        'failureCode': json['failureCode'],
        'failureDetail': json['failureDetail'],
        'failedAt': json['failedAt'],
      });
      _requireSession(sessionId, row.sessionId);
      if (row.status != 'completed') continue;
      final boundary =
          await (_db.select(_db.cardEvolutionCollectorRuns)..where(
                (item) =>
                    item.sessionId.equals(sessionId) &
                    item.collectorOrdinal.equals(row.predecessorRunOrdinal) &
                    item.status.equals('completed'),
              ))
              .getSingleOrNull();
      if (boundary == null ||
          boundary.reconciliationChainHash != row.predecessorCursorHash) {
        continue;
      }
      final existing =
          await (_db.select(_db.cardEvolutionClaims)..where(
                (item) =>
                    item.sessionId.equals(sessionId) &
                    item.inputHash.equals(row.inputHash),
              ))
              .getSingleOrNull();
      if (existing != null && existing.status != 'completed') {
        await (_db.delete(
          _db.cardEvolutionWriterCalls,
        )..where((item) => item.claimId.equals(existing.id))).go();
        await (_db.delete(
          _db.cardEvolutionClaims,
        )..where((item) => item.id.equals(existing.id))).go();
      }
      final completed = existing?.status == 'completed' ? existing : null;
      if (completed == null) {
        await _db
            .into(_db.cardEvolutionClaims)
            .insert(
              row.copyWith(
                ownerId: 'cloud-sync',
                leaseExpiresAt: 0,
                rewriteJobId: const Value(null),
              ),
            );
      } else if (!_sameDataClass(completed, row, normalize: _claimForSync)) {
        throw StateError('Conflicting completed writer boundary');
      }
    }
  }

  static void _requireExact(
    DataClass? existing,
    DataClass incoming, {
    Map<String, dynamic> Function(DataClass row)? normalize,
  }) {
    if (existing != null &&
        !_sameDataClass(existing, incoming, normalize: normalize)) {
      throw StateError('Conflicting immutable sync row');
    }
  }

  static bool _sameDataClass(
    DataClass first,
    DataClass second, {
    Map<String, dynamic> Function(DataClass row)? normalize,
  }) {
    final firstJson = normalize?.call(first) ?? first.toJson();
    final secondJson = normalize?.call(second) ?? second.toJson();
    return jsonEncode(firstJson) == jsonEncode(secondJson);
  }

  static Map<String, dynamic> _collectorForSync(DataClass value) {
    final row = value as CardEvolutionCollectorRunRow;
    return {...row.toJson(), 'ownerId': '', 'leaseExpiresAt': 0};
  }

  static Map<String, dynamic> _invalidationForSync(
    LedgerReconciliationRunInvalidationRow row,
  ) => {...row.toJson(), 'id': 0};

  static Map<String, dynamic> _observationForSync(
    CardEvolutionObservationRow row,
  ) => {
    ...row.toJson(),
    'id': _observationId(row.sessionId, row.semanticScopeKey),
  };

  static String _observationId(String sessionId, String semanticScopeKey) =>
      'cloud-observation-${computeHash('$sessionId\u001f$semanticScopeKey')}';

  static String _manifestKey(LorebookUseManifestRow row) =>
      '${row.messageId}\u001f${row.swipeId}\u001f${row.agentSwipeId}';

  static String _manifestEntryKey(LorebookUseManifestEntryRow row) =>
      '${row.messageId}\u001f${row.swipeId}\u001f${row.agentSwipeId}'
      '\u001f${row.lorebookId}\u001f${row.entryId}\u001f${row.entryOrder}';

  static Map<String, dynamic> _claimForSync(DataClass value) {
    final row = value as CardEvolutionClaimRow;
    return {
      ...row.toJson(),
      'ownerId': '',
      'leaseExpiresAt': 0,
      'rewriteJobId': null,
      'selectedInputJson': null,
      'writerOptionsJson': '{}',
      'failureCode': null,
      'failureDetail': null,
      'failedAt': null,
    };
  }

  LedgerReconciliationRun _runFromRow(
    LedgerReconciliationSuccessfulRunRow row,
  ) {
    final anchors = (jsonDecode(row.anchorsJson) as List)
        .cast<Map<String, dynamic>>()
        .map(
          (item) => ReconciliationAnchor(
            messageId: item['messageId'] as String,
            swipeId: item['swipeId'] as int,
            agentSwipeId: item['agentSwipeId'] as int,
            role: item['role'] as String,
            contentHash: item['contentHash'] as String,
          ),
        )
        .toList();
    final refs = (jsonDecode(row.acceptedManifestRefsJson) as List)
        .cast<Map<String, dynamic>>()
        .map(
          (item) => AcceptedManifestRef(
            acceptanceId: item['acceptanceId'] as String,
            sessionId: item['sessionId'] as String,
            messageId: item['messageId'] as String,
            swipeId: item['swipeId'] as int,
            agentSwipeId: item['agentSwipeId'] as int,
            manifestHash: item['manifestHash'] as String,
            acceptedByUserMessageId: item['acceptedByUserMessageId'] as String,
          ),
        )
        .toList();
    return LedgerReconciliationRun(
      id: row.id,
      sessionId: row.sessionId,
      ordinal: row.ordinal,
      anchors: anchors,
      acceptedManifestRefs: refs,
      effectiveCanonStamp: row.effectiveCanonStamp,
      effectiveCanonRevision: row.effectiveCanonRevision,
      effectiveCanonHash: row.effectiveCanonHash,
      canonicalResult: Map<String, dynamic>.from(
        jsonDecode(row.canonicalResultJson) as Map,
      ),
      predecessorChainHash: row.predecessorChainHash,
      contractVersion: row.contractVersion,
      opsApplied: (jsonDecode(row.opsAppliedJson) as List).cast<String>(),
      createdAt: row.createdAt,
    );
  }

  static List<String> _strings(String value) =>
      (jsonDecode(value) as List).cast<String>();

  static void _requireSession(String expected, String actual) {
    if (actual != expected) throw const FormatException('Session mismatch');
  }

  static List<List<String>> _mergeClusters(String first, String second) {
    final result = <List<String>>[];
    for (final encoded in [first, second]) {
      for (final raw in jsonDecode(encoded) as List) {
        final cluster = (raw as List).cast<String>().toSet().toList()..sort();
        if (!result.any((item) => _sameStrings(item, cluster))) {
          result.add(cluster);
        }
      }
    }
    result.sort((a, b) => a.join('\u001f').compareTo(b.join('\u001f')));
    return result;
  }

  static bool _sameStrings(List<String> a, List<String> b) =>
      a.length == b.length && a.indexed.every((item) => item.$2 == b[item.$1]);

  static int? _maxNullable(int? a, int? b) {
    if (a == null) return b;
    if (b == null) return a;
    return a > b ? a : b;
  }

  static String _mergedObservationStatus(String a, String b) {
    const rank = {'active': 0, 'promoted': 1, 'expired': 2, 'consumed': 3};
    return rank[a]! >= rank[b]! ? a : b;
  }

  @override
  Future<void> deleteBySessionId(String sessionId) async {
    await _db.transaction(() async {
      await _clearReconciliationLane(sessionId);
    });
  }
}

Map<String, dynamic> _emptyPayload(String sessionId) => {
  '__reconciliationState': true,
  'schemaVersion': 2,
  'sessionId': sessionId,
  'runs': <dynamic>[],
  'effects': <dynamic>[],
  'invalidations': <dynamic>[],
  'manifests': <dynamic>[],
  'manifestEntries': <dynamic>[],
  'acceptances': <dynamic>[],
  'collectors': <dynamic>[],
  'observations': <dynamic>[],
  'completedClaims': <dynamic>[],
};

String _integrityReason(ReconciliationRunIntegrity integrity) =>
    switch (integrity) {
      ReconciliationRunMalformed(:final reason) => reason,
      ReconciliationRunChainGap(:final reason) => reason,
      ReconciliationRunConcurrencyConflict(:final reason) => reason,
      ReconciliationRunConflict(:final reason) => reason,
      _ => integrity.runtimeType.toString(),
    };

enum _RunMergeDecision { merge, keepLocal, replaceLocal }

final class _NormalizedReconciliationPayload {
  const _NormalizedReconciliationPayload({
    required this.runs,
    required this.invalidations,
    required this.idMap,
    required this.identitiesChanged,
  });

  final List<Map<String, dynamic>> runs;
  final List<Map<String, dynamic>> invalidations;
  final Map<String, String> idMap;
  final bool identitiesChanged;
}
