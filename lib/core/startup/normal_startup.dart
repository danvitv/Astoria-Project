import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show Colors;
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../app_runtime.dart';
import '../debug/perf_debug.dart';
import '../platform/desktop_window.dart';
import '../services/astoria_data_migration.dart';
import '../services/dev_mode_flag_migration.dart';
import '../services/preset_seeder.dart';
import '../utils/platform_paths.dart';
import 'database_startup.dart';
import 'windows_startup_migrations.dart';

/// Prepares the normal app after [ProcessDatabaseStartup] admits bootstrap.
Future<void> bootstrapNormal(ProcessDatabaseStartup process) async {
  AppRuntime.markStarted();
  PerfDebug.installFrameLoggerIfEnabled();
  try {
    if (Platform.isWindows) {
      await migrateWindowsStartupStorage(process);
    } else if (Platform.isAndroid || Platform.isIOS) {
      final dataRoot = await getAppDataDir();
      await migrateAstoriaData(
        dataRoot: dataRoot,
        legacyDataRoot: p.join(p.dirname(dataRoot), 'Glaze'),
      );
    } else {
      await migrateAstoriaData();
    }
  } catch (error, stackTrace) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: Platform.isWindows
            ? StateError('Windows startup storage migration failed')
            : error,
        stack: stackTrace,
        library: 'startup',
        context: ErrorDescription('Astoria data migration failed'),
      ),
    );
    rethrow;
  }
  // After the Windows migration: that one rewrites the preferences file on
  // disk, so it has to land before SharedPreferences is first opened here.
  try {
    await resetLegacyDevModeFlag();
  } catch (error, stackTrace) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stackTrace,
        library: 'startup',
        context: ErrorDescription('dev mode flag reset failed'),
      ),
    );
  }
  // Choose the bundled first-run preset before providers read the active id.
  try {
    await applyFirstRunPresetChoice();
  } catch (error, stackTrace) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stackTrace,
        library: 'startup',
        context: ErrorDescription('first-run preset choice failed'),
      ),
    );
  }
  await EasyLocalization.ensureInitialized();
  try {
    await initDesktopWindow();
  } catch (error, stackTrace) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stackTrace,
        library: 'startup',
        context: ErrorDescription('desktop window setup failed'),
      ),
    );
  }
  try {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  } catch (error, stackTrace) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stackTrace,
        library: 'startup',
        context: ErrorDescription('orientation lock failed'),
      ),
    );
  }
  // Draw the app's own background behind the system status/navigation bars and
  // keep those bars transparent. Without this the OS paints the navigation bar
  // with the Android *window* background, which follows the system light/dark
  // setting (see android/.../values*/styles.xml). On a device whose OS is in
  // light mode while the app is forced dark (e.g. MIUI/HyperOS on Poco), that
  // left a light strip behind the navigation bar; some OEMs additionally force
  // a contrast scrim there. `edgeToEdge` + transparent bars + contrast disabled
  // lets [GlazeBackground] paint edge-to-edge instead. The floating nav bar and
  // other bottom UI already offset themselves by MediaQuery.padding.bottom.
  try {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemNavigationBarContrastEnforced: false,
        systemStatusBarContrastEnforced: false,
      ),
    );
  } catch (error, stackTrace) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: error,
        stack: stackTrace,
        library: 'startup',
        context: ErrorDescription('system UI overlay setup failed'),
      ),
    );
  }
}
