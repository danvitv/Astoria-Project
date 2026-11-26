/// Provider-specific constant tables for image generation.
///
/// Kept out of `image_gen_models.dart` (which re-exports this file) so the
/// freezed model stays readable while the provider catalog grows.
///
/// The OpenRouter / Electron Hub / AUTOMATIC1111 tables are ported from
/// https://github.com/0xl0cal/sillyimages (`src/providers.js`, `src/settings.js`).
library;

import '../../core/credentials/image_naistera_destinations.dart';

const routmyMaxInjectedReferenceImages = 10;

/// Upper bound on how many reference images any provider is asked to accept in
/// a single request. Providers narrow it further via their capability tables.
const maxGenerationReferenceImages = 10;

/// Default critical instruction prefixed to a prompt whenever at least one
/// reference image is sent. Editable and switchable off in settings.
const defaultReferenceInstruction =
    '[CRITICAL: The reference image(s) above show the EXACT appearance of the '
    'character(s). You MUST precisely copy their: face structure, eye color, '
    'hair color and style, skin tone, body type, clothing, and all distinctive '
    'features. Do not deviate from the reference appearances.]';

/// Which rout.my host the single rout.my provider talks to. Both mirrors serve
/// the same API and catalog; the RU host is offered as an option, with the
/// global host as the default. There is no automatic selection.
enum RoutMyMirror {
  global,
  ru;

  String get label => switch (this) {
    RoutMyMirror.global => 'rout.my',
    RoutMyMirror.ru => 'RU-rout.my',
  };

  String get baseUrl => switch (this) {
    RoutMyMirror.global => RoutMyConstants.baseUrl,
    RoutMyMirror.ru => RoutMyConstants.ruBaseUrl,
  };
}

class RoutMyConstants {
  static const String baseUrl = 'https://api.rout.my';

  /// RU mirror of the same API. Both hosts serve the same catalog and accept
  /// the same keys; the mirror is selected manually in settings.
  static const String ruBaseUrl = 'https://ru-api.rout.my';

  /// Shipped shortlist, used until `GET /v1/models` has been loaded. The live
  /// catalog ([ImageGenSettings.routmyModels]) is the source of truth; this is
  /// only a fallback for the labels and for a fresh install.
  static const models = [
    ('google/gemini-3.1-flash-image-preview', 'Gemini 3.1 Flash Image'),
    ('google/gemini-3.1-flash-lite-image', 'Gemini 3.1 Flash Lite Image'),
    ('google/gemini-3-pro-image', 'Gemini 3 Pro Image'),
    ('google/gemini-omni-flash-preview', 'Gemini Omni Flash'),
    ('openai/gpt-image-1.5', 'GPT Image 1.5'),
    ('openai/gpt-image-2', 'GPT Image 2'),
    ('openai/gpt-image-2.5-flare', 'GPT Image 2.5 Flare'),
    ('openai/gpt-image-2.5-sunburst', 'GPT Image 2.5 Sunburst'),
    ('meta/muse-spark-1.1', 'Muse Spark 1.1'),
    ('bytedance/seedream-5.0-pro', 'Seedream 5.0 Pro'),
  ];

  /// Human-readable label for a model id — the shipped shortlist name when it
  /// is known, otherwise the raw id.
  static String labelFor(String id) {
    for (final (modelId, label) in models) {
      if (modelId == id) return label;
    }
    return id;
  }

  /// Reference images are documented only on `/v1/images/edits`, and the live
  /// The catalog advertises that endpoint for the `openai/gpt-image-*` family
  /// and for NovelAI. NovelAI edits are image-to-image — a base picture to
  /// redraw, not a character reference — so that family stays generation-only
  /// here. Every other rout.my image model is generation-only as well, so its
  /// references are gated off (see [providerMaxReferences]).
  static bool supportsReferences(String? model) =>
      (model ?? '').toLowerCase().contains('gpt-image');

  /// Models that take references through `/v1/images/edits` instead of the
  /// plain `/v1/images/generations` route.
  static bool isEditModel(String? model) => supportsReferences(model);

  /// The `novelai/*` family draws through the same `/v1/images/generations`
  /// route but speaks the NovelAI protocol: a pixel `size`, a negative prompt
  /// and sampler fields. `image_config` (Gemini) and `quality` (GPT Image)
  /// are not theirs.
  static bool isNovelAiModel(String? model) =>
      (model ?? '').trim().toLowerCase().startsWith('novelai/');

  /// The checkpoint id as NovelAI's own tables spell it (`nai-diffusion-4-5-full`),
  /// which is what the quality-tag and undesired-content presets are keyed by.
  static String novelAiCheckpoint(String? model) =>
      (model ?? '').trim().substring('novelai/'.length);

  /// Samplers and noise schedules rout.my documents for these models. A stored
  /// value outside these lists is not sent: the documented defaults apply.
  static const novelAiSamplers = ['k_euler_ancestral', 'k_euler', 'k_dpmpp_2m'];
  static const novelAiNoiseSchedules = ['karras', 'native'];

  static String novelAiSampler(String? stored) =>
      novelAiSamplers.contains(stored) ? stored! : novelAiSamplers.first;

  static String novelAiNoiseSchedule(String? stored) =>
      novelAiNoiseSchedules.contains(stored)
      ? stored!
      : novelAiNoiseSchedules.first;

  /// Canvas per aspect ratio. NovelAI is trained near one megapixel and rout.my
  /// charges these models the same at any size, so every ratio gets about that
  /// area with both sides a multiple of 64.
  static const novelAiSizes = <String, String>{
    '1:1': '1024x1024',
    '2:3': '832x1216',
    '3:4': '896x1152',
    '4:5': '1024x1280',
    '5:4': '1280x1024',
    '4:3': '1152x896',
    '3:2': '1216x832',
    '9:16': '768x1344',
    '16:9': '1344x768',
    '21:9': '1600x704',
  };

  /// The documented `1024x1024` default covers a ratio that is not listed.
  static String novelAiSizeForAspect(String aspectRatio) =>
      novelAiSizes[aspectRatio] ?? '1024x1024';

  static const aspectRatios = [
    '1:1',
    '2:3',
    '3:2',
    '3:4',
    '4:3',
    '4:5',
    '5:4',
    '9:16',
    '16:9',
    '21:9',
  ];

  static const imageSizes = ['1K', '2K', '4K'];
  static const seedreamImageSizes = ['1K', '2K'];
}

class NaisteraConstants {
  /// Base of the public API. The generation route is `/api/generate`; the
  /// legacy `/prompt/api/img` route answers 405 Method Not Allowed.
  static const String baseUrl = 'https://naistera.org';

  static const models = [
    ('grok', 'Grok'),
    ('grok-pro', 'Grok Pro'),
    ('nano banana 2', 'Nano Banana 2'),
    ('novelai', 'NovelAI'),
  ];

  static const aspectRatios = ['1:1', '16:9', '9:16', '3:2', '2:3'];

  static const noRefModels = {'grok-pro', 'novelai'};

  /// Maps stored and retired model labels onto the ids the API accepts today,
  /// so a settings blob written by an older build keeps generating.
  ///
  /// An id that is not a known alias passes through untouched: since the
  /// catalog is loaded from `GET /api/models`, anything the API adds later
  /// must survive this, and rewriting it to `grok` would silently generate
  /// with the wrong model.
  static String normalizeModel(String? model) {
    return ImageNaisteraDestinations.normalizeModel(model);
  }

  static bool supportsReferences(String? model) =>
      !noRefModels.contains(normalizeModel(model));

  /// NovelAI models take the style as a plain prefix — the `[STYLE: ...]`
  /// wrapper reaches the sampler as literal tokens and poisons the image.
  static bool isNovelAIModel(String? model) => RegExp(
    r'^novelai(-|$)',
    caseSensitive: false,
  ).hasMatch((model ?? '').trim());
}

/// xAI Imagine (`https://api.x.ai`).
///
/// Ported from https://github.com/0xl0cal/sillyimages (`XAIProvider`):
/// `/v1/images/generations` without references, `/v1/images/edits` with them,
/// and a `quality` parameter only `grok-imagine-image-2.0` understands.
class XaiConstants {
  static const String defaultEndpoint = 'https://api.x.ai';

  /// Reference images accepted by one `/v1/images/edits` request.
  static const int maxReferences = 3;

  static const models = [
    ('grok-imagine-image-2.0', 'Grok Imagine Image 2.0'),
    ('grok-imagine-image', 'Grok Imagine Image'),
    ('grok-2-image', 'Grok 2 Image'),
  ];

  static const aspectRatios = [
    'auto',
    '1:1',
    '16:9',
    '9:16',
    '4:3',
    '3:4',
    '3:2',
    '2:3',
    '2:1',
    '1:2',
    '19.5:9',
    '9:19.5',
    '20:9',
    '9:20',
  ];

  static const resolutions = ['1k', '2k'];
  static const qualities = ['low', 'medium'];

  /// Only the Imagine image models round-trip reference images; `grok-2-image`
  /// is generation-only and 400s on `/v1/images/edits`.
  ///
  /// The upstream extension checks this too, but only to show or hide the
  /// reference rows — its collector still attaches references for every xAI
  /// model. Here the same predicate also drives [providerMaxReferences], so a
  /// generation-only model never reaches `/edits`.
  static bool supportsReferences(String? model) =>
      (model ?? '').toLowerCase().contains('grok-imagine-image');

  /// `quality` is rejected by every Imagine model except 2.0.
  static bool supportsQuality(String? model) =>
      (model ?? '').toLowerCase().contains('grok-imagine-image-2.0');

  static String normalizeAspectRatio(String? value) {
    final normalized = (value ?? '').trim();
    return aspectRatios.contains(normalized) ? normalized : '1:1';
  }

  static String normalizeResolution(String? value) =>
      (value ?? '').trim().toLowerCase() == '2k' ? '2k' : '1k';

  static String normalizeQuality(String? value) =>
      (value ?? '').trim().toLowerCase() == 'low' ? 'low' : 'medium';

  /// Strips a trailing `/v1` so the client can append its own paths.
  static String normalizeEndpoint(String? endpoint) {
    final trimmed = (endpoint ?? '').trim().replaceFirst(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return defaultEndpoint;
    return trimmed.replaceFirst(RegExp(r'/v1$', caseSensitive: false), '');
  }
}

class OpenAIConstants {
  static const sizes = ['1024x1024', '1792x1024', '1024x1792', '512x512'];
  static const qualities = ['standard', 'hd'];

  /// Aspect ratios offered in the UI; mapped to a concrete `size` per model
  /// family by [openAiAspectRatioToSize].
  static const aspectRatios = [
    '1:1',
    '16:9',
    '9:16',
    '3:2',
    '2:3',
    '4:3',
    '3:4',
  ];
}

class GeminiConstants {
  static const aspectRatios = [
    '1:1',
    '9:16',
    '16:9',
    '3:4',
    '4:3',
    '2:3',
    '3:2',
  ];
  static const imageSizes = ['1K', '2K', '4K'];
}

class OpenRouterConstants {
  static const String defaultEndpoint = 'https://openrouter.ai/api/v1';

  /// Shortlist shown in the model picker. Any other id can be typed in.
  static const models = [
    ('google/gemini-3.1-flash-image-preview', 'Gemini 3.1 Flash Image'),
    ('google/gemini-3-pro-image-preview', 'Gemini 3 Pro Image'),
    ('google/gemini-2.5-flash-image', 'Gemini 2.5 Flash Image'),
    ('black-forest-labs/flux-1.1-pro', 'FLUX 1.1 Pro'),
    ('black-forest-labs/flux-kontext-max', 'FLUX Kontext Max'),
  ];

  /// Presets OpenRouter maps to concrete sizes on their side. The extra
  /// 1:4 / 4:1 / 1:8 / 8:1 ratios are Gemini 3.1 Flash only.
  static const aspectRatios = [
    '1:1',
    '2:3',
    '3:2',
    '3:4',
    '4:3',
    '4:5',
    '5:4',
    '9:16',
    '16:9',
    '21:9',
  ];

  static const imageSizes = ['1K', '2K', '4K'];
}

class ElectronHubConstants {
  static const String defaultEndpoint = 'https://api.electronhub.ai';

  static const models = [
    ('gpt-image-1.5', 'GPT Image 1.5'),
    ('gpt-image-1', 'GPT Image 1'),
    ('gpt-image-1-mini', 'GPT Image 1 Mini'),
    ('flux-1-kontext-pro', 'FLUX.1 Kontext Pro'),
    ('flux-1-kontext-max', 'FLUX.1 Kontext Max'),
    ('dall-e-3', 'DALL·E 3'),
  ];

  static const sizes = OpenAIConstants.sizes;
  static const qualities = OpenAIConstants.qualities;
  static const aspectRatios = OpenAIConstants.aspectRatios;
}

/// NovelAI Image Generation (`POST {image base}/ai/generate-image`).
///
/// The image endpoints moved off `api.novelai.net`; the current base is
/// `https://image.novelai.net`, documented at
/// https://image.novelai.net/docs/index.html (spec at `docs/doc.json`).
/// Authentication is the NovelAI persistent token sent as `Authorization:
/// Bearer`. The response is a ZIP attachment holding the generated image(s)
/// (or JSON when `Accept: application/json` is sent). Every table below — model
/// ids, samplers, quality tags, undesired-content presets — mirrors the live
/// NovelAI web client, not a third-party wrapper.
class NovelAIConstants {
  static const String defaultEndpoint = 'https://image.novelai.net';

  static const String defaultModel = 'nai-diffusion-4-5-full';

  static const models = [
    ('nai-diffusion-5-full', 'NovelAI Diffusion V5 Full'),
    ('nai-diffusion-5-curated', 'NovelAI Diffusion V5 Curated'),
    ('nai-diffusion-4-5-full', 'NovelAI Diffusion V4.5 Full'),
    ('nai-diffusion-4-5-curated', 'NovelAI Diffusion V4.5 Curated'),
    ('nai-diffusion-4-full', 'NovelAI Diffusion V4 Full'),
    ('nai-diffusion-4-curated-preview', 'NovelAI Diffusion V4 Curated'),
    ('nai-diffusion-3', 'NovelAI Diffusion Anime V3'),
    ('nai-diffusion-furry-3', 'NovelAI Diffusion Furry V3'),
  ];

  static const samplers = [
    ('k_euler', 'Euler'),
    ('k_euler_ancestral', 'Euler Ancestral'),
    ('k_dpm_2', 'DPM2'),
    ('k_dpm_2_ancestral', 'DPM2 Ancestral'),
    ('k_dpmpp_2m', 'DPM++ 2M'),
    ('k_dpmpp_2s_ancestral', 'DPM++ 2S Ancestral'),
    ('k_dpmpp_sde', 'DPM++ SDE'),
    ('ddim', 'DDIM'),
  ];

  static const noiseSchedules = ['karras', 'exponential', 'polyexponential'];

  /// Size tiers and aspect ratios of the NovelAI image screen, with the
  /// dimensions the SillyTavern Inline Image Generation extension sends for
  /// them. The tier is derived from the configured `width` x `height`.
  /// (id, label)
  static const sizeTiers = [
    ('small', 'Small'),
    ('normal', 'Normal'),
    ('big', 'Big'),
  ];

  static const aspectRatios = ['1:1', '2:3', '3:2', '9:16', '16:9'];

  /// Tier id → aspect ratio → (width, height).
  static const _sizes = <String, Map<String, (int, int)>>{
    'small': {
      '1:1': (640, 640),
      '2:3': (512, 768),
      '3:2': (768, 512),
      '9:16': (448, 832),
      '16:9': (832, 448),
    },
    'normal': {
      '1:1': (1024, 1024),
      '2:3': (832, 1216),
      '3:2': (1216, 832),
      '9:16': (768, 1344),
      '16:9': (1344, 768),
    },
    'big': {
      '1:1': (1472, 1472),
      '2:3': (1024, 1536),
      '3:2': (1536, 1024),
      '9:16': (1088, 1920),
      '16:9': (1920, 1088),
    },
  };

  static const defaultSizeTier = 'normal';
  static const defaultAspectRatio = '2:3';

  /// The dimensions of a size tier and aspect ratio. An unknown pair gives the
  /// default one instead of a size NovelAI would reject.
  static (int, int) sizeFor(String tier, String aspect) =>
      _sizes[tier]?[aspect] ?? _sizes[defaultSizeTier]![defaultAspectRatio]!;

  /// The size tier of a configured resolution, or the default tier when the
  /// resolution is not one of [sizeFor].
  static String sizeTierFor(int width, int height) => _sizes.entries
      .firstWhere(
        (tier) => tier.value.containsValue((width, height)),
        orElse: () => const MapEntry(defaultSizeTier, {}),
      )
      .key;

  /// The aspect ratio of a configured resolution, or null when the resolution
  /// is not one of [sizeFor].
  static String? aspectRatioFor(int width, int height) {
    for (final tier in _sizes.values) {
      for (final entry in tier.entries) {
        if (entry.value == (width, height)) return entry.key;
      }
    }
    return null;
  }

  /// (id, label, wire index). The wire `ucPreset` is 0-3; the preset text is
  /// merged into `negative_prompt` by the client, matching the web UI. `none`
  /// is a UI-only choice: it sends index 0 but no preset text.
  static const ucPresets = [
    ('heavy', 'Heavy', 0),
    ('light', 'Light', 1),
    ('furry_focus', 'Furry Focus', 2),
    ('human_focus', 'Human Focus', 3),
  ];

  /// UI id for "no undesired-content preset".
  static const ucPresetNone = 'none';

  /// Quality-tag suffix appended to the positive prompt by `qualityToggle`.
  /// These are the exact strings the live web app's model table carries.
  static const _qualityTags = <String, String>{
    'nai-diffusion-5-full': 'very aesthetic, masterpiece, no text',
    'nai-diffusion-5-curated': 'very aesthetic, masterpiece, no text',
    'nai-diffusion-4-5-full': 'very aesthetic, masterpiece, no text',
    'nai-diffusion-4-5-curated':
        'very aesthetic, masterpiece, no text, -0.8::feet::, rating:general',
    'nai-diffusion-4-full': 'no text, best quality, very aesthetic, absurdres',
    'nai-diffusion-4-curated-preview':
        'rating:general, best quality, very aesthetic, absurdres',
    'nai-diffusion-3':
        'best quality, amazing quality, very aesthetic, absurdres',
    'nai-diffusion-furry-3': '{best quality}, {amazing quality}',
  };

  /// Quality tags for the selected model; unknown ids get the V5 standard set.
  static String qualityTagsFor(String? model) =>
      _qualityTags[normalizeModel(model)] ??
      'very aesthetic, masterpiece, no text';

  /// Appends the quality tags as a suffix, comma-separated — the web UI's
  /// "Add Quality Tags" behaviour.
  static String applyQualityTags(String prompt, String? model) {
    final suffix = qualityTagsFor(model);
    final text = prompt.trim();
    if (suffix.isEmpty) return text;
    return text.isEmpty ? suffix : '$text, $suffix';
  }

  // Undesired-content preset text, per model — the exact strings the live web
  // app's preset table carries (they match https://docs.novelai.net/image/
  // undesiredcontent). The automatic `nsfw` guard is added by
  // [resolveNegativePrompt], not baked in here.
  static const Map<String, String> _ucV5 = {
    'heavy':
        'lowres, artistic error, film grain, scan artifacts, worst quality, '
        'bad quality, jpeg artifacts, very displeasing, chromatic aberration, '
        'dithering, halftone, screentone, multiple views, logo, too many '
        'watermarks, negative space, blank page',
    'light':
        'lowres, bad hands, bad anatomy, artistic error, sepia, white haze, '
        'worst quality, very displeasing, jpeg artifacts, 0::ai-generated::',
    'furry_focus':
        '{worst quality}, distracting watermark, unfinished, bad quality, '
        '{widescreen}, upscale, {sequence}, {{grandfathered content}}, blurred '
        'foreground, chromatic aberration, sketch, everyone, [sketch '
        'background], simple, [flat colors], ych (character), outline, multiple '
        'scenes, [[horror (theme)]], comic',
    'human_focus':
        'lowres, artistic error, film grain, scan artifacts, worst quality, '
        'bad quality, jpeg artifacts, very displeasing, chromatic aberration, '
        'dithering, halftone, screentone, multiple views, logo, too many '
        'watermarks, negative space, blank page, @_@, mismatched pupils, '
        'glowing eyes, bad anatomy',
  };

  static const Map<String, String> _ucV45Full = {
    'heavy':
        'lowres, artistic error, film grain, scan artifacts, worst quality, '
        'bad quality, jpeg artifacts, very displeasing, chromatic aberration, '
        'dithering, halftone, screentone, multiple views, logo, too many '
        'watermarks, negative space, blank page',
    'light':
        'lowres, artistic error, scan artifacts, worst quality, bad quality, '
        'jpeg artifacts, multiple views, very displeasing, too many watermarks, '
        'negative space, blank page',
    'furry_focus':
        '{worst quality}, distracting watermark, unfinished, bad quality, '
        '{widescreen}, upscale, {sequence}, {{grandfathered content}}, blurred '
        'foreground, chromatic aberration, sketch, everyone, [sketch '
        'background], simple, [flat colors], ych (character), outline, multiple '
        'scenes, [[horror (theme)]], comic',
    'human_focus':
        'lowres, artistic error, film grain, scan artifacts, worst quality, '
        'bad quality, jpeg artifacts, very displeasing, chromatic aberration, '
        'dithering, halftone, screentone, multiple views, logo, too many '
        'watermarks, negative space, blank page, @_@, mismatched pupils, '
        'glowing eyes, bad anatomy',
  };

  static const Map<String, String> _ucV45Curated = {
    'heavy':
        'blurry, lowres, upscaled, artistic error, film grain, scan artifacts, '
        'worst quality, bad quality, jpeg artifacts, very displeasing, '
        'chromatic aberration, halftone, multiple views, logo, too many '
        'watermarks, negative space, blank page',
    'light':
        'blurry, lowres, upscaled, artistic error, scan artifacts, jpeg '
        'artifacts, logo, too many watermarks, negative space, blank page',
    'human_focus':
        'blurry, lowres, upscaled, artistic error, film grain, scan artifacts, '
        'bad anatomy, bad hands, worst quality, bad quality, jpeg artifacts, '
        'very displeasing, chromatic aberration, halftone, multiple views, '
        'logo, too many watermarks, @_@, mismatched pupils, glowing eyes, '
        'negative space, blank page',
  };

  static const Map<String, String> _ucV4Full = {
    'heavy':
        'blurry, lowres, error, film grain, scan artifacts, worst quality, '
        'bad quality, jpeg artifacts, very displeasing, chromatic aberration, '
        'multiple views, logo, too many watermarks, white blank page, blank page',
    'light':
        'blurry, lowres, error, worst quality, bad quality, jpeg artifacts, '
        'very displeasing, white blank page, blank page',
  };

  static const Map<String, String> _ucV4Curated = {
    'heavy':
        'blurry, lowres, error, film grain, scan artifacts, worst quality, '
        'bad quality, jpeg artifacts, very displeasing, chromatic aberration, '
        'logo, dated, signature, multiple views, gigantic breasts, white blank '
        'page, blank page',
    'light':
        'blurry, lowres, error, worst quality, bad quality, jpeg artifacts, '
        'very displeasing, logo, dated, signature, white blank page, blank page',
  };

  static const Map<String, String> _ucV3 = {
    'heavy':
        'lowres, {bad}, error, fewer, extra, missing, worst quality, jpeg '
        'artifacts, bad quality, watermark, unfinished, displeasing, chromatic '
        'aberration, signature, extra digits, artistic error, username, scan, '
        '[abstract]',
    'light':
        'lowres, jpeg artifacts, worst quality, watermark, blurry, very '
        'displeasing',
    'human_focus':
        'lowres, {bad}, error, fewer, extra, missing, worst quality, jpeg '
        'artifacts, bad quality, watermark, unfinished, displeasing, chromatic '
        'aberration, signature, extra digits, artistic error, username, scan, '
        '[abstract], bad anatomy, bad hands, @_@, mismatched pupils, '
        'heart-shaped pupils, glowing eyes',
  };

  static const Map<String, String> _ucFurryV3 = {
    'heavy':
        '{{worst quality}}, [displeasing], {unusual pupils}, guide lines, '
        '{{unfinished}}, {bad}, url, artist name, {{tall image}}, mosaic, '
        '{sketch page}, comic panel, impact (font), [dated], {logo}, ych, '
        '{what}, {where is your god now}, {distorted text}, repeated text, '
        '{floating head}, {1994}, {widescreen}, absolutely everyone, sequence, '
        '{compression artifacts}, hard translated, {cropped}, {commissioner '
        'name}, unknown text, high contrast',
    'light':
        '{worst quality}, guide lines, unfinished, bad, url, tall image, '
        'widescreen, compression artifacts, unknown text',
  };

  static const _ucPresetText = <String, Map<String, String>>{
    'nai-diffusion-5-full': _ucV5,
    'nai-diffusion-5-curated': _ucV5,
    'nai-diffusion-4-5-full': _ucV45Full,
    'nai-diffusion-4-5-curated': _ucV45Curated,
    'nai-diffusion-4-full': _ucV4Full,
    'nai-diffusion-4-curated-preview': _ucV4Curated,
    'nai-diffusion-3': _ucV3,
    'nai-diffusion-furry-3': _ucFurryV3,
  };

  /// Preset text for a model and UI preset id, or an empty string when the
  /// model has no such preset (or `none` is selected).
  static String ucPresetText(String? model, String? id) {
    final key = (id ?? '').trim();
    if (key.isEmpty || key == ucPresetNone) return '';
    return _ucPresetText[normalizeModel(model)]?[key] ?? '';
  }

  /// The user's own negative prompt plus the `negative_prompt` an image tag
  /// carried. The undesired-content preset is added by
  /// [resolveNegativePrompt], not here.
  static String withInstructionNegative(
    String userNegative,
    String? instructionNegative,
  ) {
    final parts = [
      userNegative.trim(),
      (instructionNegative ?? '').trim(),
    ].where((part) => part.isNotEmpty);
    return parts.isEmpty ? '' : parts.join(', ');
  }

  /// The final negative prompt, following the web UI: the selected preset is
  /// prepended to the user's own text, and non-curated models also get an
  /// `nsfw, ` guard unless the user already wrote it.
  static String resolveNegativePrompt({
    required String? model,
    required String presetId,
    required String userNegative,
  }) {
    final preset = ucPresetText(model, presetId);
    final user = userNegative.trim();
    var result = preset;
    if (user.isNotEmpty) {
      result = preset.isEmpty ? user : '$preset, $user';
    }
    if (preset.isNotEmpty &&
        !_skipsNsfwGuard(model) &&
        !user.toLowerCase().contains('nsfw')) {
      result = 'nsfw, $result';
    }
    return result;
  }

  /// Curated (and safe/custom) models never receive the automatic `nsfw` guard.
  static bool _skipsNsfwGuard(String? model) =>
      normalizeModel(model).toLowerCase().contains('curated');

  /// Character Reference (Director Tools) images accepted per request. The
  /// feature exists only on the V4.5 family.
  static const int maxReferences = 4;

  /// The canvas a Director Tools reference has to be padded onto, chosen by the
  /// source orientation. The API accepts only these three sizes with the image
  /// fitted and black-padded (`image.RequestParameters.director_reference_images`
  /// in the image OpenAPI spec); any other size is rejected with a 400.
  static (int, int) referenceCanvas(int width, int height) {
    if (width > height) return (1536, 1024);
    if (height > width) return (1024, 1536);
    return (1472, 1472);
  }

  /// Maps a per-tag aspect ratio onto the [tier] resolution, or null when the
  /// ratio has no equivalent — the configured resolution is then used.
  ///
  /// The five [aspectRatios] take their exact dimensions; wider and taller
  /// ratios keep the nearest portrait / landscape size of the tier.
  static (int, int)? sizeForAspect(
    String? aspect, {
    String tier = defaultSizeTier,
  }) {
    final ratio = (aspect ?? '').trim();
    final sizes = _sizes[tier] ?? _sizes[defaultSizeTier]!;
    final exact = sizes[ratio];
    if (exact != null) return exact;
    final portrait = sizes['2:3']!;
    final landscape = sizes['3:2']!;
    switch (ratio) {
      case '3:4':
      case '1:2':
      case '10:24':
        return portrait;
      case '4:3':
      case '2:1':
      case '24:10':
        return landscape;
      default:
        return null;
    }
  }

  static String normalizeModel(String? model) {
    final trimmed = (model ?? '').trim();
    return trimmed.isEmpty ? defaultModel : trimmed;
  }

  static String normalizeEndpoint(String? endpoint) {
    final trimmed = (endpoint ?? '').trim().replaceFirst(RegExp(r'/+$'), '');
    return trimmed.isEmpty ? defaultEndpoint : trimmed;
  }

  /// V4 / V4.5 / V5 models take the structured `v4_prompt` instead of a plain
  /// `prompt` field.
  static bool isV4(String? model) {
    final id = normalizeModel(model).toLowerCase();
    return id.contains('nai-diffusion-4') || id.contains('nai-diffusion-5');
  }

  static bool isV5(String? model) =>
      normalizeModel(model).toLowerCase().contains('nai-diffusion-5');

  /// Director Tools character references are V4.5 only.
  static bool supportsReferences(String? model) =>
      normalizeModel(model).toLowerCase().contains('nai-diffusion-4-5');

  /// Integer sent as `ucPreset`; unknown ids fall back to `light`.
  static int ucPresetIndex(String? id) {
    final key = (id ?? '').trim();
    for (final (presetId, _, index) in ucPresets) {
      if (presetId == key) return index;
    }
    // `none` and unknown ids send 0, the value the web UI uses when no preset
    // is chosen. The actual text is driven by the merged negative prompt.
    return 0;
  }
}

/// AUTOMATIC1111 / Forge / reForge (`/sdapi/v1/txt2img`).
class A1111Constants {
  static const String defaultEndpoint = 'http://127.0.0.1:7860';

  static const samplers = [
    'Euler a',
    'Euler',
    'LMS',
    'Heun',
    'DPM2',
    'DPM2 a',
    'DPM++ 2S a',
    'DPM++ 2M',
    'DPM++ SDE',
    'DPM++ 2M SDE',
    'DDIM',
    'PLMS',
    'UniPC',
    'LCM',
    'Restart',
  ];

  static const schedulers = [
    'Automatic',
    'Karras',
    'Exponential',
    'SGM Uniform',
    'Simple',
    'Normal',
    'DDIM',
    'Beta',
  ];

  /// (id, width, height, label)
  static const resolutionPresets = [
    ('512x512', 512, 512, '512x512 (1:1, SD 1.5)'),
    ('768x512', 768, 512, '768x512 (3:2, SD 1.5)'),
    ('512x768', 512, 768, '512x768 (2:3, SD 1.5)'),
    ('960x540', 960, 540, '960x540 (16:9)'),
    ('540x960', 540, 960, '540x960 (9:16)'),
    ('1024x1024', 1024, 1024, '1024x1024 (1:1, SDXL)'),
    ('1152x896', 1152, 896, '1152x896 (9:7, SDXL)'),
    ('896x1152', 896, 1152, '896x1152 (7:9, SDXL)'),
    ('1216x832', 1216, 832, '1216x832 (19:13, SDXL)'),
    ('832x1216', 832, 1216, '832x1216 (13:19, SDXL)'),
    ('1344x768', 1344, 768, '1344x768 (4:3, SDXL)'),
    ('768x1344', 768, 1344, '768x1344 (3:4, SDXL)'),
    ('1536x640', 1536, 640, '1536x640 (24:10, SDXL)'),
    ('640x1536', 640, 1536, '640x1536 (10:24, SDXL)'),
    ('1920x1088', 1920, 1088, '1920x1088 (16:9, 1080p)'),
    ('1088x1920', 1088, 1920, '1088x1920 (9:16, 1080p)'),
  ];
}

/// ComfyUI (`/prompt` → `/history/{id}` → `/view`).
///
/// ComfyUI has no fixed request shape: the user supplies an API-format workflow
/// whose string tokens (`%prompt%`, `%steps%`, `%scale%`, …) are substituted per
/// request. The built-in [defaultWorkflow] uses standard ComfyUI nodes to
/// generate one text-to-image result with the selected checkpoint.
class ComfyUiConstants {
  static const String defaultEndpoint = 'http://127.0.0.1:8188';

  static const String defaultNegativePrompt = '';

  static const String defaultSampler = 'DDIM';
  static const String defaultScheduler = 'normal';

  static const int defaultSteps = 20;
  static const double defaultCfgScale = 7;
  static const double defaultDenoise = 1;
  static const int defaultClipSkip = 1;
  static const int defaultWidth = 512;
  static const int defaultHeight = 512;

  /// Placeholders substituted into the workflow before it is sent. Mirrors the
  /// replacement set of SillyTavern's `generateComfyImageCommon`.
  static const List<String> placeholders = [
    'prompt',
    'negative_prompt',
    'seed',
    'denoise',
    'clip_skip',
    'model',
    'vae',
    'sampler',
    'scheduler',
    'steps',
    'scale',
    'width',
    'height',
  ];

  /// A minimal text-to-image graph assembled from ComfyUI's standard nodes.
  /// CLIPSetLastLayer applies the configured clip-skip value to both prompts.
  static const String defaultWorkflow = r'''
{
  "10": {"class_type": "CheckpointLoaderSimple", "inputs": {"ckpt_name": "%model%"}},
  "11": {"class_type": "CLIPSetLastLayer", "inputs": {"clip": ["10", 1], "stop_at_clip_layer": "%clip_skip%"}},
  "12": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["11", 0], "text": "%prompt%"}},
  "13": {"class_type": "CLIPTextEncode", "inputs": {"clip": ["11", 0], "text": "%negative_prompt%"}},
  "14": {"class_type": "EmptyLatentImage", "inputs": {"width": "%width%", "height": "%height%", "batch_size": 1}},
  "15": {"class_type": "KSampler", "inputs": {"model": ["10", 0], "positive": ["12", 0], "negative": ["13", 0], "latent_image": ["14", 0], "seed": "%seed%", "steps": "%steps%", "cfg": "%scale%", "sampler_name": "%sampler%", "scheduler": "%scheduler%", "denoise": "%denoise%"}},
  "16": {"class_type": "VAEDecode", "inputs": {"samples": ["15", 0], "vae": ["10", 2]}},
  "17": {"class_type": "SaveImage", "inputs": {"images": ["16", 0], "filename_prefix": "Astoria"}}
}
''';
}
