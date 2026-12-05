part of 'reconciliation_state_sync_store.dart';

/// A transaction-scoped DB source. Pages contain exactly one physical
/// row: effects can contain entire knowledge snapshots and must not accumulate.
final class _ReconciliationDatabaseSource implements ReconciliationStateSource {
  _ReconciliationDatabaseSource(this._db, this.sessionId);

  final AppDatabase _db;
  // This source reads inside one transaction, so its snapshots cannot be
  // released while it is open.
  late final _manifests = LorebookManifestStorage(_db, cacheSnapshots: true);
  bool _open = true;

  @override
  final String sessionId;

  @override
  int get schemaVersion => ReconciliationJsonCodec.compactSchemaVersion;

  void close() => _open = false;

  void _requireOpen() {
    if (!_open) throw StateError('Reconciliation export snapshot has closed');
  }

  /// Preflight covers the actual rows a local bulk read consumes, not only the
  /// completed/scrubbed export view. Failed collectors can carry large details.
  Stream<Map<String, dynamic>> readLocalMetadata(
    ReconciliationSection section,
  ) {
    _requireOpen();
    if (section == ReconciliationSection.collectors) {
      return _pages(_db.cardEvolutionCollectorRuns, [
        'collector_ordinal',
      ], integerOrder: true);
    }
    return readSection(section);
  }

  @override
  Stream<Map<String, dynamic>> readSection(
    ReconciliationSection section,
  ) async* {
    _requireOpen();
    final Stream<Map<String, dynamic>> rows;
    switch (section) {
      case ReconciliationSection.runs:
        rows = _pages(_db.ledgerReconciliationSuccessfulRuns, [
          'ordinal',
        ], integerOrder: true);
      case ReconciliationSection.effects:
        rows = _effects();
      case ReconciliationSection.invalidations:
        rows = _pages(
          _db.ledgerReconciliationRunInvalidations,
          ['run_id', 'cause_message_id', 'reason'],
          normalize: ReconciliationStateSyncStore._invalidationForSync,
        );
      case ReconciliationSection.manifests:
        rows = _pages(
          _db.lorebookUseManifests,
          [_manifestSortKey],
          expand: _manifests.logicalManifestRow,
        );
      case ReconciliationSection.manifestEntries:
        rows = _pages(
          _db.lorebookUseManifestEntries,
          [_manifestEntrySortKey],
          expand: _manifests.logicalEntryRow,
        );
      case ReconciliationSection.acceptances:
        rows = _pages(_db.lorebookUseAcceptanceRecords, ['acceptance_id']);
      case ReconciliationSection.collectors:
        rows = _pages(
          _db.cardEvolutionCollectorRuns,
          ['collector_ordinal'],
          integerOrder: true,
          filter: "status = 'completed'",
          normalize: ReconciliationStateSyncStore._collectorForSync,
        );
      case ReconciliationSection.observations:
        rows = _pages(
          _db.cardEvolutionObservations,
          ['semantic_scope_key'],
          normalize: ReconciliationStateSyncStore._observationForSync,
        );
      case ReconciliationSection.completedClaims:
        rows = _pages(
          _db.cardEvolutionClaims,
          ['input_hash'],
          filter:
              "status = 'completed' AND EXISTS ("
              'SELECT 1 FROM card_evolution_collector_runs AS collector '
              'WHERE collector.session_id = card_evolution_claims.session_id '
              "AND collector.status = 'completed' "
              'AND collector.collector_ordinal = '
              'card_evolution_claims.predecessor_run_ordinal '
              'AND collector.reconciliation_chain_hash = '
              'card_evolution_claims.predecessor_cursor_hash)',
          normalize: ReconciliationStateSyncStore._claimForSync,
        );
    }
    var count = 0;
    await for (final row in rows) {
      _requireOpen();
      if (_isReconciliationMetadata(section) &&
          ++count > ReconciliationJsonCodec.maxRunRows) {
        throw const FormatException(
          'Reconciliation metadata exceeds row budget',
        );
      }
      // Export encoding/fingerprinting and local metadata preflight enforce the
      // exact encoded record budget. Do not serialize their rows a second time.
      // Effects retain their own pre-decode budget check below.
      yield row;
    }
  }

  /// Compact sessions publish their checkpoints, transitions and effect
  /// metadata directly from immutable rows: no snapshot is rebuilt on push.
  /// Everything else is exported as the exact logical v1 row.
  Stream<Map<String, dynamic>> _effects() async* {
    final repo = LedgerReconciliationRunRepo(_db);
    final marker = await (_db.select(
      _db.reconciliationStateStorageRows,
    )..where((t) => t.sessionId.equals(sessionId))).getSingleOrNull();
    final compact =
        marker != null &&
        marker.isPublished &&
        marker.formatVersion == ReconciliationStateDeltaCodec.version;
    final transitions = _db.reconciliationStateTransitionRows;
    final checkpoints = _db.reconciliationStateCheckpointRows;
    await for (final json in _pages(_db.ledgerReconciliationSuccessfulRuns, [
      'ordinal',
    ], integerOrder: true)) {
      ReconciliationJsonCodec.encodeRow(json);
      final run = LedgerReconciliationSuccessfulRunRow.fromJson(json);
      if (compact && run.ordinal <= marker.migratedRunCount) {
        final transition =
            await (_db.select(transitions)..where(
                  (t) =>
                      t.sessionId.equals(sessionId) &
                      t.runOrdinal.equals(run.ordinal) &
                      t.runId.equals(run.id),
                ))
                .getSingleOrNull();
        final physical =
            await (_db.select(_db.ledgerReconciliationEffects)..where(
                  (t) => t.runId.equals(run.id) & t.sessionId.equals(sessionId),
                ))
                .getSingleOrNull();
        if (transition != null &&
            physical != null &&
            _isRetired(physical) &&
            transition.beforeStateHash == physical.beforeStateHash &&
            transition.afterStateHash == physical.afterStateHash &&
            transition.effectsHash == physical.effectsHash) {
          final checkpoint =
              await (_db.select(checkpoints)..where(
                    (t) =>
                        t.sessionId.equals(sessionId) &
                        t.runOrdinal.equals(run.ordinal - 1),
                  ))
                  .getSingleOrNull();
          if (checkpoint != null) {
            yield {
              'kind': ReconciliationJsonCodec.checkpointKind,
              'ordinal': checkpoint.runOrdinal,
              'ledger': checkpoint.ledgerJson,
              'knowledge': checkpoint.knowledgeJson,
              'hash': checkpoint.stateHash,
            };
          }
          yield {
            'kind': ReconciliationJsonCodec.transitionKind,
            'ordinal': transition.runOrdinal,
            'runId': transition.runId,
            'bridge': transition.bridgeDeltaJson,
            'effect': transition.effectDeltaJson,
            'beforeHash': transition.beforeStateHash,
            'afterHash': transition.afterStateHash,
            'effectsHash': transition.effectsHash,
          };
          yield {
            'kind': ReconciliationJsonCodec.metadataKind,
            'row': ReconciliationJsonCodec.effectMetadata(physical.toJson()),
          };
          continue;
        }
      }
      final effect = await repo.readEffectInSnapshot(
        run.id,
        replayByteLimit: ReconciliationJsonCodec.maxRecordBytes,
      );
      if (effect == null) continue;
      final encoded = effect.toJson();
      // Check the record budget before decoding its potentially huge states.
      ReconciliationJsonCodec.encodeRow(encoded);
      if (repo.validateEffectRow(run, effect) is ReconciliationEffectValid) {
        yield {'kind': ReconciliationJsonCodec.fullEffectKind, 'row': encoded};
      }
    }
  }

  static bool _isRetired(LedgerReconciliationEffectRow row) =>
      row.beforeLedgerJson == '[]' &&
      row.afterLedgerJson == '[]' &&
      row.beforeKnowledgeJson == '[]' &&
      row.afterKnowledgeJson == '[]';

  Stream<Map<String, dynamic>> _pages<D extends DataClass>(
    TableInfo<Table, D> table,
    List<String> order, {
    bool integerOrder = false,
    String? filter,
    Map<String, dynamic> Function(D row)? normalize,
    Future<Map<String, dynamic>> Function(Map<String, dynamic> row)? expand,
  }) async* {
    // SQLite sorts only scalar keys and physical row IDs once, never all the
    // payloads, and never once per page. Scalar discovery is eight rows at a
    // time. Encode strings as UTF-16 keys: SQLite's UTF-8 binary order otherwise
    // differs from Dart compareTo for supplementary Unicode characters.
    final page = '__reconciliation_export_page_${_nextPageId++}';
    final staging = '${page}_keys';
    final raw = '${page}_raw';
    final columns = [for (var i = 0; i < order.length; i++) 'sort_$i'];
    _requireOpen();
    await _db.customStatement(
      'CREATE TEMP TABLE $page '
      '(sequence INTEGER PRIMARY KEY, source_rowid INTEGER NOT NULL)',
    );
    try {
      if (integerOrder) {
        // Integer order already matches Dart's canonical order. Stage just
        // the row IDs in SQLite without round-tripping keys through Drift.
        await _db.customStatement(
          'INSERT INTO $page (source_rowid) '
          'SELECT rowid FROM ${table.actualTableName} '
          'WHERE session_id = ? ${filter == null ? '' : 'AND ($filter)'} '
          'ORDER BY ${order.join(', ')}, rowid',
          [sessionId],
        );
      } else {
        await _db.customStatement(
          'CREATE TEMP TABLE $staging (source_rowid INTEGER PRIMARY KEY, '
          '${columns.join(', ')})',
        );
        // First discover this session once using its existing indexes. Paging the
        // raw scalar table by its integer PK cannot re-sort or scan other chats.
        await _db.customStatement(
          'CREATE TEMP TABLE $raw (source_rowid INTEGER PRIMARY KEY, '
          '${columns.join(', ')})',
        );
        await _db.customStatement(
          'INSERT INTO $raw (source_rowid, ${columns.join(', ')}) '
          'SELECT rowid, ${order.join(', ')} FROM ${table.actualTableName} '
          'WHERE session_id = ? ${filter == null ? '' : 'AND ($filter)'}',
          [sessionId],
        );
        int? physicalCursor;
        while (true) {
          _requireOpen();
          final metadata = await _db
              .customSelect(
                'SELECT source_rowid, ${columns.join(', ')} FROM $raw '
                '${physicalCursor == null ? '' : 'WHERE source_rowid > ?'} '
                'ORDER BY source_rowid LIMIT 8',
                variables: [
                  if (physicalCursor != null) Variable.withInt(physicalCursor),
                ],
              )
              .get();
          if (metadata.isEmpty) break;
          await _db.batch((batch) {
            for (final row in metadata) {
              batch.customStatement(
                'INSERT INTO $staging (source_rowid, ${columns.join(', ')}) '
                'VALUES (${List.filled(columns.length + 1, '?').join(', ')})',
                [
                  row.read<int>('source_rowid'),
                  for (final column in columns)
                    _utf16SortKey(row.data[column] as Object),
                ],
              );
            }
          });
          physicalCursor = metadata.last.read<int>('source_rowid');
        }
        await _db.customStatement('DROP TABLE $raw');
        await _db.customStatement(
          'INSERT INTO $page (source_rowid) '
          'SELECT source_rowid FROM $staging '
          'ORDER BY ${columns.join(', ')}, source_rowid',
        );
        await _db.customStatement('DROP TABLE $staging');
      }
      var cursor = 0;
      while (true) {
        _requireOpen();
        final row = await _db
            .customSelect(
              'SELECT source.*, page.sequence AS __page_sequence '
              'FROM $page AS page JOIN ${table.actualTableName} AS source '
              'ON source.rowid = page.source_rowid '
              'WHERE page.sequence > ? ORDER BY page.sequence LIMIT 1',
              variables: [Variable.withInt(cursor)],
            )
            .getSingleOrNull();
        _requireOpen();
        if (row == null) return;
        cursor = row.read<int>('__page_sequence');
        final mapped = await table.map(row.data);
        final json = normalize?.call(mapped) ?? mapped.toJson();
        yield expand == null ? json : await expand(json);
      }
    } finally {
      if (!integerOrder) {
        await _db.customStatement('DROP TABLE IF EXISTS $raw');
        await _db.customStatement('DROP TABLE IF EXISTS $staging');
      }
      await _db.customStatement('DROP TABLE IF EXISTS $page');
    }
  }

  static var _nextPageId = 0;

  static Object _utf16SortKey(Object value) => value is String
      ? value.codeUnits
            .map((unit) => unit.toRadixString(16).padLeft(4, '0'))
            .join()
      : value;

  // Match the legacy Dart CONCAT keys, not numeric multi-column ordering.
  // In particular entryOrder 1, 10, 2 is intentional wire compatibility.
  static const _manifestSortKey =
      "message_id || char(31) || CAST(swipe_id AS TEXT) || char(31) || "
      'CAST(agent_swipe_id AS TEXT)';
  static const _manifestEntrySortKey =
      '$_manifestSortKey || char(31) || lorebook_id || char(31) || '
      'entry_id || char(31) || CAST(entry_order AS TEXT)';
}

final class _BoundedReconciliationSource implements ReconciliationStateSource {
  _BoundedReconciliationSource(this._source);
  final ReconciliationStateSource _source;
  int _metadataBytes = 0;
  @override
  String get sessionId => _source.sessionId;
  @override
  int get schemaVersion => _source.schemaVersion;
  @override
  Stream<Map<String, dynamic>> readSection(
    ReconciliationSection section,
  ) async* {
    await for (final row in _source.readSection(section)) {
      final bytes = ReconciliationJsonCodec.encodeRow(row);
      if (_isReconciliationMetadata(section)) {
        _metadataBytes += bytes.length;
        if (_metadataBytes > ReconciliationJsonCodec.maxMetadataBytes) {
          throw const FormatException(
            'Reconciliation metadata exceeds byte budget',
          );
        }
      }
      yield row;
    }
  }
}

bool _isReconciliationMetadata(ReconciliationSection section) =>
    section == ReconciliationSection.runs ||
    section == ReconciliationSection.invalidations ||
    section == ReconciliationSection.collectors;

/// One logical v1 effect plus the compact evidence it was rebuilt from.
final class _LogicalEffect {
  const _LogicalEffect(this.row, this.compact);

  final LedgerReconciliationEffectRow row;
  final _CompactEvidence? compact;
}

final class _CompactEvidence {
  const _CompactEvidence({
    required this.bridge,
    required this.delta,
    this.checkpoint,
  });

  final String bridge;
  final String delta;

  /// The state before the run, present only where a chain restarts.
  final ({int ordinal, String ledgerJson, String knowledgeJson, String hash})?
  checkpoint;
}

/// A schema-2 journal already carries the exact logical rows.
Stream<_LogicalEffect> _logicalEffects(
  Stream<Map<String, dynamic>> records,
) async* {
  await for (final row in records) {
    yield _LogicalEffect(LedgerReconciliationEffectRow.fromJson(row), null);
  }
}

/// Rebuilds exact logical rows from schema-3 records. A transition must follow
/// either a checkpoint of its own or the previous transition; snapshots are
/// accepted only when their hashes equal the immutable transition evidence.
Stream<_LogicalEffect> _decodeEffects(
  Stream<Map<String, dynamic>> records,
) async* {
  ReconciliationStateSnapshot? base;
  var baseOrdinal = -1;
  ({int ordinal, String ledgerJson, String knowledgeJson, String hash})?
  checkpoint;
  ({
    int ordinal,
    String runId,
    ReconciliationStateSnapshot before,
    ReconciliationStateSnapshot after,
    String bridge,
    String delta,
    String beforeHash,
    String afterHash,
    String effectsHash,
  })?
  pending;
  String text(Map<String, dynamic> record, String key) {
    final value = record[key];
    if (value is! String || value.isEmpty) {
      throw const FormatException('Invalid reconciliation compact record');
    }
    return value;
  }

  int ordinal(Map<String, dynamic> record) {
    final value = record['ordinal'];
    if (value is! int || value < 0) {
      throw const FormatException('Invalid reconciliation compact record');
    }
    return value;
  }

  await for (final record in records) {
    switch (record['kind']) {
      case ReconciliationJsonCodec.checkpointKind:
        if (pending != null) {
          throw const FormatException('Truncated reconciliation transition');
        }
        final at = ordinal(record);
        final snapshot = ReconciliationStateSnapshot.canonicalSnapshot(
          ledgerJson: text(record, 'ledger'),
          knowledgeJson: text(record, 'knowledge'),
        );
        if (snapshot.hash != record['hash']) {
          throw const FormatException(
            'Reconciliation checkpoint hash mismatch',
          );
        }
        base = snapshot;
        baseOrdinal = at;
        checkpoint = (
          ordinal: at,
          ledgerJson: snapshot.ledgerJson,
          knowledgeJson: snapshot.knowledgeJson,
          hash: snapshot.hash,
        );
      case ReconciliationJsonCodec.transitionKind:
        if (pending != null) {
          throw const FormatException('Truncated reconciliation transition');
        }
        final at = ordinal(record);
        if (at == 0 || base == null || baseOrdinal != at - 1) {
          throw const FormatException('Invalid reconciliation compact chain');
        }
        final bridge = text(record, 'bridge');
        final delta = text(record, 'effect');
        final applied = ReconciliationStateDeltaCodec.apply(
          ledgerJson: base.ledgerJson,
          knowledgeJson: base.knowledgeJson,
          deltaJson: bridge,
        );
        final before = ReconciliationStateSnapshot.canonicalSnapshot(
          ledgerJson: applied.ledgerJson,
          knowledgeJson: applied.knowledgeJson,
        );
        final appliedAfter = ReconciliationStateDeltaCodec.apply(
          ledgerJson: before.ledgerJson,
          knowledgeJson: before.knowledgeJson,
          deltaJson: delta,
        );
        final snapshot = ReconciliationStateSnapshot.canonicalSnapshot(
          ledgerJson: appliedAfter.ledgerJson,
          knowledgeJson: appliedAfter.knowledgeJson,
        );
        if (before.hash != record['beforeHash'] ||
            snapshot.hash != record['afterHash']) {
          throw const FormatException(
            'Reconciliation transition hash mismatch',
          );
        }
        pending = (
          ordinal: at,
          runId: text(record, 'runId'),
          before: before,
          after: snapshot,
          bridge: bridge,
          delta: delta,
          beforeHash: record['beforeHash'] as String,
          afterHash: record['afterHash'] as String,
          effectsHash: text(record, 'effectsHash'),
        );
        base = snapshot;
        baseOrdinal = at;
      case ReconciliationJsonCodec.metadataKind:
        final open = pending;
        final raw = record['row'];
        if (open == null || raw is! Map) {
          throw const FormatException('Invalid reconciliation effect record');
        }
        final json = <String, dynamic>{
          for (final entry in raw.entries)
            if (entry.key is String) entry.key as String: entry.value,
        };
        // The metadata names exactly one run; snapshots are never accepted on
        // their own, and it must be the run the transition belongs to.
        if (json['runId'] != open.runId ||
            json.containsKey('beforeLedgerJson') ||
            json.containsKey('afterLedgerJson') ||
            json.containsKey('beforeKnowledgeJson') ||
            json.containsKey('afterKnowledgeJson')) {
          throw const FormatException(
            'Reconciliation effect evidence mismatch',
          );
        }
        final LedgerReconciliationEffectRow row;
        try {
          row = LedgerReconciliationEffectRow.fromJson({
            ...json,
            'beforeLedgerJson': open.before.ledgerJson,
            'afterLedgerJson': open.after.ledgerJson,
            'beforeKnowledgeJson': open.before.knowledgeJson,
            'afterKnowledgeJson': open.after.knowledgeJson,
          });
        } on TypeError {
          throw const FormatException('Invalid reconciliation effect record');
        }
        if (row.beforeStateHash != open.beforeHash ||
            row.afterStateHash != open.afterHash ||
            row.effectsHash != open.effectsHash) {
          throw const FormatException(
            'Reconciliation effect evidence mismatch',
          );
        }
        yield _LogicalEffect(
          row,
          _CompactEvidence(
            bridge: open.bridge,
            delta: open.delta,
            checkpoint: checkpoint?.ordinal == open.ordinal - 1
                ? checkpoint
                : null,
          ),
        );
        pending = null;
        checkpoint = null;
      case ReconciliationJsonCodec.fullEffectKind:
        final raw = record['row'];
        if (pending != null || raw is! Map) {
          throw const FormatException('Invalid reconciliation effect record');
        }
        // A full row supplies no stored predecessor for the next transition.
        base = null;
        baseOrdinal = -1;
        checkpoint = null;
        yield _LogicalEffect(
          LedgerReconciliationEffectRow.fromJson(
            Map<String, dynamic>.from(raw),
          ),
          null,
        );
      default:
        throw const FormatException('Invalid reconciliation effect record');
    }
  }
  if (pending != null) {
    throw const FormatException('Truncated reconciliation transition');
  }
}

Future<List<Map<String, dynamic>>> _readReconciliationMetadata(
  ReconciliationStateSource source,
  ReconciliationSection section,
) async {
  final rows = <Map<String, dynamic>>[];
  await for (final row in source.readSection(section)) {
    if (rows.length == ReconciliationJsonCodec.maxRunRows) {
      throw const FormatException('Reconciliation metadata exceeds row budget');
    }
    // Normalization sorts/maps its own copies, never mutates the replay source.
    rows.add(Map<String, dynamic>.from(row));
  }
  return rows;
}
