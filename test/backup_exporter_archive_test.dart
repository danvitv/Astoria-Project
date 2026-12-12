import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:glaze_flutter/core/db/app_db.dart';
import 'package:glaze_flutter/core/db/repositories/character_repo.dart';
import 'package:glaze_flutter/core/models/character.dart';
import 'package:glaze_flutter/core/models/gallery_entry.dart';
import 'package:glaze_flutter/core/db/repositories/ledger_reconciliation_run_repo.dart';
import 'package:glaze_flutter/core/db/repositories/lorebook_manifest_storage.dart';
import 'package:glaze_flutter/core/db/repositories/lorebook_use_manifest_repo.dart';
import 'package:glaze_flutter/core/llm/prompt/exact_lorebook_manifest.dart';
import 'package:glaze_flutter/core/models/lorebook.dart';
import 'package:glaze_flutter/core/services/backup/archive_stream.dart';
import 'package:glaze_flutter/core/services/backup/backup_exporter.dart';
import 'package:glaze_flutter/core/services/backup/backup_cancel.dart';
import 'package:glaze_flutter/core/services/backup/backup_secrets.dart';
import 'package:glaze_flutter/core/services/backup/flutter_backup_importer.dart';
import 'package:glaze_flutter/core/services/image_storage_service.dart';
import 'package:glaze_flutter/core/utils/cast_helpers.dart';

void main() {
  late AppDatabase db;
  late Directory tempDir;
  late ImageStorageService imageStorage;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
    tempDir = await Directory.systemTemp.createTemp('glaze_exporter_test_');
    imageStorage = ImageStorageService(tempDir.path);
  });

  tearDown(() async {
    await db.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  const sessionId = 'session';

  test('ZIP restores ordered mixed gallery links after source deletion', () async {
    final repo = CharacterRepo(db);
    final sourceFile = await imageStorage.saveBytes(
      Uint8List.fromList([1, 2, 3]), 'gallery/source', 'shared', 'png');
    final ownFile = await imageStorage.saveBytes(
      Uint8List.fromList([4, 5, 6]), 'gallery/variant', 'own', 'png');
    final entries = [
      GalleryEntry(id: 'shared', characterId: 'variant', imagePath: sourceFile,
        label: 'Shared', createdAt: 100),
      GalleryEntry(id: 'own', characterId: 'variant', imagePath: ownFile,
        label: 'Own', createdAt: 50),
    ];
    await repo.put(const Character(id: 'source', name: 'Source'));
    await repo.put(const Character(id: 'variant', name: 'Variant').copyWith(gallery: entries));
    await repo.delete('source');
    final zip = await BackupExporter(db, imageStorage).buildArchive(tempDir);
    final target = ImageStorageService('${tempDir.path}/restored');
    final restored = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(restored.close);
    await FlutterBackupImporter(restored, target).importFromZipFile(zip.path);
    final stored = await CharacterRepo(restored).getById('variant');
    expect(stored!.gallery, [
      entries[0].copyWith(imagePath: 'gallery/source/shared.png'),
      entries[1].copyWith(imagePath: 'gallery/variant/own.png'),
    ]);
    expect(await File(target.absolutePath(stored.gallery[0].imagePath)!).readAsBytes(), [1, 2, 3]);
    expect(await File(target.absolutePath(stored.gallery[1].imagePath)!).readAsBytes(), [4, 5, 6]);
  });
  const runId = 'run';
  const compactTables = [
    'reconciliation_state_storage_rows',
    'reconciliation_state_checkpoint_rows',
    'reconciliation_state_transition_rows',
  ];

  test('structured Memory evidence raises the minimum backup reader', () async {
    final semantics = jsonEncode({
      'version': 1,
      'claims': [
        {
          'kind': 'witness',
          'value': 'Ari',
          'sourceFingerprint': 'a' * 64,
          'quote': 'Ari witnessed the event.',
        },
      ],
    });
    await db.customStatement(
      'INSERT INTO memory_event_rows '
      '(id, session_id, branch_id, kind, description, state, accepted_at, created_at, semantics_json) '
      "VALUES ('event', 'session', 'session', 'promise', 'A promise', 'open', 1, 1, ?)",
      [semantics],
    );
    await db.customStatement(
      'INSERT INTO memory_event_source_rows '
      '(id, event_id, session_id, branch_id, memory_entry_id, revision_id, fingerprint, source_manifest_json, message_ids_json) '
      "VALUES ('source', 'event', 'session', 'session', 'memory', 'memory:r1', ?, ?, ?)",
      [
        'a' * 64,
        jsonEncode({
          'version': 1,
          'originSessionId': 'session',
          'messages': [
            {'messageId': 'message', 'swipeId': 0, 'agentSwipeId': 0, 'contentHash': 'b' * 64},
          ],
        }),
        '["message"]',
      ],
    );
    final file = await BackupExporter(db, imageStorage).buildArchive(tempDir);
    final input = InputFileStream(file.path);
    final archive = ZipDecoder().decodeStream(input);
    try {
      final manifest =
          jsonDecode(
                utf8.decode(archive.findFile('manifest.json')!.readBytes()!),
              )
              as Map;
      expect(manifest['schemaVersion'], 16);
      final line = await readArchiveFileLines(
        archive.findFile('tables/memory_event_rows.jsonl')!,
      ).single;
      expect((jsonDecode(line) as Map)['semantics_json'], semantics);
    } finally {
      await archive.clear();
      await input.close();
    }
    await FlutterBackupImporter(db, imageStorage).importFromZipFile(file.path);
    expect(
      (await db.select(db.memoryEventRows).getSingle()).semanticsJson,
      semantics,
    );
  });

  Future<({Map<String, dynamic> legacy, LedgerReconciliationEffectRow effect})>
  seedPublishedEffect() async {
    await db
        .into(db.chatSessions)
        .insert(
          ChatSessionsCompanion.insert(
            sessionId: sessionId,
            characterId: 'character',
            sessionIndex: 0,
            messagesJson:
                '[{"id":"message","role":"assistant","content":"canonical","swipes":["canonical"],"agentSwipes":[]}]',
          ),
        );
    final repo = LedgerReconciliationRunRepo(db);
    final run = LedgerReconciliationRun(
      id: runId,
      sessionId: sessionId,
      ordinal: 1,
      anchors: [
        ReconciliationAnchor(
          messageId: 'message',
          swipeId: 0,
          agentSwipeId: 0,
          role: 'assistant',
          contentHash: computeHash('canonical'),
        ),
      ],
      acceptedManifestRefs: const [],
      effectiveCanonStamp: 'stamp',
      effectiveCanonRevision: 1,
      effectiveCanonHash: 'canon',
      canonicalResult: const {'facts': <String>[]},
      predecessorChainHash: '',
      contractVersion: 1,
      opsApplied: const [],
      createdAt: 1,
    );
    expect(await repo.append(run), isA<ReconciliationRunAppended>());
    await repo.recordEffect(
      runId: runId,
      sessionId: sessionId,
      before: const ReconciliationStateSnapshot(
        ledgerJson: '[]',
        knowledgeJson: '[{"id":"prior"}]',
      ),
      after: const ReconciliationStateSnapshot(
        ledgerJson: '[]',
        knowledgeJson: '[{"id":"updated"}]',
      ),
      createdAt: 123,
    );
    final legacy =
        (await db
                .customSelect('SELECT * FROM ledger_reconciliation_effects')
                .getSingle())
            .data;
    final expected = (await repo.readEffect(runId))!;
    expect(await repo.stageNextReconciliationEffect(sessionId), isTrue);
    expect(await repo.publishStagedReconciliation(sessionId), isTrue);
    expect(
      (await db.select(db.ledgerReconciliationEffects).getSingle())
          .beforeKnowledgeJson,
      '[]',
    );
    return (legacy: legacy, effect: expected);
  }

  test('compacted effects export and restore as exact legacy rows', () async {
    const effectPath = 'tables/ledger_reconciliation_effects.jsonl';
    final (:legacy, effect: expected) = await seedPublishedEffect();

    final file = await BackupExporter(db, imageStorage).buildArchive(tempDir);
    final input = InputFileStream(file.path);
    final decoded = ZipDecoder().decodeStream(input);
    final partial = Archive();
    try {
      final manifestBytes = decoded.findFile('manifest.json')!.readBytes()!;
      final manifest = jsonDecode(utf8.decode(manifestBytes)) as Map;
      expect(manifest['schemaVersion'], 15);
      for (final table in compactTables) {
        expect(manifest['tables'], isNot(contains(table)));
        expect(decoded.findFile('tables/$table.jsonl'), isNull);
      }
      final entry = decoded.findFile(effectPath)!;
      final line = await readArchiveFileLines(entry).single;
      expect(jsonDecode(line), legacy);

      // Restore only effects, so chat deletion cannot clear compact state for us.
      partial.addFile(ArchiveFile.bytes('manifest.json', manifestBytes));
      partial.addFile(ArchiveFile.bytes(effectPath, utf8.encode('$line\n')));
      partial.addFile(
        ArchiveFile.bytes(
          'tables/${compactTables.first}.jsonl',
          utf8.encode(
            '{"session_id":"$sessionId","format_version":1,"is_published":1}\n',
          ),
        ),
      );
    } finally {
      await decoded.clear();
      await input.close();
    }
    final restore = File('${tempDir.path}/partial.glz');
    await restore.writeAsBytes(ZipEncoder().encode(partial));
    await FlutterBackupImporter(
      db,
      imageStorage,
    ).importFromZipFile(restore.path);
    for (final table in compactTables) {
      expect(await db.customSelect('SELECT * FROM $table').get(), isEmpty);
    }
    expect(
      await db.select(db.ledgerReconciliationEffects).getSingle(),
      expected,
    );
    expect(await LedgerReconciliationRunRepo(db).readEffect(runId), expected);
  });

  test('stored lorebook manifests export and restore as exact logical rows',
      () async {
    final durable = ExactLorebookManifest(
      entries: [
        for (var i = 0; i < 2; i++)
          ExactLorebookManifestEntry.fromMergedEntry(
            entry: LorebookEntry(
              id: 'entry-$i',
              lorebookId: 'book',
              content: 'Lore $i "quoted" — {{user}}',
              position: 'worldInfoBefore',
              order: i + 1,
            ),
            source: 'keyword',
            classification: 'worldInfoBefore',
            injectionIndex: i,
            renderedContent: 'Rendered $i',
          ),
      ],
      promptProvenance: const ExactLorebookPromptProvenance(
        characterId: 'character',
        presetSnapshotHash: 'preset-hash',
      ),
      providerMessagesHash: 'final-prompt-hash',
    );
    final evidence = [
      for (final entry in durable.entries) jsonEncode(entry.toJson()),
    ];
    await LorebookUseManifestRepo(db).insertGenerationManifest(
      identity: const LorebookUseGenerationIdentity(
        sessionId: sessionId,
        messageId: 'message',
        swipeId: 0,
        agentSwipeId: 0,
      ),
      manifest: LorebookUseManifestInput(
        manifestJson: durable.canonicalJson,
        manifestHash: durable.canonicalHash,
        manifestSchemaVersion: 1,
        finalPromptHash: durable.providerMessagesHash,
        presetSnapshotHash: durable.promptProvenance.presetSnapshotHash,
      ),
      createdAt: 10,
      entries: [
        for (var i = 0; i < durable.entries.length; i++)
          LorebookUseManifestEntryInput(
            lorebookId: 'book',
            entryId: 'entry-$i',
            entryOrder: i,
            evidenceJson: evidence[i],
          ),
      ],
    );
    expect(
      LorebookEntrySnapshotCodec.namesSnapshot(
        (await db.select(db.lorebookUseManifests).getSingle()).manifestJson,
      ),
      isTrue,
    );
    final expectedManifest = {
      ...(await db
              .customSelect('SELECT * FROM lorebook_use_manifests')
              .getSingle())
          .data,
      'manifest_json': durable.canonicalJson,
    };
    final expectedEntries = [
      for (final row in await db
          .customSelect('SELECT * FROM lorebook_use_manifest_entries')
          .get())
        {...row.data, 'evidence_json': evidence[row.data['entry_order'] as int]},
    ];

    final file = await BackupExporter(db, imageStorage).buildArchive(tempDir);
    final input = InputFileStream(file.path);
    final decoded = ZipDecoder().decodeStream(input);
    final partial = Archive();
    try {
      final manifestBytes = decoded.findFile('manifest.json')!.readBytes()!;
      partial.addFile(ArchiveFile.bytes('manifest.json', manifestBytes));
      for (final (table, expected) in [
        ('lorebook_use_manifests', [expectedManifest]),
        ('lorebook_use_manifest_entries', expectedEntries),
      ]) {
        final path = 'tables/$table.jsonl';
        final lines = await readArchiveFileLines(decoded.findFile(path)!).toList();
        expect(lines.map(jsonDecode), expected);
        partial.addFile(
          ArchiveFile.bytes(path, utf8.encode('${lines.join('\n')}\n')),
        );
      }
    } finally {
      await decoded.clear();
      await input.close();
    }

    // A database without any snapshot reads the restored rows as before.
    final target = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(target.close);
    final restore = File('${tempDir.path}/manifests.glz');
    await restore.writeAsBytes(ZipEncoder().encode(partial));
    await FlutterBackupImporter(target, imageStorage).importFromZipFile(
      restore.path,
    );
    final restored = await target.select(target.lorebookUseManifests).getSingle();
    expect(restored.manifestJson, durable.canonicalJson);
    expect(
      await LorebookManifestStorage(target).logicalManifestJson(restored),
      durable.canonicalJson,
    );
    expect(
      (await target.select(target.lorebookUseManifestEntries).get())
          .map((row) => row.evidenceJson),
      unorderedEquals(evidence),
    );
  });

  test('cancelling restore after chat replacement preserves compact Ledger',
      () async {
    final (:effect, legacy: _) = await seedPublishedEffect();
    final file = await BackupExporter(db, imageStorage).buildArchive(tempDir);
    final beforeChat = await db.select(db.chatSessions).getSingle();
    var sawChats = false;
    var cancelled = false;
    final token = ImportCancellationToken.wrap(
      isCancelled: () => cancelled,
      check: () {
        if (cancelled) throw const ImportCancelledException();
      },
    );
    await expectLater(
      FlutterBackupImporter(db, imageStorage, token).importFromZipFile(
        file.path,
        onProgress: (stage) {
          if (stage == 'Importing chat_sessions...') sawChats = true;
          if (stage == 'Importing ledger_reconciliation_effects...') {
            expect(sawChats, isTrue);
            cancelled = true;
          }
        },
      ),
      throwsA(isA<ImportCancelledException>()),
    );
    expect(cancelled, isTrue);
    expect(await db.select(db.chatSessions).getSingle(), beforeChat);
    expect(
      (await db.select(db.reconciliationStateStorageRows).getSingle())
          .isPublished,
      isTrue,
    );
    expect(await LedgerReconciliationRunRepo(db).readEffect(runId), effect);
  });

  test('neither backup format can import a publication ticket', () async {
    const ticketTable = 'reconciliation_publication_ticket';
    final importer = FlutterBackupImporter(db, imageStorage);
    await db.customStatement("INSERT INTO $ticketTable VALUES (1, 'local')");
    final archive = Archive()
      ..addFile(ArchiveFile.bytes(
        'manifest.json',
        utf8.encode('{"schemaVersion":15}'),
      ))
      ..addFile(ArchiveFile.bytes(
        'tables/$ticketTable.jsonl',
        utf8.encode('{"singleton":1,"token":"from-zip"}\n'),
      ));
    final file = File('${tempDir.path}/publication-ticket.glz');
    await file.writeAsBytes(ZipEncoder().encode(archive));
    Future<String> readTicket() async => (await db
            .customSelect('SELECT token FROM $ticketTable')
            .getSingle())
        .read<String>('token');
    await importer.importFromZipFile(file.path);
    expect(await readTicket(), 'local');
    await importer.importFromLegacyJson({
      'tables': {
        ticketTable: [
          {'singleton': 1, 'token': 'from-legacy'},
        ],
      },
    });
    expect(await readTicket(), 'local');
  });

  test(
    'buildArchive streams a large table without buffering it in memory',
    () async {
      await db
          .into(db.characters)
          .insert(CharactersCompanion.insert(charId: 'c1', name: 'Char 1'));

      // >8 MB crosses both stored ZIP export and importer spill thresholds.
      final hugeMessages = jsonEncode(
        List.generate(40000, (i) => {'role': 'user', 'content': 'x' * 200}),
      );
      await db
          .into(db.chatSessions)
          .insert(
            ChatSessionsCompanion.insert(
              sessionId: 's1',
              characterId: 'c1',
              sessionIndex: 0,
              messagesJson: hugeMessages,
            ),
          );
      await db
          .into(db.chatSessions)
          .insert(
            ChatSessionsCompanion.insert(
              sessionId: 's2',
              characterId: 'c1',
              sessionIndex: 1,
              messagesJson: '[]',
            ),
          );

      final archive = await BackupExporter(
        db,
        imageStorage,
      ).buildArchive(tempDir);
      expect(await archive.exists(), isTrue);
      addTearDown(() async {
        if (await archive.exists()) await archive.delete();
      });

      final decoded = ZipDecoder().decodeStream(InputFileStream(archive.path));
      try {
        final manifest = decoded.files
            .firstWhere((f) => f.name == 'manifest.json')
            .readBytes()!;
        expect(
          jsonDecode(utf8.decode(manifest))['schemaVersion'],
          BackupExporter.schemaVersion,
        );
        expect(
          jsonDecode(utf8.decode(manifest))[BackupSecrets.manifestFlag],
          false,
        );

        final chatEntry = decoded.files.firstWhere(
          (f) => f.name == 'tables/chat_sessions.jsonl',
        );
        expect(
          chatEntry.compression,
          CompressionType.none,
          reason: 'large table should be stored, not buffered/compressed',
        );

        final lines = await readArchiveFileLines(chatEntry).toList();
        expect(lines.length, 2);
        final rows = lines
            .map((l) => jsonDecode(l) as Map<String, dynamic>)
            .toList();
        final s1 = rows.firstWhere((r) => r['session_id'] == 's1');
        expect(s1['messages_json'], hugeMessages);
        final s2 = rows.firstWhere((r) => r['session_id'] == 's2');
        expect(s2['messages_json'], '[]');
      } finally {
        await decoded.clear();
      }
      await db.delete(db.chatSessions).go();
      await FlutterBackupImporter(
        db,
        imageStorage,
      ).importFromZipFile(archive.path);
      final restored = await db.select(db.chatSessions).get();
      expect(
        restored.singleWhere((r) => r.sessionId == 's1').messagesJson,
        hugeMessages,
      );
      expect(
        restored.singleWhere((r) => r.sessionId == 's2').messagesJson,
        '[]',
      );
    },
  );

  test(
    'default keyless export pages past 500 rows without losing table data',
    () async {
      await db.batch((batch) {
        for (var i = 0; i < 1201; i++) {
          batch.insert(
            db.apiConfigs,
            ApiConfigsCompanion.insert(configId: 'cfg-$i', name: 'Config $i'),
          );
        }
      });
      final file = await BackupExporter(db, imageStorage).buildArchive(tempDir);
      final archive = ZipDecoder().decodeStream(InputFileStream(file.path));
      try {
        final lines = await readArchiveFileLines(
          archive.findFile('tables/api_configs.jsonl')!,
        ).toList();
        expect(lines, hasLength(1201));
        expect(
          lines.map((l) => jsonDecode(l)['config_id']).toSet(),
          hasLength(1201),
        );
      } finally {
        await archive.clear();
      }
    },
  );

  test('worker preserves images and keyless preferences', () async {
    SharedPreferences.setMockInitialValues({
      'theme': 'synthetic-dark',
      'gz_sync_tokens': 'SYNTHETIC_SECRET',
    });
    await db
        .into(db.characters)
        .insert(CharactersCompanion.insert(charId: 'c1', name: 'Synthetic'));
    await db
        .into(db.personas)
        .insert(
          PersonasCompanion.insert(personaId: 'p1', name: 'Synthetic persona'),
        );
    for (final path in [
      'avatars/c1.png',
      'avatars/p1.webp',
      'avatars/unknown.png',
      'gallery/c1/art.webp',
    ]) {
      final image = File('${tempDir.path}/$path');
      await image.parent.create(recursive: true);
      await image.writeAsBytes([1, 2, 3, 255]);
    }
    final file = await BackupExporter(db, imageStorage).buildArchive(tempDir);
    final archive = ZipDecoder().decodeStream(InputFileStream(file.path));
    try {
      for (final name in [
        'avatars/characters/c1.png',
        'avatars/personas/p1.webp',
        'avatars/unknown.png',
        'gallery/c1/art.webp',
      ]) {
        expect(archive.findFile(name)!.readBytes(), [1, 2, 3, 255]);
      }
      final prefs =
          jsonDecode(
                utf8.decode(archive.findFile('preferences.json')!.readBytes()!),
              )
              as Map;
      expect(prefs['theme'], 'synthetic-dark');
      expect(prefs.containsKey('gz_sync_tokens'), isFalse);
      expect(
        await db.select(db.characters).get(),
        hasLength(1),
        reason: 'closing the borrowed worker must not close the app DB',
      );
    } finally {
      await archive.clear();
    }
  });

  test('worker removes only interrupted backup cache artifacts', () async {
    final staleArchive = File(
      '${tempDir.path}/Astoria_backup_2000-01-01_00-00-00.glz',
    );
    final unrelated = File('${tempDir.path}/keep-me.glz');
    final staleStaging = Directory(
      '${tempDir.path}/glaze_backup_staging_interrupted',
    );
    await staleArchive.writeAsString('partial');
    await unrelated.writeAsString('unrelated');
    await staleStaging.create();
    await File('${staleStaging.path}/partial.jsonl').writeAsString('partial');

    final archive = await BackupExporter(
      db,
      imageStorage,
    ).buildArchive(tempDir);

    expect(await archive.exists(), isTrue);
    expect(await staleArchive.exists(), isFalse);
    expect(await staleStaging.exists(), isFalse);
    expect(await unrelated.readAsString(), 'unrelated');
    expect(
      await tempDir
          .list()
          .where(
            (entity) =>
                entity is Directory &&
                entity.path.contains('glaze_backup_staging_'),
          )
          .toList(),
      isEmpty,
    );
  });
}
