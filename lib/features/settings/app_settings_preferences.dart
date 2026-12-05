part of 'app_settings_provider.dart';

/// Canonical SharedPreferences schema for [AppSettings]. Cloud sync uses the
/// same codec as the settings provider so newly added fields cannot silently
/// be omitted from one of the two paths.
abstract final class AppSettingsPreferences {
  static const keys = <String>{
    'enterToSend',
    'hideMessageId',
    'hideGenerationTime',
    'hideTokenCount',
    'dialogGrouping',
    'batterySaver',
    'batterySaverMode',
    'hideTooltips',
    'disableSwipeRegeneration',
    'allowMessageScripts',
    'confirmMessageDelete',
    'language',
    'virtualKeyboardSend',
    'showOurPicks',
    'gz_force_mobile_layout',
    'gz_chat_max_width',
    'addBlockAtTop',
    'openCardAfterImport',
    'hapticFeedback',
    'messageVibration',
    'janitorLorebookSource',
    'janitorCardSource',
    'janitorCharacterSource',
    'lorebookBuildPrompt',
    'lorebookBuildPromptJs',
    'useStandardRandomizer',
    'hideContextCard',
  };

  static AppSettings read(SharedPreferences prefs) {
    const defaults = AppSettings();
    final savedLanguage = prefs.getString('language');
    return AppSettings(
      enterToSend:
          _coerceBool(prefs.get('enterToSend')) ?? defaults.enterToSend,
      hideMessageId:
          _coerceBool(prefs.get('hideMessageId')) ?? defaults.hideMessageId,
      hideGenerationTime:
          _coerceBool(prefs.get('hideGenerationTime')) ??
          defaults.hideGenerationTime,
      hideTokenCount:
          _coerceBool(prefs.get('hideTokenCount')) ?? defaults.hideTokenCount,
      groupDialogs:
          _coerceBool(prefs.get('dialogGrouping')) ?? defaults.groupDialogs,
      batterySaverMode: _batterySaverMode(prefs),
      batterySaver:
          _coerceBool(prefs.get('batterySaver')) ?? defaults.batterySaver,
      hideTooltips:
          _coerceBool(prefs.get('hideTooltips')) ?? defaults.hideTooltips,
      disableSwipeRegeneration:
          _coerceBool(prefs.get('disableSwipeRegeneration')) ??
          defaults.disableSwipeRegeneration,
      allowMessageScripts:
          _coerceBool(prefs.get('allowMessageScripts')) ??
          defaults.allowMessageScripts,
      confirmMessageDelete:
          _coerceBool(prefs.get('confirmMessageDelete')) ??
          defaults.confirmMessageDelete,
      language: supportedAppLanguages.contains(savedLanguage)
          ? savedLanguage!
          : defaults.language,
      virtualKeyboardSend:
          _coerceBool(prefs.get('virtualKeyboardSend')) ??
          defaults.virtualKeyboardSend,
      showOurPicks:
          _coerceBool(prefs.get('showOurPicks')) ?? defaults.showOurPicks,
      forceMobileLayout:
          _coerceBool(prefs.get('gz_force_mobile_layout')) ??
          defaults.forceMobileLayout,
      chatMaxWidth:
          _coerceDouble(prefs.get('gz_chat_max_width')) ??
          defaults.chatMaxWidth,
      addBlockAtTop:
          _coerceBool(prefs.get('addBlockAtTop')) ?? defaults.addBlockAtTop,
      openCardAfterImport:
          _coerceBool(prefs.get('openCardAfterImport')) ??
          defaults.openCardAfterImport,
      hapticFeedback:
          _coerceBool(prefs.get('hapticFeedback')) ?? defaults.hapticFeedback,
      messageVibration:
          _coerceBool(prefs.get('messageVibration')) ??
          defaults.messageVibration,
      janitorLorebookSource:
          ExtractionSource.parse(prefs.get('janitorLorebookSource')) ??
          _legacyExtractionSource(prefs) ??
          defaults.janitorLorebookSource,
      janitorCardSource:
          ExtractionSource.parse(prefs.get('janitorCardSource')) ??
          defaults.janitorCardSource,
      janitorCharacterSource:
          ExtractionSource.parse(prefs.get('janitorCharacterSource')) ??
          _legacyExtractionSource(prefs) ??
          defaults.janitorCharacterSource,
      lorebookBuildPrompt:
          prefs.getString('lorebookBuildPrompt') ??
          defaults.lorebookBuildPrompt,
      lorebookBuildPromptJs:
          prefs.getString('lorebookBuildPromptJs') ??
          defaults.lorebookBuildPromptJs,
      useStandardRandomizer:
          _coerceBool(prefs.get('useStandardRandomizer')) ??
          defaults.useStandardRandomizer,
      hideContextCard:
          _coerceBool(prefs.get('hideContextCard')) ?? defaults.hideContextCard,
    );
  }

  static Map<String, dynamic> encode(AppSettings settings) {
    final normalized = _normalize(settings);
    return {
      'enterToSend': normalized.enterToSend,
      'hideMessageId': normalized.hideMessageId,
      'hideGenerationTime': normalized.hideGenerationTime,
      'hideTokenCount': normalized.hideTokenCount,
      'dialogGrouping': normalized.groupDialogs,
      'batterySaver': normalized.batterySaver,
      'batterySaverMode': normalized.batterySaverMode.name,
      'hideTooltips': normalized.hideTooltips,
      'disableSwipeRegeneration': normalized.disableSwipeRegeneration,
      'allowMessageScripts': normalized.allowMessageScripts,
      'confirmMessageDelete': normalized.confirmMessageDelete,
      'language': normalized.language,
      'virtualKeyboardSend': normalized.virtualKeyboardSend,
      'showOurPicks': normalized.showOurPicks,
      'gz_force_mobile_layout': normalized.forceMobileLayout,
      'gz_chat_max_width': normalized.chatMaxWidth,
      'addBlockAtTop': normalized.addBlockAtTop,
      'openCardAfterImport': normalized.openCardAfterImport,
      'hapticFeedback': normalized.hapticFeedback,
      'messageVibration': normalized.messageVibration,
      'janitorLorebookSource': normalized.janitorLorebookSource.name,
      'janitorCardSource': normalized.janitorCardSource.name,
      'janitorCharacterSource': normalized.janitorCharacterSource.name,
      'lorebookBuildPrompt': normalized.lorebookBuildPrompt,
      'lorebookBuildPromptJs': normalized.lorebookBuildPromptJs,
      'useStandardRandomizer': normalized.useStandardRandomizer,
      'hideContextCard': normalized.hideContextCard,
    };
  }

  static Future<void> write(
    SharedPreferences prefs,
    AppSettings settings,
  ) async {
    final values = encode(settings);
    for (final entry in values.entries) {
      final value = entry.value;
      if (value is bool) {
        await prefs.setBool(entry.key, value);
      } else if (value is double) {
        await prefs.setDouble(entry.key, value);
      } else if (value is String) {
        await prefs.setString(entry.key, value);
      }
    }
  }

  /// Applies only recognized, valid fields. Missing fields from older clients
  /// preserve their local values instead of resetting newly introduced prefs.
  static Future<void> applyPartial(
    SharedPreferences prefs,
    Map<String, dynamic> values,
  ) async {
    final merged = encode(read(prefs));
    for (final key in keys) {
      if (!values.containsKey(key)) continue;
      final incoming = values[key];
      final current = merged[key];
      if (current is bool) {
        final parsed = _coerceBool(incoming);
        if (parsed != null) merged[key] = parsed;
      } else if (current is double) {
        final parsed = _coerceDouble(incoming);
        if (parsed != null) merged[key] = parsed;
      } else if (current is String && incoming is String) {
        if (_extractionSourceKeys.contains(key)) {
          // An unknown source name from a newer (or corrupted) client keeps the
          // local value rather than silently resetting it to the default.
          final parsed = ExtractionSource.parse(incoming);
          if (parsed != null) merged[key] = parsed.name;
        } else if (key == 'batterySaverMode') {
          final parsed = BatterySaverMode.parse(incoming);
          if (parsed != null) merged[key] = parsed.name;
        } else {
          merged[key] =
              key == 'language' && !supportedAppLanguages.contains(incoming)
              ? 'en'
              : incoming;
        }
      }
    }
    await write(prefs, _fromMap(merged));
  }

  /// Keys whose value is an [ExtractionSource] name rather than free text.
  static const _extractionSourceKeys = <String>{
    'janitorLorebookSource',
    'janitorCardSource',
    'janitorCharacterSource',
  };

  /// Keys no longer written but still read once, to carry an upgrading install's
  /// choice over. Cleared alongside the live ones so a reset really resets.
  static const legacyKeys = <String>{'extractJanitorLocally'};

  static Future<void> removeAll(SharedPreferences prefs) async {
    for (final key in {...keys, ...legacyKeys}) {
      await prefs.remove(key);
    }
  }

  static AppSettings _normalize(AppSettings settings) =>
      supportedAppLanguages.contains(settings.language)
      ? settings
      : settings.copyWith(language: 'en');

  static AppSettings _fromMap(Map<String, dynamic> values) => AppSettings(
    enterToSend: values['enterToSend'] as bool,
    hideMessageId: values['hideMessageId'] as bool,
    hideGenerationTime: values['hideGenerationTime'] as bool,
    hideTokenCount: values['hideTokenCount'] as bool,
    groupDialogs: values['dialogGrouping'] as bool,
    batterySaver: values['batterySaver'] as bool,
    batterySaverMode:
        BatterySaverMode.parse(values['batterySaverMode']) ??
        const AppSettings().batterySaverMode,
    hideTooltips: values['hideTooltips'] as bool,
    disableSwipeRegeneration: values['disableSwipeRegeneration'] as bool,
    allowMessageScripts: values['allowMessageScripts'] as bool,
    confirmMessageDelete: values['confirmMessageDelete'] as bool,
    language: values['language'] as String,
    virtualKeyboardSend: values['virtualKeyboardSend'] as bool,
    showOurPicks: values['showOurPicks'] as bool,
    forceMobileLayout: values['gz_force_mobile_layout'] as bool,
    chatMaxWidth: values['gz_chat_max_width'] as double,
    addBlockAtTop: values['addBlockAtTop'] as bool,
    openCardAfterImport: values['openCardAfterImport'] as bool,
    hapticFeedback: values['hapticFeedback'] as bool,
    messageVibration: values['messageVibration'] as bool,
    janitorLorebookSource:
        ExtractionSource.parse(values['janitorLorebookSource']) ??
        const AppSettings().janitorLorebookSource,
    janitorCardSource:
        ExtractionSource.parse(values['janitorCardSource']) ??
        const AppSettings().janitorCardSource,
    janitorCharacterSource:
        ExtractionSource.parse(values['janitorCharacterSource']) ??
        const AppSettings().janitorCharacterSource,
    lorebookBuildPrompt: values['lorebookBuildPrompt'] as String,
    lorebookBuildPromptJs: values['lorebookBuildPromptJs'] as String,
    useStandardRandomizer: values['useStandardRandomizer'] as bool,
    hideContextCard: values['hideContextCard'] as bool,
  );
}

bool? _coerceBool(Object? value) {
  if (value is bool) return value;
  if (value is int) return value != 0;
  if (value is String) {
    final normalized = value.toLowerCase();
    if (normalized == '1' || normalized == 'true') return true;
    if (normalized == '0' || normalized == 'false') return false;
  }
  return null;
}

double? _coerceDouble(Object? value) {
  if (value is int) return value.toDouble();
  if (value is double) return value;
  if (value is String) return double.tryParse(value);
  return null;
}

/// The pre-split `extractJanitorLocally` opt-in, read as a source so an
/// upgrading install keeps the behaviour it had: the one toggle governed both
/// the closed card and the closed lorebook, so both settings inherit it. Null
/// when the old key was never written, leaving the new defaults in charge.
ExtractionSource? _legacyExtractionSource(SharedPreferences prefs) {
  final legacy = _coerceBool(prefs.get('extractJanitorLocally'));
  if (legacy == null) return null;
  return legacy ? ExtractionSource.local : ExtractionSource.datacat;
}

/// Reads the Battery Saver choice, migrating the install that only ever stored
/// a bool.
///
/// The old setting defaulted to **on**, so a stored `true` is indistinguishable
/// from never having touched it — those installs take the new default,
/// [BatterySaverMode.system]. A stored `false` is a choice the old UI could
/// only reach deliberately, so it is kept as [BatterySaverMode.off]; under
/// `system` it would have flipped itself on the next time the phone started
/// saving power, which is not what that reader asked for.
BatterySaverMode _batterySaverMode(SharedPreferences prefs) {
  final stored = BatterySaverMode.parse(prefs.get('batterySaverMode'));
  if (stored != null) return stored;
  return _coerceBool(prefs.get('batterySaver')) == false
      ? BatterySaverMode.off
      : BatterySaverMode.system;
}
