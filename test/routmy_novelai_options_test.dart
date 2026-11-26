import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/image_gen/image_gen_capabilities.dart';
import 'package:glaze_flutter/features/image_gen/image_gen_models.dart';
import 'package:glaze_flutter/features/image_gen/services/routmy_novelai_options.dart';

void main() {
  const checkpoint = 'nai-diffusion-4-5-full';

  group('RoutMyConstants NovelAI', () {
    test('recognizes the family and strips its prefix', () {
      expect(
        RoutMyConstants.isNovelAiModel('novelai/nai-diffusion-4-5-full'),
        isTrue,
      );
      expect(
        RoutMyConstants.isNovelAiModel(' NovelAI/nai-diffusion-5-full '),
        isTrue,
      );
      expect(
        RoutMyConstants.isNovelAiModel('google/gemini-3-pro-image'),
        isFalse,
      );
      expect(RoutMyConstants.isNovelAiModel(null), isFalse);
      expect(
        RoutMyConstants.novelAiCheckpoint('novelai/nai-diffusion-4-5-full'),
        checkpoint,
      );
    });

    test('every offered ratio maps to a documented canvas', () {
      for (final ratio in RoutMyConstants.aspectRatios) {
        final size = RoutMyConstants.novelAiSizeForAspect(ratio);
        final [width, height] = size.split('x').map(int.parse).toList();
        expect(width % 64, 0, reason: ratio);
        expect(height % 64, 0, reason: ratio);
        // About one megapixel, always under the documented ~2.3 MP ceiling.
        final area = width * height;
        expect(area, greaterThan(900_000), reason: ratio);
        expect(area, lessThan(2_300_000), reason: ratio);
        final [a, b] = ratio.split(':').map(int.parse).toList();
        expect((width / height) / (a / b), closeTo(1, 0.04), reason: ratio);
      }
      expect(RoutMyConstants.novelAiSizeForAspect('3:7'), '1024x1024');
    });

    test(
      'undocumented samplers and schedules fall back to the documented defaults',
      () {
        expect(RoutMyConstants.novelAiSampler('k_euler'), 'k_euler');
        expect(RoutMyConstants.novelAiSampler('k_dpm_2'), 'k_euler_ancestral');
        expect(RoutMyConstants.novelAiNoiseSchedule('native'), 'native');
        expect(
          RoutMyConstants.novelAiNoiseSchedule('polyexponential'),
          'karras',
        );
      },
    );
  });

  group('RoutmyNovelAiOptions', () {
    test(
      'resolves the preset and joins the tag negative after the user text',
      () {
        final options = RoutmyNovelAiOptions.fromNovelAi(
          const NovelAIImageSettings(
            negativePrompt: 'blurry',
            sampler: 'k_euler',
            noiseSchedule: 'native',
            seed: 4242,
            cfgRescale: 0.3,
          ),
          checkpoint: checkpoint,
          instructionNegativePrompt: ' watermark ',
        );

        // Light preset of the same checkpoint, with the web UI's non-curated
        // guard, then the user's text, then the tag's.
        expect(
          options.negativePrompt,
          startsWith('nsfw, lowres, artistic error, scan artifacts, worst '),
        );
        expect(options.negativePrompt, endsWith('blurry, watermark'));
        expect(options.sampler, 'k_euler');
        expect(options.noiseSchedule, 'native');
        expect(options.seed, 4242);
        expect(options.cfgRescale, 0.3);

        final body = options.requestBody(
          model: 'novelai/nai-diffusion-4-5-full',
          prompt: '1girl, solo',
          aspectRatio: '2:3',
        );
        expect(body, {
          'model': 'novelai/nai-diffusion-4-5-full',
          'prompt': '1girl, solo',
          'n': 1,
          'size': '832x1216',
          'negative_prompt': options.negativePrompt,
          'seed': 4242,
          'steps': 28,
          'scale': 5.0,
          'sampler': 'k_euler',
          'cfg_rescale': 0.3,
          'noise_schedule': 'native',
        });
      },
    );

    test('a curated checkpoint gets its preset without the guard', () {
      final options = RoutmyNovelAiOptions.fromNovelAi(
        const NovelAIImageSettings(ucPreset: 'light'),
        checkpoint: 'nai-diffusion-4-5-curated',
      );

      expect(options.negativePrompt, startsWith('blurry, lowres, upscaled'));
    });

    test('no preset, no user text and no tag text leaves the negative out', () {
      final options = RoutmyNovelAiOptions.fromNovelAi(
        const NovelAIImageSettings(ucPreset: NovelAIConstants.ucPresetNone),
        checkpoint: checkpoint,
      );

      expect(options.negativePrompt, isEmpty);
      expect(
        options.requestBody(model: 'm', prompt: 'p', aspectRatio: '1:1'),
        isNot(contains('negative_prompt')),
      );
      // A negative seed means "pick one": rout.my chooses it.
      expect(
        options.requestBody(model: 'm', prompt: 'p', aspectRatio: '1:1'),
        isNot(contains('seed')),
      );
    });

    test('the tag negative alone is enough to send a negative prompt', () {
      final options = RoutmyNovelAiOptions.fromNovelAi(
        const NovelAIImageSettings(ucPreset: NovelAIConstants.ucPresetNone),
        checkpoint: checkpoint,
        instructionNegativePrompt: 'comic, multiple views',
      );

      expect(options.negativePrompt, 'comic, multiple views');
    });

    test(
      'an unknown checkpoint gets no preset and the standard quality tags',
      () {
        final options = RoutmyNovelAiOptions.fromNovelAi(
          const NovelAIImageSettings(),
          checkpoint: 'nai-diffusion-6',
        );

        expect(options.negativePrompt, isEmpty);
        expect(
          RoutmyNovelAiOptions.positivePrompt(
            '1boy',
            checkpoint: 'nai-diffusion-6',
            qualityToggle: true,
          ),
          '1boy, very aesthetic, masterpiece, no text',
        );
      },
    );

    test('quality tags follow the switch and are trimmed when off', () {
      expect(
        RoutmyNovelAiOptions.positivePrompt(
          ' 1girl, solo ',
          checkpoint: checkpoint,
          qualityToggle: false,
        ),
        '1girl, solo',
      );
      expect(
        RoutmyNovelAiOptions.positivePrompt(
          '1girl, solo',
          checkpoint: 'nai-diffusion-4-full',
          qualityToggle: true,
        ),
        '1girl, solo, no text, best quality, very aesthetic, absurdres',
      );
    });

    test('sampling values stay inside the documented ranges', () {
      const options = RoutmyNovelAiOptions(
        steps: 0,
        scale: 99,
        cfgRescale: 4,
        sampler: 'k_euler',
      );
      final body = options.requestBody(
        model: 'm',
        prompt: 'p',
        aspectRatio: '1:1',
      );

      expect(body['steps'], 1);
      expect(body['scale'], 10.0);
      expect(body['cfg_rescale'], 1.0);
    });
  });

  group('rout.my NovelAI references', () {
    test('stay gated off even when the catalog advertises edits', () {
      const settings = ImageGenSettings(
        apiType: ImageGenApiType.routmy,
        routmyModel: 'novelai/nai-diffusion-4-5-full',
        routmyModels: [
          RoutmyModelInfo(
            id: 'novelai/nai-diffusion-4-5-full',
            supportsEdits: true,
          ),
        ],
      );

      expect(settings.routmySupportsReferences, isFalse);
      expect(providerMaxReferences(settings), 0);
    });
  });
}
