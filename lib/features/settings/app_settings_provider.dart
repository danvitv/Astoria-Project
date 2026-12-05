import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'dart:async';

import '../../core/platform/haptics.dart';
import '../../core/platform/system_settings.dart';
import '../../core/state/shared_prefs_provider.dart';

part 'app_settings_preferences.dart';
part 'app_settings_provider.freezed.dart';

const supportedAppLanguages = {'en', 'ru'};

/// Where a JanitorAI card, its hidden definition or its lorebooks are read
/// from.
///
/// * [local] — Glaze's own offscreen WebView session on janitorai.com
///   (`JanitorWebViewProxy`). Reads what the logged-in account can see and, for
///   the closed card/lorebook, captures the assembled prompt.
/// * [datacat] — datacat.run's scraped copy. No Janitor.AI account needed, but
///   it only carries what DataCat has already extracted, and its lorebooks come
///   from the character's *public* scripts only (private books are metadata
///   stubs there — see `extractCharacterBookFromScripts` in the
///   SillyTavern-CharacterLibrary reference).
enum ExtractionSource {
  local,
  datacat;

  static ExtractionSource? parse(Object? value) {
    if (value is ExtractionSource) return value;
    if (value is! String) return null;
    final normalized = value.trim().toLowerCase();
    for (final s in ExtractionSource.values) {
      if (s.name == normalized) return s;
    }
    return null;
  }
}

/// What drives the reduced-motion, reduced-blur "Battery Saver UI".
///
/// [system] follows the OS power-save mode, which is the default: a phone that
/// has decided to save power should not be asked to paint blurs and rolling
/// digits. It resolves to off wherever the platform cannot answer — Windows,
/// Linux and macOS have no signal to follow, so nothing is being followed.
/// [on] and [off] pin it regardless of what the OS is doing.
enum BatterySaverMode {
  system,
  on,
  off;

  static BatterySaverMode? parse(Object? value) {
    if (value is BatterySaverMode) return value;
    if (value is! String) return null;
    final normalized = value.trim().toLowerCase();
    for (final m in BatterySaverMode.values) {
      if (m.name == normalized) return m;
    }
    return null;
  }
}

final appSettingsProvider =
    AsyncNotifierProvider<AppSettingsNotifier, AppSettings>(
      AppSettingsNotifier.new,
    );

@freezed
abstract class AppSettings with _$AppSettings {
  const factory AppSettings({
    @Default(true) bool enterToSend,
    @Default(false) bool hideMessageId,
    @Default(false) bool hideGenerationTime,
    @Default(false) bool hideTokenCount,
    @Default(false) bool groupDialogs,

    /// The resolved answer the whole app reads: whether the reduced UI is on
    /// right now. Derived from [batterySaverMode] — under [BatterySaverMode
    /// .system] it tracks the OS, so it changes without anyone touching a
    /// setting. Persisted as the last known value so a cold start paints the
    /// right thing before the platform has answered.
    @Default(false) bool batterySaver,

    /// What the reader actually chose. [batterySaver] is what that choice
    /// currently works out to.
    @Default(BatterySaverMode.system) BatterySaverMode batterySaverMode,
    @Default(false) bool hideTooltips,
    @Default(false) bool disableSwipeRegeneration,
    @Default(false) bool allowMessageScripts,

    /// Whether deleting one or more chat messages asks for confirmation first.
    /// On by default: a delete also rolls back Studio trackers, MemoryBook
    /// entries and other data derived from the deleted point onward, so the
    /// user confirms before it happens. Off restores the old immediate delete.
    @Default(true) bool confirmMessageDelete,
    @Default('en') String language,
    @Default(false) bool virtualKeyboardSend,
    @Default(true) bool showOurPicks,

    /// Widest the chat column is allowed to get, in logical pixels. 0 means
    /// "fill the column". Only ever binds on desktop — phones are narrower than
    /// the default — and is dragged directly by the chat column's edge grips.
    @Default(900) double chatMaxWidth,

    /// Desktop (>=768px) three-column layout is the default on wide windows,
    /// matching the legacy Vue app. This switch forces the phone layout back
    /// on for users who prefer it.
    @Default(false) bool forceMobileLayout,
    @Default(false) bool addBlockAtTop,
    @Default(true) bool openCardAfterImport,
    @Default(true) bool hapticFeedback,
    @Default(true) bool messageVibration,

    /// Where a JanitorAI **closed lorebook** is recovered from. [local] runs the
    /// capture + LLM rebuild through the logged-in session; [datacat] takes
    /// whatever book DataCat's copy of the card carries (public scripts only).
    @Default(ExtractionSource.datacat) ExtractionSource janitorLorebookSource,

    /// Where the catalog sheet reads a JanitorAI **character card** from.
    /// [local] goes through the WebView proxy — which is the only way to see a
    /// card the creator restricted to logged-in visitors — and falls back to
    /// [datacat] when the card is hidden from us and no account is signed in.
    @Default(ExtractionSource.local) ExtractionSource janitorCardSource,

    /// Where a JanitorAI **closed character definition** is recovered from.
    /// [local] captures the assembled prompt through the signed-in session;
    /// [datacat] reads DataCat's scraped copy instead.
    @Default(ExtractionSource.datacat) ExtractionSource janitorCharacterSource,

    /// User-edited system prompt for the closed-lorebook build (the JanitorAI
    /// extraction flow). Empty means the built-in default
    /// (`kLorebookSystemPrompt`) is used — that is also what clearing the field
    /// in the extraction settings does.
    @Default('') String lorebookBuildPrompt,

    /// Same, for the scripted ("advanced" / Nine API) lorebook path, which asks
    /// the model to recover entries from JavaScript source instead of splitting
    /// concatenated bodies. Empty → `kLorebookSystemPromptJs`.
    @Default('') String lorebookBuildPromptJs,

    /// When on, the shuffle button opens a random character straight in the
    /// detail sheet (the classic behaviour) instead of the randomizing
    /// (Holocard) discovery overlay. Off by default.
    @Default(false) bool useStandardRandomizer,

    /// Hides the context coverage card that floats under the chat header (the
    /// memory + lorebook panel). Stored as "hide" like the other chat-surface
    /// switches, so an absent preference keeps the card on.
    @Default(false) bool hideContextCard,
  }) = _AppSettings;
}

class AppSettingsNotifier extends AsyncNotifier<AppSettings> {
  AppSettingsNotifier({
    this._readPreferences,
    Future<bool> Function()? readPowerSaveMode,
  }) : _readPowerSaveMode = readPowerSaveMode ?? SystemSettings.isPowerSaveMode;

  final Future<SharedPreferences> Function()? _readPreferences;
  final Future<bool> Function() _readPowerSaveMode;
  StreamSubscription<bool>? _powerSaveSub;
  Future<void> _writes = Future.value();
  int _batteryModeIntent = 0;

  Future<SharedPreferences> _preferences() =>
      _readPreferences?.call() ?? ref.read(sharedPreferencesProvider.future);

  // Ordinary saves, OS events and guarded patches share one persistence owner.
  // A failed write must not poison the next operation's admission.
  Future<T> _serialize<T>(Future<T> Function() operation) {
    final result = _writes.then((_) => operation());
    _writes = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  @override
  Future<AppSettings> build() async {
    final prefs = await _preferences();
    var settings = AppSettingsPreferences.read(prefs);
    // Cache the toggles so the central [Haptics] gate can decide synchronously
    // in tap handlers and on message completion.
    Haptics.configure(enabled: settings.hapticFeedback);
    Haptics.configureMessageVibration(enabled: settings.messageVibration);

    // Under `system` the persisted flag is only the last known answer; ask the
    // OS for the current one before anything paints from it.
    if (settings.batterySaverMode == BatterySaverMode.system) {
      settings = settings.copyWith(batterySaver: await _readPowerSaveMode());
    }
    _listenForPowerSaveChanges();
    return settings;
  }

  /// Follows the OS while `system` is selected. The subscription is kept open
  /// under the other two modes as well — they are a user's answer, not a
  /// platform one, and switching back to `system` must not need a restart to
  /// start hearing again.
  void _listenForPowerSaveChanges() {
    _powerSaveSub?.cancel();
    _powerSaveSub = SystemSettings.powerSaveModeChanges().listen(
      _onPowerSaveChanged,
    );
    ref.onDispose(() {
      _powerSaveSub?.cancel();
      _powerSaveSub = null;
    });
  }

  Future<void> _onPowerSaveChanged(bool powerSaving) async {
    await _serialize(() async {
      final prefs = await _preferences();
      if (!ref.mounted) return;
      if (state.isLoading || state.hasError) return;
      final current = state.value;
      if (current == null ||
          current.batterySaverMode != BatterySaverMode.system ||
          current.batterySaver == powerSaving) {
        return;
      }
      await _saveFields(prefs, {'batterySaver': powerSaving});
    });
  }

  /// Sets what drives Battery Saver UI and resolves it in the same write, so
  /// the screen never shows a mode and an effect that disagree.
  Future<void> setBatterySaverMode(BatterySaverMode mode) async {
    final intent = ++_batteryModeIntent;
    final resolved = switch (mode) {
      BatterySaverMode.on => true,
      BatterySaverMode.off => false,
      BatterySaverMode.system => await _readPowerSaveMode(),
    };
    if (!ref.mounted || intent != _batteryModeIntent) return;
    await _serialize(() async {
      final prefs = await _preferences();
      if (!ref.mounted || intent != _batteryModeIntent) return;
      await future;
      if (!ref.mounted || intent != _batteryModeIntent) return;
      await _saveFields(prefs, {
        'batterySaverMode': mode.name,
        'batterySaver': resolved,
      });
    });
  }

  Future<void> save(AppSettings settings) {
    // Capture intent before waiting, not a whole snapshot to replay later.
    final before = AppSettingsPreferences.encode(
      state.value ?? const AppSettings(),
    );
    final fields = AppSettingsPreferences.encode(settings)
      ..removeWhere((key, value) => before[key] == value);
    if (fields.containsKey('batterySaverMode')) ++_batteryModeIntent;
    return _serialize(() async {
      final prefs = await _preferences();
      if (!ref.mounted) return;
      await future;
      if (!ref.mounted) return;
      await _saveFields(prefs, fields);
    });
  }

  /// Finite UI-only CAS. Readiness and OS resolution precede admission; only
  /// selected fields (and the mode's resolved flag) are compared and written.
  Future<AppSettingsPatchResult> patchUiPreferences({
    required AppSettings expected,
    required Map<String, Object?> values,
    required bool Function() isCurrent,
  }) async {
    final fields = _uiFields(values);
    if (fields == null) {
      return const AppSettingsPatchResult(AppSettingsPatchCode.unavailable);
    }
    if (!_current(isCurrent)) {
      return const AppSettingsPatchResult(AppSettingsPatchCode.stale);
    }
    late SharedPreferences prefs;
    try {
      prefs = await _preferences();
      if (!_current(isCurrent)) {
        return const AppSettingsPatchResult(AppSettingsPatchCode.stale);
      }
      if (fields.containsKey('batterySaverMode')) {
        final mode = BatterySaverMode.values.byName(
          fields['batterySaverMode'] as String,
        );
        fields['batterySaver'] = switch (mode) {
          BatterySaverMode.on => true,
          BatterySaverMode.off => false,
          BatterySaverMode.system => await _readPowerSaveMode(),
        };
        if (!_current(isCurrent)) {
          return const AppSettingsPatchResult(AppSettingsPatchCode.stale);
        }
      }
    } catch (_) {
      return AppSettingsPatchResult(
        _current(isCurrent)
            ? AppSettingsPatchCode.unavailable
            : AppSettingsPatchCode.stale,
      );
    }
    return _serialize(() async {
      if (!_current(isCurrent)) {
        return const AppSettingsPatchResult(AppSettingsPatchCode.stale);
      }
      final current = state;
      if (current.isLoading || current.hasError || current.value == null) {
        return const AppSettingsPatchResult(AppSettingsPatchCode.unavailable);
      }
      final actual = AppSettingsPreferences.encode(current.requireValue);
      final observed = AppSettingsPreferences.encode(expected);
      if (fields.keys.any((key) => actual[key] != observed[key])) {
        return AppSettingsPatchResult(
          AppSettingsPatchCode.conflict,
          settings: current.requireValue,
        );
      }
      final changed = Map<String, dynamic>.from(fields)
        ..removeWhere((key, value) => actual[key] == value);
      if (changed.isEmpty) {
        return AppSettingsPatchResult(
          AppSettingsPatchCode.noChange,
          settings: current.requireValue,
        );
      }
      if (!_current(isCurrent)) {
        return const AppSettingsPatchResult(AppSettingsPatchCode.stale);
      }
      // No await between this admission and the first native setter. Once
      // admitted, settle global facts even if the requesting UI/run goes away.
      if (fields.containsKey('batterySaverMode')) ++_batteryModeIntent;
      return _persistFields(prefs, changed);
    });
  }

  bool _current(bool Function() isCurrent) {
    try {
      return ref.mounted && isCurrent();
    } catch (_) {
      return false;
    }
  }

  Future<void> _saveFields(
    SharedPreferences prefs,
    Map<String, dynamic> fields,
  ) async {
    final result = await _persistFields(prefs, fields);
    if (result.code == AppSettingsPatchCode.storageUncertain) {
      throw StateError('Settings persistence was not acknowledged.');
    }
  }

  Future<AppSettingsPatchResult> _persistFields(
    SharedPreferences prefs,
    Map<String, dynamic> fields,
  ) async {
    final base = state.value;
    if (fields.isEmpty) {
      return AppSettingsPatchResult(
        AppSettingsPatchCode.noChange,
        settings: base,
      );
    }
    final attempted = <String>{};
    var uncertain = false;
    try {
      for (final entry in fields.entries) {
        attempted.add(entry.key);
        final value = entry.value;
        final accepted = switch (value) {
          bool() => await prefs.setBool(entry.key, value),
          double() => await prefs.setDouble(entry.key, value),
          String() => await prefs.setString(entry.key, value),
          _ => false,
        };
        if (!accepted) {
          throw StateError('Settings persistence was not acknowledged.');
        }
      }
    } catch (_) {
      uncertain = true;
    }
    AppSettings? settled;
    try {
      final canPublish =
          ref.mounted &&
          !state.isLoading &&
          !state.hasError &&
          state.value != null;
      final merged = AppSettingsPreferences.encode(
        canPublish ? state.requireValue : base ?? const AppSettings(),
      );
      final cached = AppSettingsPreferences.encode(
        AppSettingsPreferences.read(prefs),
      );
      for (final key in attempted) {
        merged[key] = cached[key];
      }
      settled = AppSettingsPreferences._fromMap(merged);
      if (canPublish) {
        Haptics.configure(enabled: settled.hapticFeedback);
        Haptics.configureMessageVibration(enabled: settled.messageVibration);
        state = AsyncData(settled);
      }
    } catch (_) {
      // An unreadable cache cannot improve an already uncertain result. Native
      // acknowledgements remain facts even when the owner cannot publish them.
      settled = null;
    }
    return AppSettingsPatchResult(
      uncertain
          ? AppSettingsPatchCode.storageUncertain
          : AppSettingsPatchCode.completed,
      effect: uncertain
          ? AppSettingsPatchEffect.uncertain
          : AppSettingsPatchEffect.persisted,
      settings: settled,
    );
  }

  static Map<String, dynamic>? _uiFields(Map<String, Object?> values) {
    const booleans = {
      'enterToSend',
      'hideMessageId',
      'hideGenerationTime',
      'hideTokenCount',
      'groupDialogs',
      'hideTooltips',
      'disableSwipeRegeneration',
      'virtualKeyboardSend',
      'forceMobileLayout',
      'hapticFeedback',
      'messageVibration',
      'hideContextCard',
    };
    final fields = <String, dynamic>{};
    for (final entry in values.entries) {
      final value = entry.value;
      if (booleans.contains(entry.key) && value is bool) {
        final key = switch (entry.key) {
          'groupDialogs' => 'dialogGrouping',
          'forceMobileLayout' => 'gz_force_mobile_layout',
          _ => entry.key,
        };
        fields[key] = value;
      } else if (entry.key == 'chatMaxWidth' &&
          value is num &&
          value.isFinite &&
          value >= 0 &&
          value <= 2400) {
        fields['gz_chat_max_width'] = value.toDouble();
      } else if (entry.key == 'batterySaverMode' &&
          value is String &&
          BatterySaverMode.values.any((mode) => mode.name == value)) {
        fields['batterySaverMode'] = value;
      } else {
        return null;
      }
    }
    return fields.isEmpty ? null : fields;
  }
}

enum AppSettingsPatchCode {
  completed,
  noChange,
  stale,
  conflict,
  unavailable,
  storageUncertain,
}

enum AppSettingsPatchEffect { none, persisted, uncertain }

/// Native result only; callers must explicitly project public UI fields.
final class AppSettingsPatchResult {
  const AppSettingsPatchResult(
    this.code, {
    this.effect = AppSettingsPatchEffect.none,
    this.settings,
  });
  final AppSettingsPatchCode code;
  final AppSettingsPatchEffect effect;
  final AppSettings? settings;
}
