import '../image_gen_models.dart';

/// Sampling options for rout.my's `novelai/*` models.
///
/// These models answer on `/v1/images/generations` with the NovelAI protocol:
/// a pixel `size`, `negative_prompt`, `seed`, `steps`, `scale`, `sampler`,
/// `cfg_rescale` and `noise_schedule`. They take neither `image_config` nor
/// `quality`, and their edits are image-to-image, so no picture travels with
/// them. The values come from the NovelAI settings the native provider reads,
/// so one set of sampling rows serves both routes.
class RoutmyNovelAiOptions {
  const RoutmyNovelAiOptions({
    this.negativePrompt = '',
    this.steps,
    this.scale,
    this.sampler,
    this.cfgRescale = 0,
    this.noiseSchedule,
    this.seed,
  });

  /// Final negative prompt: the undesired-content preset of [checkpoint], the
  /// user's text and the `negative_prompt` of the image tag.
  factory RoutmyNovelAiOptions.fromNovelAi(
    NovelAIImageSettings settings, {
    required String checkpoint,
    String? instructionNegativePrompt,
  }) {
    return RoutmyNovelAiOptions(
      negativePrompt: NovelAIConstants.resolveNegativePrompt(
        model: checkpoint,
        presetId: settings.ucPreset,
        userNegative: NovelAIConstants.withInstructionNegative(
          settings.negativePrompt,
          instructionNegativePrompt,
        ),
      ),
      steps: settings.steps,
      scale: settings.scale,
      sampler: RoutMyConstants.novelAiSampler(settings.sampler),
      cfgRescale: settings.cfgRescale,
      noiseSchedule: RoutMyConstants.novelAiNoiseSchedule(
        settings.noiseSchedule,
      ),
      // A negative seed means "pick one"; rout.my then chooses it itself.
      seed: settings.seed < 0 ? null : settings.seed,
    );
  }

  /// Already resolved, preset included. Empty means "not sent", and rout.my
  /// then applies its own standard list.
  final String negativePrompt;

  /// `null` leaves the field out, so the documented default applies: 23 steps,
  /// scale 5 (7 for NAI Diffusion 5), `k_euler_ancestral`, `karras`.
  final int? steps;
  final double? scale;
  final String? sampler;
  final double cfgRescale;
  final String? noiseSchedule;
  final int? seed;

  /// The prompt as NovelAI likes it: the web UI's quality tags as a suffix
  /// when [qualityToggle] is on. NovelAI reads the whole prompt as tags, so
  /// nothing else is wrapped around it.
  static String positivePrompt(
    String prompt, {
    required String checkpoint,
    required bool qualityToggle,
  }) => qualityToggle
      ? NovelAIConstants.applyQualityTags(prompt, checkpoint)
      : prompt.trim();

  /// The `/v1/images/generations` body for one picture.
  Map<String, dynamic> requestBody({
    required String model,
    required String prompt,
    required String aspectRatio,
  }) => {
    'model': model,
    'prompt': prompt,
    'n': 1,
    'size': RoutMyConstants.novelAiSizeForAspect(aspectRatio),
    if (negativePrompt.isNotEmpty) 'negative_prompt': negativePrompt,
    if (seed != null) 'seed': seed,
    if (steps != null) 'steps': steps!.clamp(1, 50),
    if (scale != null) 'scale': scale!.clamp(0, 10),
    if (sampler != null) 'sampler': sampler,
    if (cfgRescale > 0) 'cfg_rescale': cfgRescale.clamp(0, 1),
    if (noiseSchedule != null) 'noise_schedule': noiseSchedule,
  };
}
