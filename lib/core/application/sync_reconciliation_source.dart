import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'sync_repo_interfaces.dart';

enum ReconciliationSection {
  runs,
  effects,
  invalidations,
  manifests,
  manifestEntries,
  acceptances,
  collectors,
  observations,
  completedClaims,
}

/// Replayable section rows. No caller needs the whole journal in memory.
abstract interface class ReconciliationStateSource {
  String get sessionId;
  int get schemaVersion;
  Stream<Map<String, dynamic>> readSection(ReconciliationSection section);
}

/// Optional ownership check, also enforced immediately before a DB commit.
abstract interface class ReconciliationSourceGuard {
  void checkCurrent();
}

class ReconciliationFingerprint {
  const ReconciliationFingerprint({
    required this.hash,
    required this.jsonBytes,
  });

  final String hash;
  final int jsonBytes;
}

/// Optional scalable capability; legacy implementations retain their map API.
abstract interface class SyncPagedReconciliationStateStore
    implements SyncReconciliationStateStore {
  Future<bool> hasBySessionId(String sessionId);
  Future<ReconciliationFingerprint?> fingerprintBySessionId(String sessionId);

  /// Holds the DB snapshot only during [consume], which must materialize local
  /// staging or fingerprint rows. Never issue cloud requests from this callback.
  Future<T?> withExportSnapshot<T>(
    String sessionId,
    Future<T> Function(ReconciliationStateSource source) consume,
  );

  /// Replays a fully downloaded, verified local source in one DB transaction.
  /// In particular, normalization/merge decisions must not restart per page.
  Future<void> mergeFromSource(
    String sessionId,
    ReconciliationStateSource source,
  );
}

/// Optional capability: the session's effects are stored as deltas, so the
/// same evidence can be uploaded in a smaller form.
abstract interface class SyncCompactReconciliationStateStore {
  Future<bool> hasCompactStorage(String sessionId);
}

class ReconciliationJsonCodec {
  // These bounds limit the working record/metadata sets, not physical files. the working record/metadata sets, not physical files.
  static const maxRecordBytes = 32 * 1024 * 1024;
  static const maxRunRows = 10000;
  static const maxMetadataBytes = 64 * 1024 * 1024;
  static const maxSnapshotBytes = 8 * 1024 * 1024 * 1024;
  static const maxRows = 500000;

  /// Cloud schemas accepted on pull. Schema 3 carries compact effect records.
  static const compactSchemaVersion = 3;

  static bool isSupportedSchemaVersion(Object? version) =>
      version == 1 || version == 2 || version == compactSchemaVersion;

  static const _snapshotKeys = {
    'beforeLedgerJson',
    'afterLedgerJson',
    'beforeKnowledgeJson',
    'afterKnowledgeJson',
  };

  /// Schema-3 record kinds. Checkpoints and transitions rebuild the snapshots;
  /// [effectMetadata] is the immutable evidence of one effect.
  static const fullEffectKind = 'full';
  static const checkpointKind = 'checkpoint';
  static const transitionKind = 'transition';
  static const metadataKind = 'meta';

  /// The part of a logical effect that both storage forms must agree on.
  /// Key order is preserved, so a compact device and a legacy device encode
  /// identical bytes for the same history.
  static Map<String, dynamic> effectMetadata(Map<String, dynamic> effect) => {
    for (final entry in effect.entries)
      if (!_snapshotKeys.contains(entry.key)) entry.key: entry.value,
  };

  /// Exactly the existing schema-1/2 map encoding, including key/array order.
  /// When [identity] is given it receives the same framing, but effect rows in
  /// their storage-independent form: deltas and checkpoints are one way to
  /// store evidence, and hashing them would make compact and legacy devices
  /// disagree about an identical history forever.
  static Stream<List<int>> encode(
    ReconciliationStateSource source, {
    Future<void> Function(ReconciliationSection, List<int>)? onRow,
    Sink<List<int>>? identity,
  }) async* {
    final header = jsonEncode({
      '__reconciliationState': true,
      'schemaVersion': source.schemaVersion,
      'sessionId': source.sessionId,
    });
    final headerBytes = utf8.encode(header.substring(0, header.length - 1));
    identity?.add(headerBytes);
    yield headerBytes;
    var metadataBytes = 0;
    var runRows = 0;
    var rows = 0;
    for (final section in ReconciliationSection.values) {
      final tag = utf8.encode(',"${section.name}":[');
      identity?.add(tag);
      yield tag;
      var first = true;
      var identityFirst = true;
      await for (final row in source.readSection(section)) {
        if (++rows > maxRows) {
          throw const FormatException('Too many reconciliation records');
        }
        if (!first) yield const [44];
        final bytes = encodeRow(row);
        if (section == ReconciliationSection.runs ||
            section == ReconciliationSection.invalidations ||
            section == ReconciliationSection.collectors) {
          metadataBytes += bytes.length;
          if (metadataBytes > maxMetadataBytes ||
              (section == ReconciliationSection.runs &&
                  ++runRows > maxRunRows)) {
            throw const FormatException(
              'Reconciliation metadata exceeds budget',
            );
          }
        }
        await onRow?.call(section, bytes);
        final projected = identity == null
            ? null
            : section == ReconciliationSection.effects &&
                  source.schemaVersion >= compactSchemaVersion
            ? effectIdentity(row)
            : bytes;
        if (identity != null && projected != null) {
          if (!identityFirst) identity.add(const [44]);
          identity.add(projected);
          identityFirst = false;
        }
        yield bytes;
        first = false;
      }
      yield const [93];
      identity?.add(const [93]);
    }
    yield const [125];
    identity?.add(const [125]);
  }

  /// The storage-independent bytes of one schema-3 effect record, or null for
  /// a checkpoint or transition, which carries no evidence of its own. A
  /// plain logical row has no record kind and is projected the same way.
  static List<int>? effectIdentity(Map<String, dynamic> record) {
    if (!record.containsKey('kind')) {
      return encodeRow({'kind': metadataKind, 'row': effectMetadata(record)});
    }
    final kind = record['kind'];
    if (kind == metadataKind) return encodeRow(record);
    if (kind != fullEffectKind) return null;
    final row = record['row'];
    if (row is! Map) return null;
    return encodeRow({
      'kind': metadataKind,
      'row': effectMetadata(Map<String, dynamic>.from(row)),
    });
  }

  static List<int> encodeRow(Map<String, dynamic> row) {
    final bytes = utf8.encode(jsonEncode(row));
    if (bytes.length > maxRecordBytes) {
      throw const FormatException(
        'Reconciliation record exceeds memory budget',
      );
    }
    return bytes;
  }

  /// `hash` identifies the logical history: compact and legacy storage of the
  /// same effects produce one value. [jsonBytes] is the uploaded wire size.
  static Future<ReconciliationFingerprint> fingerprint(
    ReconciliationStateSource source, {
    Future<void> Function(ReconciliationSection, List<int>)? onRow,
  }) async {
    final result = _DigestSink();
    final hash = sha256.startChunkedConversion(result);
    var bytes = 0;
    await for (final chunk in encode(source, onRow: onRow, identity: hash)) {
      bytes += chunk.length;
      if (bytes > maxSnapshotBytes) {
        throw const FormatException(
          'Reconciliation snapshot exceeds disk budget',
        );
      }
    }
    hash.close();
    return ReconciliationFingerprint(hash: result.value!, jsonBytes: bytes);
  }
}

class MapReconciliationStateSource implements ReconciliationStateSource {
  const MapReconciliationStateSource(this.data);
  final Map<String, dynamic> data;

  @override
  String get sessionId => data['sessionId'] as String;

  @override
  int get schemaVersion => data['schemaVersion'] as int;

  @override
  Stream<Map<String, dynamic>> readSection(
    ReconciliationSection section,
  ) async* {
    final rows = data[section.name] as List? ?? const [];
    for (final row in rows) {
      yield Map<String, dynamic>.from(row as Map);
    }
  }
}

class _DigestSink implements Sink<Digest> {
  String? value;
  @override
  void add(Digest digest) => value = digest.toString();
  @override
  void close() {}
}
