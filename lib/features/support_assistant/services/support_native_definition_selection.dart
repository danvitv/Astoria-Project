import '../../../core/llm/transport/native_tool_types.dart';
import '../models/support_source_tool_names.dart';
import 'app_control/native/support_native_memory_retry_adapter.dart';
import 'app_control/native/support_native_message_visibility_adapter.dart';
import 'diagnostics/support_diagnostic_agent.dart';

/// Pure availability selection, never approval or execution authority. Capture
/// the actual composed registry definitions ONCE, before context/preview/POST.
/// Neither later registry getters nor conversation/source/provider data can
/// enlarge this original run's catalog. Native definitions already freeze JSON.
final class SupportNativeDefinitionSelection {
  SupportNativeDefinitionSelection._(
    this.captured,
    this.definitions, {
    required this.overflow,
    this.sourceOnly = false,
    this.memoryRetryNumber,
  });

  final List<NativeToolDefinition> captured;
  final List<NativeToolDefinition> definitions;
  final bool overflow, sourceOnly;
  final int? memoryRetryNumber;
  bool get available => definitions.isNotEmpty;

  static SupportNativeDefinitionSelection capture({
    required Iterable<NativeToolDefinition> connected,
    required String currentUserText,
    SupportDiagnosticAgent? diagnosticAgent,
    bool readOnlySources = false,
    bool hasMemorySession = false,
  }) {
    final requested = readOnlySources || diagnosticAgent != null
        ? null
        : _requestedFamilies(currentUserText);
    final retryNumber =
        hasMemorySession &&
            requested?.length == 1 &&
            requested!.contains('memoryPackageRetry')
        ? int.tryParse(
            _commands['memoryPackageRetry']!
                    .firstMatch(
                      currentUserText
                          .toLowerCase()
                          .replaceAll('ё', 'е')
                          .trim()
                          .replaceFirst(RegExp(r'[.!;]+$'), '')
                          .trimRight(),
                    )
                    ?.group(1) ??
                '',
          )
        : null;
    final retryRequested = retryNumber != null && retryNumber > 0;
    final captured = List<NativeToolDefinition>.unmodifiable(
      connected.where(
        (definition) =>
            retryRequested ||
            !_families['memoryPackageRetry']!.contains(definition.name),
      ),
    );
    final overflow = captured.length > NativeToolLimits.definitions;
    List<NativeToolDefinition>? complete(Set<String> names) {
      final selected = captured.where((d) => names.contains(d.name)).toList();
      if (selected.length != names.length ||
          selected.map((d) => d.name).toSet().length != names.length ||
          selected.length > NativeToolLimits.definitions) {
        return null;
      }
      return List<NativeToolDefinition>.unmodifiable(selected);
    }

    if (readOnlySources) {
      return SupportNativeDefinitionSelection._(
        captured,
        complete(SupportSourceToolNames.all) ?? const [],
        overflow: overflow,
        sourceOnly: true,
      );
    }
    if (diagnosticAgent != null) {
      // Retain the existing trusted read filter, applied to captured objects.
      final reads = diagnosticAgent.definitions(captured);
      return SupportNativeDefinitionSelection._(
        captured,
        reads.length <= NativeToolLimits.definitions ? reads : const [],
        overflow: overflow,
      );
    }
    if (!overflow) {
      // Ordinary runs MUST retain every definition, in order and by identity.
      return SupportNativeDefinitionSelection._(
        captured,
        captured,
        overflow: false,
        memoryRetryNumber: retryRequested ? retryNumber : null,
      );
    }
    if (requested != null) {
      final names = <String>{...SupportSourceToolNames.all};
      for (final family in requested) {
        names.addAll(_families[family]!);
      }
      final selected = complete(names);
      if (selected != null) {
        return SupportNativeDefinitionSelection._(
          captured,
          selected,
          overflow: true,
          memoryRetryNumber: retryRequested ? retryNumber : null,
        );
      }
    }
    // Explicit fallback: the COMPLETE actually supplied Source4, never an
    // unrestricted catalog or a partial task family. Missing Source4 means the
    // run is unavailable before POST; do not substitute ordinary text dispatch.
    return SupportNativeDefinitionSelection._(
      captured,
      complete(SupportSourceToolNames.all) ?? const [],
      overflow: true,
      sourceOnly: true,
    );
  }

  /// Additional host check BEFORE ROOT, registry preparation or confirmation.
  /// No unposted provider name is echoed or projected as display metadata.
  void requirePosted(String name) {
    if (!definitions.any((d) => d.name == name)) {
      throw const NativeToolException(NativeToolReason.unknownTool);
    }
  }

  String get availabilityInstruction => overflow
      ? 'Some registered tools are not connected in THIS run. This does not '
            'mean they are absent from the application or that consent was denied. '
            'Do not infer an omitted catalog or call an unposted operation. '
            '${sourceOnly ? 'Only the supplied complete read-only source family is connected; the requested application action is not connected in this run. ' : ''}'
      : '';

  // Closed, source-audited names from current app_control adapters. Each entry
  // includes discovery/read and genuine receipt/Undo prerequisites, not only
  // the effect. Source4 is mandatory for every overflow task union. A future
  // family must be deliberately added after its native implementation exists;
  // prefixes, schema descriptions, risks and model prose are NOT classifiers.
  static const _families = <String, Set<String>>{
    'preferences': {
      'astoria_preferences_read',
      'astoria_preferences_update',
      'astoria_battery_saver_set',
    },
    'theme': {
      'astoria_themes_list',
      'astoria_theme_select',
      'astoria_theme_mode_set',
    },
    'connection': {
      'astoria_connections_list',
      'astoria_connection_read',
      'astoria_connection_create',
      'astoria_connection_update',
    },
    'sessionTitle': {
      'astoria_session_integrity',
      'astoria_roleplay_inspect',
      'astoria_session_rename',
      'astoria_session_title_receipts',
      'astoria_session_rename_undo',
    },
    'messageVisibility': {
      'astoria_session_integrity',
      'astoria_roleplay_inspect',
      SupportNativeMessageVisibilityAdapter.setAction,
      SupportNativeMessageVisibilityAdapter.receiptsAction,
      SupportNativeMessageVisibilityAdapter.undoAction,
    },
    'selection': {
      'astoria_content_catalog',
      'astoria_active_persona_set',
      'astoria_active_preset_set',
      'astoria_active_selection_receipts',
      'astoria_active_selection_undo',
    },
    'globalRegex': {
      'astoria_global_regex_scripts_list',
      'astoria_global_regex_disable',
      'astoria_global_regex_receipts',
      'astoria_global_regex_undo',
    },
    'memoryEntry': {
      'astoria_session_integrity',
      'astoria_roleplay_inspect',
      'astoria_memory_inspect',
      'astoria_memory_entry_text_revise',
      'astoria_memory_entry_text_receipts',
      'astoria_memory_entry_text_undo',
    },
    'memoryDraft': {
      'astoria_session_integrity',
      'astoria_roleplay_inspect',
      'astoria_memory_inspect',
      'astoria_memory_draft_text_edit',
      'astoria_memory_draft_text_receipts',
      'astoria_memory_draft_text_undo',
    },
    'memoryDraftRemoval': {
      'astoria_session_integrity',
      'astoria_roleplay_inspect',
      'astoria_memory_inspect',
      'astoria_memory_draft_delete',
      'astoria_memory_draft_delete_receipts',
      'astoria_memory_draft_delete_undo',
    },
    'memoryPackageRetry': {
      SupportNativeMemoryRetryAdapter.discoverAction,
      SupportNativeMemoryRetryAdapter.retryAction,
    },
    'rewriteDecision': {
      'astoria_rewrite_review_receipts',
      'astoria_rewrite_reject',
      'astoria_rewrite_reject_undo',
    },
    'sessionRepair': {
      'astoria_roleplay_inspect',
      'astoria_session_integrity',
      'astoria_session_repair',
      'astoria_session_repair_undo',
    },
    'databaseRepair': {
      'astoria_database_health',
      'astoria_database_repair',
      'astoria_database_repair_undo',
    },
    'backup': {'astoria_database_snapshot'},
    'recovery': {'astoria_database_restore_prepare'},
    'navigation': {'astoria_navigate'},
  };

  // Deliberately narrow WHOLE imperative clauses. No arbitrary pasted targets,
  // JSON, quoted content or trailing prose is understood as a task. Unknown or
  // negative clauses invalidate the entire union, rather than adding families
  // because an object name happens to appear somewhere in the input.
  static final _commands = <String, RegExp>{
    'preferences': _command(
      r'(?:change (?:the )?preferences|set (?:the )?battery saver(?: to (?:on|off|auto))?|'
      r'измени настройки приложения|(?:включи|отключи) экономию батареи)',
    ),
    'theme': _command(
      r'(?:change (?:the )?theme|set (?:the )?theme(?: mode)? to (?:light|dark|system)|'
      r'измени тему|(?:включи|установи) (?:светлую|темную|системную) тему)',
    ),
    'connection': _command(
      r'(?:(?:create|change) (?:the |a )?connection|(?:создай|измени) подключение)',
    ),
    'sessionTitle': _command(
      r'(?:(?:rename|undo renaming) (?:the )?(?:roleplay )?session|'
      r'переименуй (?:игровую )?сессию|отмени переименование сессии)',
    ),
    'messageVisibility': _command(
      r'(?:(?:hide|unhide|show) (?:one |the )?(?:roleplay |chat )?message(?: (?:#|number )?\d{1,9})?|'
      r'undo (?:message visibility|hiding (?:the )?message|unhiding (?:the )?message)|'
      r'(?:скрой|покажи) (?:одно |игровое )?сообщение(?: (?:№\s*|#)?\d{1,9})?|отмени (?:скрытие|показ) сообщения)',
    ),
    'selection': _command(
      r'(?:(?:select|clear) (?:the )?(?:active )?(?:persona|ordinary preset)|'
      r'undo (?:the )?active selection|(?:выбери|сбрось) (?:активную персону|обычный пресет)|'
      r'отмени активный выбор)',
    ),
    'globalRegex': _command(
      r'(?:(?:disable (?:the )?global regex|undo (?:the )?global regex disable)|'
      r'отключи глобальный regex|отмени отключение глобального regex)',
    ),
    'memoryEntry': _command(
      r'(?:revise (?:the )?memory entry text|undo (?:the )?memory entry text revision|'
      r'измени текст записи memory|отмени изменение текста записи memory)',
    ),
    'memoryDraft': _command(
      r'(?:edit (?:the )?memory draft text|undo (?:the )?memory draft text edit|'
      r'измени текст черновика memory|отмени изменение текста черновика memory)',
    ),
    'memoryDraftRemoval': _command(
      r'(?:delete (?:the )?memory draft|undo (?:the )?memory draft deletion|'
      r'удали черновик memory|отмени удаление черновика memory)',
    ),
    'memoryPackageRetry': _command(
      r'(?:retry (?:the )?(?:failed )?memory consolidation package (?:#|number )?|'
      r'повтори (?:сбойный )?пакет консолидации (?:памяти|memory) (?:№\s*|#)?)(\d+)',
    ),
    'rewriteDecision': _command(
      r'(?:reject (?:the )?rewrite operation|undo (?:the )?rewrite rejection|'
      r'отклони операцию переписывания|отмени отклонение операции переписывания)',
    ),
    'sessionRepair': _command(
      r'(?:repair (?:the )?session|undo (?:the )?session repair|'
      r'почини сессию|отмени исправление сессии)',
    ),
    'databaseRepair': _command(
      r'(?:repair (?:the )?database|undo (?:the )?database repair|'
      r'почини базу данных|отмени исправление базы данных)',
    ),
    'backup': _command(
      r'(?:save (?:a )?local database snapshot|сохрани локальную копию базы данных)',
    ),
    'recovery': _command(
      r'(?:prepare offline database recovery|подготовь автономное восстановление базы данных)',
    ),
    'navigation': _command(
      r'(?:open (?:the )?(?:settings|memory|characters)|открой (?:настройки|memory|персонажей))',
    ),
  };

  static RegExp _command(String body) =>
      RegExp('^(?:(?:please|пожалуйста) )?(?:$body)\$');

  static Set<String>? _requestedFamilies(String text) {
    if (text.length > 4096 ||
        RegExp(r'^ {4,}').hasMatch(text) ||
        RegExp(r'''["'`«»“”‘’{}\[\]<>\\\x00-\x1f\x7f]''').hasMatch(text)) {
      return null;
    }
    final normalized = text.toLowerCase().replaceAll('ё', 'е').trim();
    final clauses = normalized.split(
      RegExp(r'\s*[;.!]\s*|\s+(?:and then|then|and|затем|и)\s+'),
    );
    if (clauses.isNotEmpty && clauses.last.isEmpty) clauses.removeLast();
    if (clauses.isEmpty || clauses.length > _families.length) return null;
    final selected = <String>{};
    for (final clause in clauses) {
      final matches = _commands.entries.where((e) => e.value.hasMatch(clause));
      if (matches.length != 1) return null;
      selected.add(matches.single.key);
    }
    return selected.isEmpty ? null : selected;
  }
}
