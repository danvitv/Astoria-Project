import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import 'app.dart';
import 'core/db/repositories/database_restore_repo.dart';
import 'core/navigation/router.dart' show rootNavigatorKey;
import 'core/platform/desktop_window.dart';
import 'core/startup/database_startup.dart';
import 'core/startup/normal_startup.dart';
import 'features/database_recovery/database_recovery_controller.dart';
import 'features/database_recovery/database_recovery_entry_notice.dart';
import 'features/database_recovery/database_recovery_screen.dart';

final appRestartKey = GlobalKey();

// Deliberately retained until OS termination. No Dart/widget lifecycle closes
// this guard or pretends that all application writers have drained.
ProcessDatabaseStartup? _processDatabaseStartup;
AndroidRecoveryEntryNotice? _recoveryEntryNotice;

Future<void> main(List<String> args) async {
  final selection = Platform.isAndroid
      ? parseAndroidDatabaseStartupArguments(args)
      : parseDatabaseStartupArguments(args);
  await _startProcess(selection);
}

/// Android launcher recovery Activity uses a dedicated cold-process entrypoint.
/// No intent file/approval/route arguments or persisted selector are accepted.
@pragma('vm:entry-point')
Future<void> databaseRecoveryMain() => _startProcess(
  Platform.isAndroid
      ? DatabaseStartupSelection.recovery
      : DatabaseStartupSelection.rejected,
);

Future<void> _startProcess(DatabaseStartupSelection selection) async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    _recoveryEntryNotice ??= AndroidRecoveryEntryNotice(
      isNormalCurrent: () =>
          _processDatabaseStartup?.storageBootstrapAdmitted == true,
      context: () => rootNavigatorKey.currentContext,
    )..install();
  }
  ProcessDatabaseStartup process;
  if (Platform.isWindows) {
    try {
      process = ProcessDatabaseStartup.acquireWindows(Platform.environment);
      _processDatabaseStartup = process;
    } catch (error) {
      await _showRecovery(
        block: error is DatabaseRestoreException
            ? error.code
            : DatabaseRestoreCode.unsupported,
      );
      return; // Fail closed: no migrations, prefs, key or ordinary providers.
    }
  } else if (Platform.isAndroid) {
    try {
      process = await ProcessDatabaseStartup.acquireAndroid();
      _processDatabaseStartup = process;
    } catch (error) {
      await _showRecovery(
        block: error is DatabaseRestoreException
            ? error.code
            : DatabaseRestoreCode.unsupported,
      );
      return;
    }
  } else {
    process = ProcessDatabaseStartup.otherPlatforms();
    _processDatabaseStartup = process;
  }
  if (selection == DatabaseStartupSelection.rejected ||
      (selection == DatabaseStartupSelection.recovery &&
          !Platform.isWindows &&
          !Platform.isAndroid) ||
      process.normalOpeningBlocked) {
    await _showRecovery(
      process: process,
      block: process.normalOpeningBlocked
          ? process.normalOpeningBlockReason
          : DatabaseRestoreCode.unsupported,
    );
    return;
  }
  if (selection == DatabaseStartupSelection.recovery) {
    await _showRecovery(process: process);
    return;
  }
  try {
    await process.openNormal(() => bootstrapNormal(process));
    _publishNormal(process);
  } catch (_) {
    if (!Platform.isWindows && !Platform.isAndroid) rethrow;
    await _showRecovery(
      process: process,
      block: DatabaseRestoreCode.recoveryRequired,
    );
  }
}

Future<void> _showRecovery({
  ProcessDatabaseStartup? process,
  DatabaseRestoreCode? block,
}) async {
  var recoveryAvailable = false;
  if (block == null && process != null) {
    try {
      recoveryAvailable = process.recoveryTargetAvailable;
    } catch (_) {
      block = DatabaseRestoreCode.unsupported;
    }
  }
  try {
    await initDesktopWindow(persistGeometry: false);
  } catch (_) {
    // Fixed blocked surface, never fall back to preference-backed startup.
  }
  runApp(
    DatabaseRecoveryApp(
      targetPath: process?.target?.path,
      controller: DatabaseRecoveryController(
        process: process,
        initialBlock: block,
        recoveryAvailable: recoveryAvailable,
        bootstrap: () => bootstrapNormal(process!),
        publishNormal: _publishNormal,
      ),
    ),
  );
}

void _publishNormal(ProcessDatabaseStartup process) {
  // Keep process storage through all keyed normal scopes and recovery disposal.
  _processDatabaseStartup = process;
  runApp(
    EasyLocalization(
      supportedLocales: const [Locale('en'), Locale('ru')],
      path: 'assets/translations',
      fallbackLocale: const Locale('en'),
      child: _RestartableApp(process: _processDatabaseStartup!),
    ),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final notice = _recoveryEntryNotice;
    if (notice != null) {
      // The original notice owns its route future; this is not a storage action.
      final original = notice.presentPending();
      unawaited(
        original.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
    }
  });
}

class _RestartableApp extends StatefulWidget {
  const _RestartableApp({required this.process});
  final ProcessDatabaseStartup process;

  @override
  State<_RestartableApp> createState() => _RestartableAppState();
}

class _RestartableAppState extends State<_RestartableApp> {
  Key _key = UniqueKey();

  void restart() => setState(() => _key = UniqueKey());

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: _key,
      child: ProcessDatabaseScope(
        process: widget.process,
        child: GlazeApp(restart: restart),
      ),
    );
  }
}
