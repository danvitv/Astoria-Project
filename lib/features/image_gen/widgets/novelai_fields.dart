import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

import '../../../shared/widgets/menu_group.dart';
import '../image_gen_models.dart';
import 'model_fields.dart';
import 'image_novelai_key_field.dart';
import 'rows.dart' as rows;

/// Model-field rows for NovelAI Image Generation.
List<Widget> buildNovelAiModelFields(
  ImageGenSettings s, {
  required bool isFetching,
  required VoidCallback onFetchModels,
  required ValueChanged<ImageGenSettings> onUpdate,
  required ShowOptionsCallback showOptions,
  bool Function(String)? isPublicText,
}) {
  final config = s.novelai;
  bool public(String value) => isPublicText?.call(value) ?? true;
  String modelLabel(String id) {
    final label = NovelAIConstants.models
        .firstWhere((model) => model.$1 == id, orElse: () => (id, id))
        .$2;
    return public(id) && public(label) ? label : 'Model unavailable';
  }

  void update(NovelAIImageSettings next) => onUpdate(s.copyWith(novelai: next));

  final presetAspect = NovelAIConstants.aspectRatioFor(
    config.width,
    config.height,
  );
  final sizeTier = NovelAIConstants.sizeTierFor(config.width, config.height);
  final isPresetSize = presetAspect != null;
  final customSize = '${config.width}x${config.height}';

  String sizeLabel(String tier) {
    final name = NovelAIConstants.sizeTiers
        .firstWhere((item) => item.$1 == tier)
        .$2;
    final size = NovelAIConstants.sizeFor(
      tier,
      presetAspect ?? NovelAIConstants.defaultAspectRatio,
    );
    return '$name (${size.$1}x${size.$2})';
  }

  String aspectLabel(String aspect) {
    final size = NovelAIConstants.sizeFor(sizeTier, aspect);
    return '$aspect (${size.$1}x${size.$2})';
  }

  return [
    Row(
      children: [
        Expanded(
          child: MenuSelectorItem(
            label: 'imggen_model'.tr(),
            currentValue: modelLabel(config.model),
            onTap: () => showOptions<String>(
              title: 'imggen_model'.tr(),
              items: NovelAIConstants.models
                  .where((model) => public(model.$1) && public(model.$2))
                  .map((model) => model.$1)
                  .toList(),
              labelBuilder: modelLabel,
              isSelected: (id) => config.model == id,
              onSelected: (id) {
                final label = NovelAIConstants.models
                    .firstWhere((model) => model.$1 == id)
                    .$2;
                if (public(id) && public(label)) {
                  update(config.copyWith(model: id));
                }
              },
            ),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(right: 16),
          child: rows.ImageGenFetchButton(
            isFetching: isFetching,
            onPressed: onFetchModels,
          ),
        ),
      ],
    ),
    MenuSelectorItem(
      label: 'Resolution',
      currentValue: isPresetSize ? sizeLabel(sizeTier) : 'Custom ($customSize)',
      onTap: () => showOptions<String>(
        title: 'Resolution',
        items: NovelAIConstants.sizeTiers.map((tier) => tier.$1).toList(),
        labelBuilder: sizeLabel,
        isSelected: (tier) => isPresetSize && sizeTier == tier,
        onSelected: (tier) {
          final size = NovelAIConstants.sizeFor(
            tier,
            presetAspect ?? NovelAIConstants.defaultAspectRatio,
          );
          update(config.copyWith(width: size.$1, height: size.$2));
        },
      ),
    ),
    MenuSelectorItem(
      label: 'Aspect Ratio',
      currentValue: isPresetSize
          ? aspectLabel(presetAspect)
          : 'Custom ($customSize)',
      onTap: () => showOptions<String>(
        title: 'Aspect Ratio',
        items: NovelAIConstants.aspectRatios,
        labelBuilder: aspectLabel,
        isSelected: (aspect) => presetAspect == aspect,
        onSelected: (aspect) {
          final size = NovelAIConstants.sizeFor(sizeTier, aspect);
          update(config.copyWith(width: size.$1, height: size.$2));
        },
      ),
    ),
    ...buildNovelAiSamplingFields(
      config: config,
      update: update,
      showOptions: showOptions,
      samplers: NovelAIConstants.samplers,
      noiseSchedules: NovelAIConstants.noiseSchedules,
    ),
  ];
}

/// Sampler, guidance and negative-prompt rows of the NovelAI settings. Shared
/// by the native route and rout.my's `novelai/*` models, which read the same
/// values.
///
/// [samplers] and [noiseSchedules] are the ones the route documents. A stored
/// value outside them is not sent, so [sampler] and [noiseSchedule] can show
/// what the request will carry instead (the documented default).
List<Widget> buildNovelAiSamplingFields({
  required NovelAIImageSettings config,
  required ValueChanged<NovelAIImageSettings> update,
  required ShowOptionsCallback showOptions,
  required List<(String, String)> samplers,
  required List<String> noiseSchedules,
  String? sampler,
  String? noiseSchedule,
  bool showVarietyBoost = true,
}) {
  final samplerId = sampler ?? config.sampler;
  final schedule = noiseSchedule ?? config.noiseSchedule;
  final samplerLabel = samplers
      .firstWhere(
        (entry) => entry.$1 == samplerId,
        orElse: () => (samplerId, samplerId),
      )
      .$2;
  final ucLabel = _ucLabel(config.ucPreset);

  return [
    MenuSelectorItem(
      label: 'Sampler',
      currentValue: samplerLabel,
      onTap: () => showOptions<String>(
        title: 'Sampler',
        items: samplers.map((entry) => entry.$1).toList(),
        labelBuilder: (id) => samplers.firstWhere((entry) => entry.$1 == id).$2,
        isSelected: (id) => samplerId == id,
        onSelected: (id) => update(config.copyWith(sampler: id)),
      ),
    ),
    MenuSelectorItem(
      label: 'Noise schedule',
      currentValue: schedule,
      onTap: () => showOptions<String>(
        title: 'Noise schedule',
        items: noiseSchedules,
        labelBuilder: (v) => v,
        isSelected: (v) => schedule == v,
        onSelected: (v) => update(config.copyWith(noiseSchedule: v)),
      ),
    ),
    rows.ImageGenTextFieldItem(
      label: 'Steps',
      value: config.steps.toString(),
      hint: '28',
      onChanged: (v) =>
          update(config.copyWith(steps: _int(v, config.steps, 1, 50))),
    ),
    rows.ImageGenTextFieldItem(
      label: 'Prompt guidance',
      value: _formatDouble(config.scale),
      hint: '5',
      onChanged: (v) =>
          update(config.copyWith(scale: _double(v, config.scale, 0, 10))),
    ),
    rows.ImageGenTextFieldItem(
      label: 'CFG rescale',
      value: _formatDouble(config.cfgRescale),
      hint: '0',
      onChanged: (v) => update(
        config.copyWith(cfgRescale: _double(v, config.cfgRescale, 0, 1)),
      ),
    ),
    rows.ImageGenTextFieldItem(
      label: 'Seed',
      value: config.seed.toString(),
      hint: '-1',
      onChanged: (v) =>
          update(config.copyWith(seed: _int(v, config.seed, -1, 4294967295))),
    ),
    rows.ImageGenTextFieldItem(
      label: 'Negative prompt',
      value: config.negativePrompt,
      hint: 'lowres, bad anatomy',
      onChanged: (v) => update(config.copyWith(negativePrompt: v)),
    ),
    MenuSelectorItem(
      label: 'Undesired content',
      currentValue: ucLabel,
      onTap: () => showOptions<String>(
        title: 'Undesired content',
        items: const [
          'heavy',
          'light',
          'furry_focus',
          'human_focus',
          NovelAIConstants.ucPresetNone,
        ],
        labelBuilder: _ucLabel,
        isSelected: (id) => config.ucPreset == id,
        onSelected: (id) => update(config.copyWith(ucPreset: id)),
      ),
    ),
    MenuSwitchItem(
      label: 'Add quality tags',
      description: 'Appends "very aesthetic, masterpiece, no text"',
      value: config.qualityToggle,
      onChanged: (v) => update(config.copyWith(qualityToggle: v)),
    ),
    if (showVarietyBoost)
      MenuSwitchItem(
        label: 'Variety boost',
        description: 'Skip CFG on the early steps for more variation',
        value: config.varietyBoost,
        onChanged: (v) => update(config.copyWith(varietyBoost: v)),
      ),
  ];
}

/// Sampling rows for rout.my's `novelai/*` models: the NovelAI values, with
/// the samplers and noise schedules rout.my documents. Those models have no
/// resolution of their own (the canvas follows the aspect ratio) and no
/// quality setting.
List<Widget> buildRoutmyNovelAiFields(
  ImageGenSettings s, {
  required ValueChanged<ImageGenSettings> onUpdate,
  required ShowOptionsCallback showOptions,
}) {
  return buildNovelAiSamplingFields(
    config: s.novelai,
    update: (next) => onUpdate(s.copyWith(novelai: next)),
    showOptions: showOptions,
    samplers: NovelAIConstants.samplers
        .where((entry) => RoutMyConstants.novelAiSamplers.contains(entry.$1))
        .toList(),
    noiseSchedules: RoutMyConstants.novelAiNoiseSchedules,
    sampler: RoutMyConstants.novelAiSampler(s.novelai.sampler),
    noiseSchedule: RoutMyConstants.novelAiNoiseSchedule(
      s.novelai.noiseSchedule,
    ),
    // Variety boost is a CFG skip the route does not document.
    showVarietyBoost: false,
  );
}

/// Connection-field rows for NovelAI Image Generation.
List<Widget> buildNovelAiConnectionFields(
  ImageGenSettings s,
  ValueChanged<ImageGenSettings> onUpdate, [
  VoidCallback? onAdmission,
]) {
  return [
    ImageNovelAiKeyField(
      endpoint: s.novelai.endpoint,
      model: s.novelai.model,
      onAdmission: onAdmission ?? () {},
    ),
    rows.ImageGenTextFieldItem(
      label: 'imggen_endpoint'.tr(),
      value: s.novelai.endpoint,
      hint: NovelAIConstants.defaultEndpoint,
      onChanged: (v) =>
          onUpdate(s.copyWith(novelai: s.novelai.copyWith(endpoint: v))),
    ),
  ];
}

String _ucLabel(String id) {
  if (id == NovelAIConstants.ucPresetNone) return 'None';
  for (final (presetId, label, _) in NovelAIConstants.ucPresets) {
    if (presetId == id) return label;
  }
  return id;
}

int _int(String raw, int fallback, int min, int max) {
  final parsed = int.tryParse(raw.trim());
  if (parsed == null) return fallback;
  return parsed.clamp(min, max);
}

double _double(String raw, double fallback, double min, double max) {
  final parsed = double.tryParse(raw.trim().replaceAll(',', '.'));
  if (parsed == null) return fallback;
  return parsed.clamp(min, max);
}

String _formatDouble(double value) =>
    value == value.roundToDouble() ? value.toStringAsFixed(0) : '$value';
