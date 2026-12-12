import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import '../../db/app_db.dart';
import '../../credentials/image_custom_legacy_source.dart';
import '../../db/repositories/backup_export_repo.dart';
import '../../db/repositories/lorebook_manifest_storage.dart';
import '../../db/repositories/ledger_reconciliation_run_repo.dart';
import '../../db/repositories/portable_backup_restore_repo.dart';
import 'backup_gallery_paths.dart';
import 'backup_secrets.dart';
import 'backup_xai_image_credentials.dart';

/// Runs entirely in a backup isolate. No platform channels or UI state.
final class BackupArchiveWriter {
  static const structuredMemorySchemaVersion = 16;
  static const replacementHistorySchemaVersion = 17;

  BackupArchiveWriter(this._repo, this._reconciliation, AppDatabase db)
    : _manifests = LorebookManifestStorage(db);

  final BackupExportRepo _repo;
  final LedgerReconciliationRunRepo _reconciliation;
  final LorebookManifestStorage _manifests;
  static const _compressInMemoryBytes = 4 * 1024 * 1024;

  Future<String> build({
    required String directory,
    required String imageDirectory,
    required List<String> tableNames,
    required int schemaVersion,
    required bool includeApiKeys,
    required Map<String, dynamic> preferences,
  }) async {
    final scrubXai = BackupXaiImageCredentials.exportScrubber(
      preferences[BackupXaiImageCredentials.settingsKey],
      preferences[ImageCustomLegacySource.standaloneKey],
    );
    await _removeInterruptedArtifacts(Directory(directory));
    final now = DateTime.now();
    final filename =
        'Astoria_backup_${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}_'
        '${now.hour.toString().padLeft(2, '0')}-${now.minute.toString().padLeft(2, '0')}-${now.second.toString().padLeft(2, '0')}.glz';
    final output = File(p.join(directory, filename));
    final staging = await Directory(
      directory,
    ).createTemp('glaze_backup_staging_');
    final encoder = ZipFileEncoder();
    try {
      encoder.create(output.path);
      var archiveSchemaVersion = schemaVersion;
      final writtenTables = <String>[];
      final (
        characterAvatars,
        personaAvatars,
      ) = await _repo.readSnapshot(() async {
        for (final table in tableNames) {
          final staged = File(p.join(staging.path, '$table.jsonl'));
          final hasStructuredMemory = await _writeTable(
            table,
            staged,
            imageDirectory: imageDirectory,
            includeApiKeys: includeApiKeys,
            scrubXai: scrubXai,
          );
          if (hasStructuredMemory &&
              archiveSchemaVersion < structuredMemorySchemaVersion) {
            archiveSchemaVersion = structuredMemorySchemaVersion;
          }
          if (table == PortableBackupRestoreRepo.memoryEventReplacementTable) {
            if (await staged.length() == 0) continue;
            archiveSchemaVersion = replacementHistorySchemaVersion;
          }
          writtenTables.add(table);
        }
        return (
          await _repo.avatarIds('characters', 'char_id'),
          await _repo.avatarIds('personas', 'persona_id'),
        );
      });
      // Compression and asset I/O need no live database connection.
      for (final table in writtenTables) {
        final staged = File(p.join(staging.path, '$table.jsonl'));
        await _addTable(encoder, staged, 'tables/$table.jsonl');
      }
      _addJson(encoder, 'manifest.json', {
        '_isGlazeBackup': true,
        '_glazeVersion': archiveSchemaVersion,
        '_source': 'flutter',
        'schemaVersion': archiveSchemaVersion,
        'exportedAt': now.toIso8601String(),
        'tables': writtenTables,
        BackupSecrets.manifestFlag: includeApiKeys,
      });
      final portablePreferences = includeApiKeys
          ? {
              for (final entry in preferences.entries)
                if (entry.key != ImageCustomLegacySource.standaloneKey &&
                    entry.key != ImageCustomLegacySource.suppressionKey)
                  entry.key: BackupSecrets.stripProtectedImageCredentials(
                    entry.key,
                    entry.value,
                  ),
            }
          : BackupSecrets.stripPrefs(preferences);
      _addJson(encoder, 'preferences.json', scrubXai(portablePreferences)!);
      await _addImages(
        encoder,
        imageDirectory,
        characterAvatars,
        personaAvatars,
        (name) => scrubXai(name) == name,
      );
      await encoder.close();
      return output.path;
    } catch (_) {
      try {
        await encoder.close();
      } catch (_) {}
      if (await output.exists()) await output.delete();
      rethrow;
    } finally {
      try {
        await staging.delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<void> _removeInterruptedArtifacts(Directory directory) async {
    if (!await directory.exists()) return;
    await for (final entity in directory.list(followLinks: false)) {
      final name = p.basename(entity.path);
      final owned =
          entity is Directory && name.startsWith('glaze_backup_staging_') ||
          entity is File &&
              RegExp(
                r'^Astoria_backup_\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}\.glz$',
              ).hasMatch(name);
      if (!owned) continue;
      try {
        await entity.delete(recursive: entity is Directory);
      } catch (_) {}
    }
  }

  void _addJson(ZipFileEncoder encoder, String name, Object data) => encoder
      .addArchiveFile(ArchiveFile.bytes(name, utf8.encode(jsonEncode(data))));

  Future<bool> _writeTable(
    String table,
    File output, {
    required bool includeApiKeys,
    required String imageDirectory,
    required Object? Function(Object?) scrubXai,
  }) async {
    final file = output.openSync(mode: FileMode.write);
    var hasStructuredMemory = false;
    try {
      final sink = _BackupFileSink(file);
      await for (final rows in _repo.pages(table)) {
        for (final row in rows) {
          if (table == 'memory_event_rows' && row['semantics_json'] != null) {
            hasStructuredMemory = true;
          }
          // The backup carries logical rows: a reader of an older app, or of
          // a database without the snapshots, must not depend on this one.
          final wireRow = switch (table) {
            'ledger_reconciliation_effects' => await _readReconciliationEffect(
              row['run_id'] as String,
            ),
            'lorebook_use_manifests' || 'lorebook_use_manifest_entries' =>
              await _manifests.logicalRawRow(table, row),
            'characters' => Map<String, dynamic>.of(row),
            _ => row,
          };
          if (table == 'characters') {
            makeBackupGalleryPathsPortable(wireRow, baseDir: imageDirectory);
          }
          final data = includeApiKeys
              ? wireRow
              : BackupSecrets.stripRow(table, wireRow);
          // Chunked UTF-8 writes avoid a second row-sized JSON string/byte
          // array and an unbounded IOSink queue for a single huge chat.
          final json = JsonUtf8Encoder().startChunkedConversion(sink);
          json.add(scrubXai(data));
          json.close();
          file.writeByteSync(0x0A);
        }
      }
    } finally {
      file.closeSync();
    }
    return hasStructuredMemory;
  }

  Future<Map<String, dynamic>> _readReconciliationEffect(String runId) async {
    // Physical effect rows may only carry metadata once compacted state is
    // published. Reconstruct one at a time to keep the legacy wire shape and
    // avoid buffering a page of expanded snapshots.
    final effect = await _reconciliation.readEffect(runId);
    if (effect == null) {
      throw StateError('Reconciliation effect disappeared during backup');
    }
    return {
      'run_id': effect.runId,
      'session_id': effect.sessionId,
      'before_ledger_json': effect.beforeLedgerJson,
      'after_ledger_json': effect.afterLedgerJson,
      'before_knowledge_json': effect.beforeKnowledgeJson,
      'after_knowledge_json': effect.afterKnowledgeJson,
      'actual_effects_json': effect.actualEffectsJson,
      'before_state_hash': effect.beforeStateHash,
      'after_state_hash': effect.afterStateHash,
      'effects_hash': effect.effectsHash,
      'created_at': effect.createdAt,
    };
  }

  Future<void> _addTable(ZipFileEncoder encoder, File file, String name) async {
    if (await file.length() <= _compressInMemoryBytes) {
      encoder.addArchiveFile(ArchiveFile.bytes(name, await file.readAsBytes()));
      return;
    }
    final entry = ArchiveFile.stream(name, InputFileStream(file.path));
    entry.compression = CompressionType.none;
    entry.lastModTime =
        (await file.lastModified()).millisecondsSinceEpoch ~/ 1000;
    entry.mode = (await file.stat()).mode;
    encoder.addArchiveFile(entry);
  }

  Future<void> _addImages(
    ZipFileEncoder encoder,
    String directory,
    Set<String> characters,
    Set<String> personas,
    bool Function(String) isPublicName,
  ) async {
    final avatars = Directory(p.join(directory, 'avatars'));
    if (await avatars.exists()) {
      await for (final entity in avatars.list(followLinks: false)) {
        if (entity is! File) continue;
        final id = p.basenameWithoutExtension(entity.path);
        final subfolder = characters.contains(id)
            ? 'characters/'
            : personas.contains(id)
            ? 'personas/'
            : '';
        final name = 'avatars/$subfolder${p.basename(entity.path)}';
        if (isPublicName(name)) await encoder.addFile(entity, name);
      }
    }
    final gallery = Directory(p.join(directory, 'gallery'));
    // A folder may outlive its original card while a rewrite still links to it.
    if (await gallery.exists()) {
      await for (final charDir in gallery.list(followLinks: false)) {
        if (charDir is! Directory) continue;
        await for (final image in charDir.list(followLinks: false)) {
          if (image is File) {
            final name =
                'gallery/${p.basename(charDir.path)}/${p.basename(image.path)}';
            if (isPublicName(name)) await encoder.addFile(image, name);
          }
        }
      }
    }
  }
}

/// The JSON converter closes its per-row sink, not the shared table file.
final class _BackupFileSink implements Sink<List<int>> {
  _BackupFileSink(this.file);
  final RandomAccessFile file;

  @override
  void add(List<int> bytes) => file.writeFromSync(bytes);

  @override
  void close() {}
}
