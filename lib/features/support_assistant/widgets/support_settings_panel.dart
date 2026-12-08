import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../core/credentials/api_connection_metadata.dart';
import '../state/support_model_catalog_provider.dart';

import '../../../shared/theme/app_colors.dart';
import '../../../shared/widgets/glaze_tab_bar.dart';
import '../../../shared/widgets/menu_group.dart';
import '../../../shared/widgets/sheet_view.dart';
import '../state/support_workspace_provider.dart';
import '../models/support_permission_preferences.dart';
import 'support_settings_focus.dart';
import 'support_settings_pickers.dart';
import 'support_settings_unavailable.dart';
import 'support_privacy_group.dart';
import 'support_output_token_field.dart';
import 'support_connection_selector.dart';
import 'support_surface_layout.dart';
import 'support_report_status.dart';
import 'support_source_preparation_entry.dart';
import '../models/support_source_tool_names.dart';

/// Right panel for Astoria Assistant: mode selector (`Onboarding / Diagnostics / Hybrid`),
/// independent API connection & model selector using safe `CredentialMetadata`
/// (`configured` + `characterCount` runes, never raw keys), sampling/reasoning
/// overrides, and quick diagnostic actions.
class SupportSettingsPanel extends ConsumerWidget {
  final bool collapsed;
  final bool sheetHosted;
  final VoidCallback? onActionTriggered;
  final SupportSettingsFocus focus;
  final SupportPermission? focusedPermission;
  final bool Function()? isOriginalUiCurrent;

  const SupportSettingsPanel({
    super.key,
    this.collapsed = false,
    this.sheetHosted = false,
    this.onActionTriggered,
    this.focus = SupportSettingsFocus.all,
    this.focusedPermission,
    this.isOriginalUiCurrent,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final workspace = ref.watch(supportWorkspaceProvider);
    final notifier = ref.read(supportWorkspaceProvider.notifier);
    if (isOriginalUiCurrent?.call() == false) {
      return const Center(
        child: Text('Предложение устарело. Открой его заново.'),
      );
    }
    final intent = notifier.captureSettingsIntent(
      isOriginalUiCurrent: isOriginalUiCurrent,
    );
    final settings = workspace.settings;
    final connections =
        focus.includes(SupportSettingsFocus.connection) ||
            focus.includes(SupportSettingsFocus.model)
        ? ref.watch(supportConnectionsProvider)
        : const <ApiConnectionMetadata>[];

    if (collapsed) {
      return _CollapsedSettingsStrip(
        onSettings: () => showModalBottomSheet<void>(
          context: context,
          useRootNavigator: true,
          isScrollControlled: true,
          backgroundColor: Colors.transparent,
          builder: (sheetContext) => SheetView(
            title: 'Настройки Астории',
            showBack: false,
            titleWidget: SupportSheetTitle(
              title: 'Настройки Астории',
              onBack: () => Navigator.of(sheetContext).pop(),
            ),
            onBack: () => Navigator.of(sheetContext).pop(),
            body: SupportSettingsPanel(
              sheetHosted: true,
              onActionTriggered: () {
                Navigator.of(sheetContext).pop();
                onActionTriggered?.call();
              },
            ),
          ),
        ),
      );
    }

    if (!workspace.settingsAvailable) {
      return SupportSettingsUnavailableView(sheetHosted: sheetHosted);
    }

    final activeConnection = connections
        .where((c) => c.connectionId == settings.apiConfigId)
        .firstOrNull;

    return Material(
      type: MaterialType.transparency,
      child: ListView(
        key: const ValueKey('support_settings_scroll'),
        padding: supportSurfacePadding(context, sheetHosted: sheetHosted),
        children: [
          if (focus.includes(SupportSettingsFocus.mode))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: SupportControlAvailability(
                enabled: intent != null,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (focus != SupportSettingsFocus.mode) ...[
                      Text(
                        'Режим Астории',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: context.cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    GlazeTabBar(
                      key: const ValueKey('support_settings_mode'),
                      style: GlazeTabBarStyle.underline,
                      tabs: [
                        for (final mode in SupportAssistantMode.values)
                          GlazeTabItem(
                            label: mode.shortLabel,
                            icon: switch (mode) {
                              SupportAssistantMode.onboarding =>
                                Icons.school_outlined,
                              SupportAssistantMode.diagnostics =>
                                Icons.troubleshoot_rounded,
                              SupportAssistantMode.hybrid =>
                                Icons.auto_awesome_rounded,
                            },
                          ),
                      ],
                      activeIndex: SupportAssistantMode.values.indexOf(
                        settings.mode,
                      ),
                      onChanged: (idx) => intent == null
                          ? null
                          : notifier.setMode(
                              SupportAssistantMode.values[idx],
                              intent: intent,
                            ),
                    ),
                  ],
                ),
              ),
            ),
          if (focus.hasModelSettings)
            SupportControlAvailability(
              enabled: intent != null,
              child: MenuGroup(
                header: 'Общий профиль Астории',
                description:
                    'API, модель и параметры применяются ко всем чатам Астории. '
                    'Выбор модели не включает доступ к данным приложения.',
                items: [
                  if (focus.includes(SupportSettingsFocus.connection))
                    SupportConnectionSelector(
                      notifier: notifier,
                      connections: connections,
                      isOriginalUiCurrent: isOriginalUiCurrent,
                      currentValue:
                          activeConnection?.displayName ??
                          'Не выбрано (Автономный режим)',
                    ),
                  if (focus.includes(SupportSettingsFocus.connection) ||
                      focus.includes(SupportSettingsFocus.model))
                    MenuSelectorItem(
                      key: const ValueKey('support_model_selector'),
                      label: 'Модель',
                      currentValue:
                          (settings.modelId != null &&
                              settings.modelId!.isNotEmpty)
                          ? settings.modelId!
                          : 'Не выбрана',
                      onTap: () {
                        if (intent == null || !intent.isCurrent) return;
                        final original = ref.read(supportModelCatalogProvider);
                        SupportSettingsPickers.model(
                          context,
                          notifier,
                          activeConnection,
                          settings,
                          intent: intent,
                          loadModels:
                              original == null || activeConnection == null
                              ? null
                              : ({
                                  required isCurrent,
                                  required cancelToken,
                                }) => original.fetchModelIds(
                                  connectionId: activeConnection.connectionId,
                                  cancelToken: cancelToken,
                                  isCurrent: () =>
                                      intent.isCurrent &&
                                      isCurrent() &&
                                      context.mounted &&
                                      identical(
                                        original,
                                        ref.read(supportModelCatalogProvider),
                                      ),
                                ),
                        );
                      },
                    ),
                  if (focus.includes(SupportSettingsFocus.temperature))
                    MenuRangeItem(
                      key: const ValueKey('support_settings_temperature'),
                      label: 'Temperature',
                      value: settings.temperature,
                      min: 0.0,
                      max: 1.5,
                      divisions: 30,
                      decimalPlaces: 2,
                      onChanged: (value) => intent == null
                          ? null
                          : notifier.setTemperature(value, intent: intent),
                    ),
                  if (focus.includes(SupportSettingsFocus.maxTokens))
                    SupportOutputTokenField(
                      key: const ValueKey('support_settings_max_tokens'),
                      value: settings.maxTokens,
                      notifier: notifier,
                      intent: intent,
                    ),
                  if (focus.includes(SupportSettingsFocus.reasoning))
                    MenuSelectorItem(
                      key: const ValueKey('support_reasoning_selector'),
                      label: 'Reason',
                      currentValue: settings.reasoningEffort.label,
                      onTap: () => intent == null
                          ? null
                          : SupportSettingsPickers.reasoning(
                              context,
                              notifier,
                              intent: intent,
                            ),
                    ),
                  if (focus.includes(SupportSettingsFocus.dcp))
                    MenuSwitchItem(
                      key: const ValueKey('support_settings_dcp'),
                      label: 'Автоматическое управление контекстом (DCP)',
                      description:
                          'При давлении на лимит контекста выбранная модель сжимает старый префикс. История не удаляется. Это LLM-компакт; обрезки до последних N сообщений нет.',
                      value: settings.dcpCompressionEnabled,
                      onChanged: (value) => intent == null
                          ? null
                          : notifier.setDcpCompression(value, intent: intent),
                    ),
                ],
              ),
            ),
          if (focus.includes(SupportSettingsFocus.privacy))
            SupportPrivacyGroup(
              focusedPermission: focusedPermission,
              canStartFirstSession:
                  isOriginalUiCurrent == null &&
                  !workspace.isLoading &&
                  workspace.activeSessionId.isEmpty &&
                  workspace.sessions.isEmpty,
            ),
          if (focus == SupportSettingsFocus.all) ...[
            MenuGroup(
              header: 'Репорт разработчику',
              description:
                  'Отдельный просмотр и локальное зашифрованное сохранение. Доступ к данным не разрешает автоматическую отправку разработчику.',
              items: [
                MenuItem(
                  label: 'Подготовить репорт',
                  icon: Icons.description_outlined,
                  onTap: () => showSupportReportStatus(context),
                ),
              ],
            ),
            if (supportSourceNavigationExperimentalEnabled)
              const MenuCollapsibleSection(
                key: ValueKey('support_advanced_diagnostics'),
                label: 'Дополнительно: диагностика источников',
                children: [SupportSourcePreparationEntry()],
              ),
          ],
        ],
      ),
    );
  }
}

class _CollapsedSettingsStrip extends StatelessWidget {
  final VoidCallback onSettings;

  const _CollapsedSettingsStrip({required this.onSettings});

  @override
  Widget build(BuildContext context) {
    return Material(
      type: MaterialType.transparency,
      child: Column(
        children: [
          const SizedBox(height: 8),
          IconButton(
            key: const ValueKey('support_collapsed_settings_btn'),
            tooltip: 'Настройки Астории',
            icon: Icon(Icons.tune_rounded, size: 20, color: context.cs.primary),
            onPressed: onSettings,
          ),
        ],
      ),
    );
  }
}
