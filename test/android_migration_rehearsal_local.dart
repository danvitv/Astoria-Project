// Opt-in rehearsal for slice C on private copies of a real database. It is
// skipped unless ASTORIA_CHAT_MIGRATION_REHEARSAL_DIR names a directory with
// `control.db` and `migrated.db`, both copied from the same legacy database.
// Set ASTORIA_CHAT_MIGRATION_REHEARSAL_NATIVE=1 to use the production native
// executor composition with those explicit copy paths, not the live DB path.
// Nothing is printed except counts, timings and hashes: no chat text.
//
// The control copy keeps the legacy backend; the other copy is migrated. Both
// then run the same Delete -> Regenerate-commit -> Delete sequence and every
// session-scoped table is compared. Provider traffic is refused, so the reply
// itself is not generated: "Regenerate" is its durable commit.
//
// Two things cannot be byte-equal across backends and are compared otherwise:
//  - the payload tables themselves: messages are compared as re-read models;
//  - `history_source_generations.revision`, a change counter raised by source
//    triggers, compared as the per-step deltas of the same operations.
//
// Before the first edit the derived history index of the migrated copy is
// legitimately reset by publication; that reset is asserted directly, and
// from the first edit on the index row must match the control again.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' hide isNull;
import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/material.dart';
import 'package:glaze_flutter/core/services/android_snapshot_namespace.dart';
import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_migration_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_message_storage_repo.dart';
import 'package:glaze_flutter/core/db/repositories/chat_repo.dart';
import 'package:glaze_flutter/core/models/chat_message.dart';
import 'package:glaze_flutter/core/state/db_provider.dart';
import 'package:glaze_flutter/features/chat/chat_message_service.dart';

final _serviceProvider = Provider(ChatMessageService.new);

const _generations = 'history_source_generations';

/// The payload itself: rows in one copy, a blob in the other.
const _backendTables = {'chat_message_rows', 'chat_message_storage_rows'};

const _stageOrder = [
  'before',
  'after_delete',
  'after_regenerate_reply',
  'after_regenerate_swipe',
  'after_second_delete',
];

final _uuid = RegExp(
  r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
);
final _clock = RegExp(r'\d{11,}');

class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

String _digest(Iterable<String> parts) {
  final sink = _DigestSink();
  final input = sha256.startChunkedConversion(sink);
  var count = 0;
  for (final part in parts) {
    input.add(utf8.encode(part));
    input.add(const [10]);
    count++;
  }
  input.close();
  return '$count:${sink.value}';
}

String _messages(Iterable<ChatMessage> messages) =>
    _digest(messages.map((message) => jsonEncode(message.toJson())));

/// Run-generated identifiers and wall-clock numbers are not backend
/// behaviour. Everything else is compared byte for byte.
Object? _normalize(Object? value) {
  if (value is! String) return value;
  return value.replaceAll(_uuid, '<uuid>').replaceAll(_clock, '<clock>');
}

Future<AppDatabase> _open(File file) async {
  final db = AppDatabase.fixedNativeFile(file);
  await db.customSelect('SELECT 1').get();
  return db;
}

Future<int?> _sourceRevision(AppDatabase db, String sessionId) async {
  final rows = await db
      .customSelect(
        'SELECT revision FROM $_generations WHERE session_id = ?',
        variables: [Variable.withString(sessionId)],
      )
      .get();
  return rows.isEmpty ? null : rows.single.read<int>('revision');
}

Future<
  ({
    Map<String, String> tables,
    int? sourceRevision,
    Map<String, Object?>? sourceRow,
  })
>
_tables(
  AppDatabase db, {
  required Set<String> sessions,
  required Set<String> characters,
}) async {
  final names = [
    for (final row
        in await db
            .customSelect("SELECT name FROM sqlite_master WHERE type='table'")
            .get())
      row.read<String>('name'),
  ]..sort();
  final result = <String, String>{};
  int? sourceRevision;
  Map<String, Object?>? sourceRow;
  for (final name in names) {
    if (!RegExp(r'^[a-z0-9_]+$').hasMatch(name)) continue;
    if (_operationCheck &&
        !const {
          'tracker_rows',
          'tracker_snapshots',
          'session_canon_checkpoint_rows',
        }.contains(name)) {
      continue;
    }
    // The cross-backend comparator already excludes these storage tables.
    // Message content is checked independently through fresh durable reads.
    if (name == 'chat_message_rows' || name == 'chat_message_storage_rows') {
      continue;
    }
    final columns = [
      for (final row
          in await db.customSelect('PRAGMA table_info("$name")').get())
        row.read<String>('name'),
    ];
    final isCharacterTable = const {
      'characters',
      'character_revision_rows',
    }.contains(name);
    final scope = isCharacterTable
        ? columns
              .where((c) => c.endsWith('character_id') || c == 'char_id')
              .firstOrNull
        : const [
            'session_id',
            'chat_session_id',
          ].where(columns.contains).firstOrNull;
    if (scope == null) continue;
    final projection = columns
        .where((column) => !column.endsWith('_at') && column != 'messages_json')
        .map((column) => '"${column.replaceAll('"', '""')}"')
        .join(', ');
    final ids = isCharacterTable ? characters : sessions;
    final encoded = <String>[];
    for (final id in ids) {
      for (var offset = 0; ; offset += 4) {
        final rows = await db
            .customSelect(
              'SELECT $projection FROM "$name" WHERE "$scope" = ? '
              'ORDER BY rowid LIMIT 4 OFFSET ?',
              variables: [Variable.withString(id), Variable.withInt(offset)],
            )
            .get();
        for (final row in rows) {
          if (name == _generations) {
            final revision = row.data['revision'];
            if (revision is int) sourceRevision = revision;
            sourceRow = Map.of(row.data);
          }
          encoded.add(
            _digest([
              jsonEncode({
                for (final entry in row.data.entries)
                  // The payload is compared as messages; `_at` columns are
                  // clocks; the revision is compared as deltas.
                  if (!entry.key.endsWith('_at') &&
                      entry.key != 'messages_json' &&
                      !(name == _generations && entry.key == 'revision'))
                    entry.key: _normalize(entry.value),
              }),
            ]),
          );
        }
        if (rows.length < 4) break;
      }
    }
    encoded.sort();
    result[name] = encoded.isEmpty ? '0:-' : _digest(encoded);
  }
  return (tables: result, sourceRevision: sourceRevision, sourceRow: sourceRow);
}

typedef _Stage = ({
  String messages,
  String durableMessages,
  int? sourceRevision,
  Map<String, Object?>? sourceRow,
  Map<String, String> tables,
});

/// The session handed back by the writer and the session as the reader of
/// this very connection loads it again: both are recorded.
Future<_Stage> _stage(
  ProviderContainer container,
  ChatSession session,
  ChatRepo chatRepo,
) async {
  final durable = (await chatRepo.getById(session.id))!;
  final tables = await _tables(
    container.read(appDbProvider),
    sessions: {session.id},
    characters: {session.characterId},
  );
  return (
    messages: _messages(session.messages),
    durableMessages: _messages(durable.messages),
    sourceRevision: tables.sourceRevision,
    sourceRow: tables.sourceRow,
    tables: tables.tables,
  );
}

bool _operationCheck = false;

Future<Map<String, Object?>> _run(
  File file, {
  required String sessionId,
  required bool migrate,
  bool publishedOnly = false,
  bool operationsOnly = false,
}) async {
  final report = <String, Object?>{'file': file.uri.pathSegments.last};
  debugPrint('ASTORIA_STAGE opening');
  var db = await _open(file);
  try {
    final migration = ChatMessageMigrationRepo(db);
    final storage = ChatMessageStorageRepo(db);
    report['status_before'] = (await migration.status(sessionId)).name;
    if (operationsOnly) expect(report['status_before'], 'rows');
    if (!operationsOnly) {
      debugPrint('ASTORIA_STAGE source digest');
      report['raw_before'] = _digest(
        (await storage.loadRawMessagesBySessionId(sessionId))!.map(jsonEncode),
      );
    }
    if (migrate) {
      final free = await chatMessageMigrationFreeBytes(db);
      report['free_bytes'] = free;
      final revisionBefore = await _sourceRevision(db, sessionId);
      var batches = 0;
      final watch = Stopwatch()..start();
      debugPrint('ASTORIA_STAGE migration begin free=$free');
      await migration.migrate(
        sessionId,
        freeBytes: () async => free,
        shouldPause: () => false,
        onProgress: (copied, total) {
          if (copied > 0 && (++batches % 10 == 0 || copied == total)) {
            debugPrint('ASTORIA_STAGE migration $copied/$total');
          }
        },
      );
      debugPrint(
        'ASTORIA_STAGE migration returned ms=${watch.elapsedMilliseconds}',
      );
      final revisionAfter = await _sourceRevision(db, sessionId);
      report
        ..['migrate_ms'] = watch.elapsedMilliseconds
        ..['batches'] = batches
        ..['status_after'] = (await migration.status(sessionId)).name
        ..['migration_revision_delta'] =
            revisionBefore != null && revisionAfter != null
            ? revisionAfter - revisionBefore
            : null;
    }
  } finally {
    await db.close();
  }

  // Reopen: nothing of the migrated connection may be relied upon.
  debugPrint('ASTORIA_STAGE reopen');
  final reopened = await _open(file);
  db = reopened;
  if (publishedOnly) {
    try {
      expect(report['status_before'], 'legacy');
      expect(report['status_after'], 'rows');
      expect(
        await ChatMessageMigrationRepo(db).status(sessionId),
        ChatMessageMigrationStatus.rows,
      );
      final raw = (await ChatMessageStorageRepo(
        db,
      ).loadRawMessagesBySessionId(sessionId))!;
      expect(raw.length, 1029);
      expect(_digest(raw.map(jsonEncode)), report['raw_before']);
      expect(report['migration_revision_delta'], greaterThan(0));
      debugPrint('ASTORIA_STAGE published and reopened count=${raw.length}');
      return report;
    } finally {
      await db.close();
    }
  }
  if (migrate) {
    report['raw_after'] = _digest(
      (await ChatMessageStorageRepo(
        db,
      ).loadRawMessagesBySessionId(sessionId))!.map(jsonEncode),
    );
  }
  final container = ProviderContainer(
    overrides: [appDbProvider.overrideWithValue(db)],
  );
  try {
    final stages = <String, _Stage>{};
    final chatRepo = container.read(chatRepoProvider);
    final service = container.read(_serviceProvider);
    // The snapshot of every table is the harness's own work, not a write. It
    // is timed apart so that it is never counted as an operation.
    final stageMs = <String, int>{};
    report['stage_ms'] = stageMs;
    Future<_Stage> capture(String name, ChatSession session) async {
      debugPrint('ASTORIA_STAGE capture $name begin');
      final timer = Stopwatch()..start();
      final stage = await _stage(container, session, chatRepo);
      if (operationsOnly) expect(stage.messages, stage.durableMessages);
      stageMs[name] = timer.elapsedMilliseconds;
      debugPrint('ASTORIA_STAGE capture $name done');
      return stages[name] = stage;
    }

    var watch = Stopwatch()..start();
    final loaded = (await chatRepo.getById(sessionId))!;
    report['load_ms'] = watch.elapsedMilliseconds;
    report['model_before'] = _messages(loaded.messages);
    await capture('before', loaded);
    final count = loaded.messages.length;
    final reply = loaded.messages.last;

    watch = Stopwatch()..start();
    debugPrint('ASTORIA_STAGE delete begin');
    final deleted = await service.deleteMessages(loaded, {count - 1});
    report['delete_ms'] = watch.elapsedMilliseconds;
    await capture('after_delete', deleted);
    final deletedDigest = _messages(loaded.messages.take(count - 1));
    report['delete_prefix_kept'] =
        stages['after_delete']!.messages == deletedDigest;
    report['deleted_reply_role'] = reply.role;

    // Regenerate answers the surviving last message. An appended reply and a
    // new swipe are the two durable shapes a generation commit can take; the
    // text is the deleted reply's own, so nothing is invented here.
    watch = Stopwatch()..start();
    debugPrint('ASTORIA_STAGE reply commit begin');
    final appended = ChatMessage(
      id: 'rehearsal-reply',
      role: 'assistant',
      content: reply.content,
    );
    var base = (await chatRepo.getById(sessionId))!;
    var committed = await chatRepo.commitGenerationResult(
      baseSession: base,
      generatedSession: base.copyWith(messages: [...base.messages, appended]),
      regenTargetId: null,
    );
    final replyMs = watch.elapsedMilliseconds;
    report['regenerate_reply_ms'] = replyMs;
    report['regenerate_reply_shape'] =
        committed != null &&
        committed.messages.length == count &&
        committed.messages.last.id == appended.id &&
        _messages(committed.messages.take(count - 1)) == deletedDigest;
    if (committed != null) {
      await capture('after_regenerate_reply', committed);
      base = committed;
      final last = base.messages.last;
      final swipes = [...last.swipes, last.content];
      final withSwipe = last.copyWith(
        content: last.content,
        swipes: swipes,
        swipeId: swipes.length - 1,
      );
      watch = Stopwatch()..start();
      debugPrint('ASTORIA_STAGE swipe commit begin');
      committed = await chatRepo.commitGenerationResult(
        baseSession: base,
        generatedSession: base.copyWith(
          messages: [...base.messages.take(count - 1), withSwipe],
        ),
        regenTargetId: last.id,
      );
      report['regenerate_swipe_ms'] = watch.elapsedMilliseconds;
      report['regenerate_swipe_shape'] =
          committed != null &&
          committed.messages.length == count &&
          committed.messages.last.swipeId == swipes.length - 1 &&
          committed.messages.last.swipes.length == swipes.length &&
          _messages(committed.messages.take(count - 1)) == deletedDigest;
    }
    if (committed != null) {
      await capture('after_regenerate_swipe', committed);
    }

    watch = Stopwatch()..start();
    debugPrint('ASTORIA_STAGE second delete begin');
    final deletedAgain = await service.deleteMessages(committed ?? base, {
      (committed ?? base).messages.length - 1,
    });
    report['second_delete_ms'] = watch.elapsedMilliseconds;
    await capture('after_second_delete', deletedAgain);
    report['second_delete_restores_prefix'] =
        stages['after_second_delete']!.messages == deletedDigest;
    if (operationsOnly) {
      expect(count, 1029);
      for (final table in [
        'tracker_rows',
        'tracker_snapshots',
        'session_canon_checkpoint_rows',
      ]) {
        final first = stages['after_delete']!.tables;
        final second = stages['after_second_delete']!.tables;
        expect(first.containsKey(table) && second.containsKey(table), isTrue);
        expect(first[table], second[table]);
        debugPrint('ASTORIA_STAGE rollback parity $table');
      }
    }
    report['stages'] = {
      for (final key in _stageOrder)
        if (stages[key] case final stage?)
          key: {
            'messages': stage.messages,
            'durable_messages': stage.durableMessages,
            'source_revision': stage.sourceRevision,
            'source': stage.sourceRow,
            'tables': stage.tables,
          },
    };
  } finally {
    container.dispose();
    await db.close();
  }
  return report;
}

Map<String, Map<String, Object?>> _stagesOf(Map<String, Object?> report) => {
  for (final entry in (report['stages']! as Map<String, Object?>).entries)
    entry.key: entry.value! as Map<String, Object?>,
};

/// Revision change per operation, in stage order.
List<String> _revisionDeltas(Map<String, Object?> report) {
  final stages = _stagesOf(report);
  return [
    for (var i = 1; i < _stageOrder.length; i++)
      switch ((
        stages[_stageOrder[i - 1]]?['source_revision'],
        stages[_stageOrder[i]]?['source_revision'],
      )) {
        (final int from, final int to) => '${_stageOrder[i]}:${to - from}',
        _ => '${_stageOrder[i]}:?',
      },
  ];
}

List<String> _differences(
  Map<String, Object?> control,
  Map<String, Object?> migrated,
) {
  final differences = <String>[];
  final controlStages = _stagesOf(control);
  final migratedStages = _stagesOf(migrated);
  if (!setEquals(controlStages.keys.toSet(), migratedStages.keys.toSet())) {
    differences.add(
      'stages: ${controlStages.keys.toList()} vs ${migratedStages.keys.toList()}',
    );
  }
  for (final name in controlStages.keys) {
    final a = controlStages[name]!;
    final b = migratedStages[name];
    if (b == null) continue;
    for (final key in const ['messages', 'durable_messages']) {
      if (a[key] != b[key]) differences.add('$name: $key');
    }
    final tablesA = a['tables']! as Map<String, String>;
    final tablesB = b['tables']! as Map<String, String>;
    for (final table in {...tablesA.keys, ...tablesB.keys}) {
      // Publication changes the history source, so the derived index is
      // invalidated before the first edit. That reset is asserted explicitly
      // instead of being compared with the untouched control.
      if (name == 'before' && table == _generations) continue;
      if (!_backendTables.contains(table) && tablesA[table] != tablesB[table]) {
        differences.add('$name: $table');
      }
    }
  }
  final controlDeltas = _revisionDeltas(control);
  final migratedDeltas = _revisionDeltas(migrated);
  if (!listEquals(controlDeltas, migratedDeltas)) {
    differences.add(
      'source revision deltas: $controlDeltas vs $migratedDeltas',
    );
  }
  return differences;
}

Map<String, Object?> _summary(Map<String, Object?> report) => {
  for (final entry in report.entries)
    if (entry.key != 'stages') entry.key: entry.value,
  'source_revision_deltas': _revisionDeltas(report),
  'source_generations': {
    for (final entry in _stagesOf(report).entries)
      if (entry.value['source'] case final Map<String, Object?> source)
        entry.key: {
          for (final key in const ['state', 'checkpoint', 'unit_count'])
            key: source[key],
        },
  },
};

void expect(Object? actual, Object? expected) {
  final ok = expected is bool Function(Object?)
      ? expected(actual)
      : actual == expected;
  if (!ok) throw StateError('Rehearsal assertion failed');
}

bool isTrue(Object? x) => x == true;
bool isNull(Object? x) => x == null;
bool isEmpty(Object? x) => x is Iterable && x.isEmpty;
bool Function(Object?) greaterThan(int min) =>
    (x) => x is int && x > min;
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    const MaterialApp(
      home: Scaffold(body: Center(child: Text('Android migration rehearsal'))),
    ),
  );
  try {
    final namespace = await AndroidSnapshotNamespace.forStartup();
    if (namespace == null) throw StateError('Missing Android namespace');
    final rehearsalDir = '${namespace.dataRoot}/rehearsal';
    const sessionId = 'mvx1zaj2008r_0';
    final controlFile = File('$rehearsalDir/control/astoria.db');
    final migratedFile = File('$rehearsalDir/migrated/astoria.db');
    final controlReport = File('$rehearsalDir/control.json');
    final isControl = await controlFile.exists();
    if (isControl == await migratedFile.exists()) {
      throw StateError('Expected exactly one scratch copy');
    }
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    if (isControl) {
      final control = await HttpOverrides.runZoned(
        () => _run(controlFile, sessionId: sessionId, migrate: false),
        createHttpClient: (_) =>
            throw StateError('Network is refused in the rehearsal'),
      );
      await controlReport.writeAsString(jsonEncode(control), flush: true);
      debugPrint('ASTORIA_ANDROID_CONTROL_PASS');
      return;
    }
    final migratedOnly = await File('$rehearsalDir/migrated-only').exists();
    _operationCheck = await File('$rehearsalDir/operations-only').exists();
    if (_operationCheck) {
      final report = await HttpOverrides.runZoned(
        () => _run(
          migratedFile,
          sessionId: sessionId,
          migrate: false,
          operationsOnly: true,
        ),
        createHttpClient: (_) =>
            throw StateError('Network is refused in the rehearsal'),
      );
      for (final key in [
        'delete_prefix_kept',
        'regenerate_reply_shape',
        'regenerate_swipe_shape',
        'second_delete_restores_prefix',
      ]) {
        expect(report[key], isTrue);
      }
      debugPrint(
        'ASTORIA_ANDROID_OPERATIONS_PASS delete=${report['delete_ms']} reply=${report['regenerate_reply_ms']} swipe=${report['regenerate_swipe_ms']} second_delete=${report['second_delete_ms']}',
      );
      return;
    }
    if (migratedOnly) {
      final report = await HttpOverrides.runZoned(
        () => _run(
          migratedFile,
          sessionId: sessionId,
          migrate: true,
          publishedOnly: true,
        ),
        createHttpClient: (_) =>
            throw StateError('Network is refused in the rehearsal'),
      );
      debugPrint(
        'ASTORIA_ANDROID_MIGRATED_ONLY_PASS ms=${report['migrate_ms']} batches=${report['batches']}',
      );
      return;
    }
    final control = migratedOnly
        ? null
        : jsonDecode(await controlReport.readAsString())
              as Map<String, Object?>;
    final migrated = await HttpOverrides.runZoned(
      () => _run(migratedFile, sessionId: sessionId, migrate: true),
      createHttpClient: (_) =>
          throw StateError('Network is refused in the rehearsal'),
    );
    final differences = control == null
        ? null
        : _differences(control, migrated);
    // ignore: avoid_print
    print(
      jsonEncode({
        if (control != null) 'control': _summary(control),
        'migrated': _summary(migrated),
        'differences': differences,
        // Per-table hashes only when something differs: they name the table.
        if (control != null &&
            differences != null &&
            differences.isNotEmpty) ...{
          'control_stages': control['stages'],
          'migrated_stages': migrated['stages'],
        },
      }),
    );

    expect(migrated['status_before'], 'legacy');
    expect(migrated['status_after'], 'rows');
    expect(migrated['raw_after'], migrated['raw_before']);
    // Publication is a source change: the derived history index must be
    // invalidated so the worker rebuilds it from the row-backed source.
    final migratedSource =
        _stagesOf(migrated)['before']!['source']! as Map<String, Object?>;
    expect(migratedSource['state'], 'incomplete');
    expect(migratedSource['checkpoint'], 0);
    expect(migratedSource['integrity'], isNull);
    expect(migrated['migration_revision_delta'], greaterThan(0));
    expect(migrated['model_before'], migrated['raw_before']);
    expect(migrated['delete_prefix_kept'], isTrue);
    expect(migrated['regenerate_reply_shape'], isTrue);
    expect(migrated['regenerate_swipe_shape'], isTrue);
    expect(migrated['second_delete_restores_prefix'], isTrue);
    if (control != null) {
      expect(migrated['model_before'], control['model_before']);
      expect(control['delete_prefix_kept'], isTrue);
      expect(control['regenerate_reply_shape'], isTrue);
      expect(control['regenerate_swipe_shape'], isTrue);
      expect(control['second_delete_restores_prefix'], isTrue);
      expect(differences, isEmpty);
    }
    debugPrint(
      migratedOnly
          ? 'ASTORIA_ANDROID_MIGRATED_ONLY_PASS'
          : 'ASTORIA_ANDROID_REHEARSAL_PASS',
    );
  } catch (e, st) {
    debugPrint('ASTORIA_ANDROID_REHEARSAL_FAIL ${e.runtimeType}\n$st');
  }
}
