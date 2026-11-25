import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/constants/build_channel.dart';
import 'core/credentials/cloud_oauth_credential_owner.dart';
import 'core/credentials/cloud_oauth_record.dart';
import 'core/state/credential_vault_provider.dart';
import 'core/state/shared_prefs_provider.dart';
import 'features/cloud_sync/cloud_adapter.dart';
import 'features/cloud_sync/services/dropbox/dropbox_adapter.dart';
import 'features/cloud_sync/services/dropbox/dropbox_auth.dart';
import 'features/cloud_sync/sync_config.dart';

/// Standalone diagnostic: never starts the main app, SQLite or SyncService.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (!Platform.isWindows || buildChannel != 'dev') {
    stdout.writeln('DROPBOX_INVENTORY: Windows dev only');
    return;
  }
  const outputDirectory = String.fromEnvironment('ASTORIA_INVENTORY_DIR');
  if (outputDirectory.isEmpty) {
    stdout.writeln('DROPBOX_INVENTORY_ERROR set ASTORIA_INVENTORY_DIR');
    return;
  }
  final providers = ProviderContainer();
  DropboxAuth? auth;
  try {
    await SyncConfig.load();
    final dropbox = auth = DropboxAuth(
      credentials: CloudOAuthCredentialOwner(
        vault: providers.read(credentialVaultProvider),
        redaction: providers.read(secretRedactionCoordinatorProvider),
        originalPreferences: providers.read(sharedPreferencesProvider.future),
        provider: CloudOAuthProvider.dropbox,
      ),
    );
    final adapter = DropboxAdapter(dropbox);
    List<CloudFileInfo> entries;
    try {
      entries = await adapter.listLedgerInventory();
    } on CloudFileNotFoundException {
      entries = const [];
    }
    final files = entries.where((entry) => !entry.isFolder).toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final bytes = files.fold<int>(
      0,
      (sum, file) => sum + (file.sizeBytes ?? 0),
    );
    final reportDir = await Directory(
      outputDirectory,
    ).createTemp('dropbox-ledger-');
    final report = File(
      '${reportDir.path}${Platform.pathSeparator}inventory.json',
    );
    await report.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'scope': 'dev/reconciliation_state',
        'fileCount': files.length,
        'knownBytes': bytes,
        'filesWithoutSize': files
            .where((file) => file.sizeBytes == null)
            .length,
        'files': [
          for (final file in files)
            {'path': file.path, 'bytes': file.sizeBytes},
        ],
      }),
    );
    stdout.writeln(
      'DROPBOX_INVENTORY files=${files.length} bytes=$bytes report=${report.path}',
    );
  } catch (error) {
    // Exception messages can contain request details; never emit them.
    stdout.writeln('DROPBOX_INVENTORY_ERROR ${error.runtimeType}');
  } finally {
    auth?.dispose();
    providers.dispose();
  }
}
