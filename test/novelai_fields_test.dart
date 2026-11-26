import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/credentials/image_novelai_destinations.dart';
import 'package:glaze_flutter/core/credentials/secret_redactor.dart';
import 'package:glaze_flutter/features/image_gen/image_gen_models.dart';
import 'package:glaze_flutter/features/image_gen/widgets/novelai_fields.dart';
import 'package:glaze_flutter/shared/widgets/menu_group.dart';

typedef _Opened = ({
  List<String> items,
  List<String> labels,
  List<bool> selected,
  void Function(String value) select,
});

/// Builds the NovelAI rows and records every options sheet the rows open.
({_Opened Function(String title) opened, ImageGenSettings? Function() update})
_build(ImageGenSettings settings) {
  final sheets = <String, _Opened>{};
  ImageGenSettings? update;
  final rows = buildNovelAiModelFields(
    settings,
    isFetching: false,
    onFetchModels: () {},
    onUpdate: (value) => update = value,
    showOptions:
        <T>({
          required title,
          required items,
          required labelBuilder,
          required isSelected,
          required onSelected,
        }) {
          sheets[title] = (
            items: items.cast<String>(),
            labels: [for (final item in items) labelBuilder(item)],
            selected: [for (final item in items) isSelected(item)],
            select: (value) => onSelected(value as T),
          );
        },
  );
  for (final label in ['Resolution', 'Aspect Ratio']) {
    rows
        .whereType<MenuSelectorItem>()
        .firstWhere((row) => row.label == label)
        .onTap();
  }
  return (opened: (title) => sheets[title]!, update: () => update);
}

MenuSelectorItem _row(List<Widget> fields, String label) => fields
    .whereType<MenuSelectorItem>()
    .firstWhere((row) => row.label == label);

void _showNothing<T>({
  required String title,
  required List<T> items,
  required String Function(T) labelBuilder,
  required bool Function(T) isSelected,
  required void Function(T) onSelected,
}) {}

void main() {
  group('NovelAI resolution rows', () {
    test(
      'offer size tiers and aspect ratios with the dimensions they send',
      () {
        final built = _build(const ImageGenSettings());

        final size = built.opened('Resolution');
        expect(size.items, ['small', 'normal', 'big']);
        expect(size.labels, [
          'Small (512x768)',
          'Normal (832x1216)',
          'Big (1024x1536)',
        ]);
        expect(size.selected, [false, true, false]);

        final aspect = built.opened('Aspect Ratio');
        expect(aspect.items, NovelAIConstants.aspectRatios);
        expect(aspect.labels.last, '16:9 (1344x768)');
        expect(aspect.selected, [false, true, false, false, false]);
      },
    );

    test('show the selected size and name a custom one', () {
      final rows = buildNovelAiModelFields(
        const ImageGenSettings(
          novelai: NovelAIImageSettings(width: 448, height: 832),
        ),
        isFetching: false,
        onFetchModels: () {},
        onUpdate: (_) {},
        showOptions: _showNothing,
      );
      expect(_row(rows, 'Resolution').currentValue, 'Small (448x832)');
      expect(_row(rows, 'Aspect Ratio').currentValue, '9:16 (448x832)');

      final custom = buildNovelAiModelFields(
        const ImageGenSettings(
          novelai: NovelAIImageSettings(width: 1000, height: 1000),
        ),
        isFetching: false,
        onFetchModels: () {},
        onUpdate: (_) {},
        showOptions: _showNothing,
      );
      expect(_row(custom, 'Resolution').currentValue, 'Custom (1000x1000)');
      expect(_row(custom, 'Aspect Ratio').currentValue, 'Custom (1000x1000)');
    });

    test('a tier keeps the aspect ratio and an aspect keeps the tier', () {
      final built = _build(const ImageGenSettings());

      built.opened('Resolution').select('small');
      expect(
        (built.update()!.novelai.width, built.update()!.novelai.height),
        (512, 768),
      );

      final small = _build(
        const ImageGenSettings(
          novelai: NovelAIImageSettings(width: 512, height: 768),
        ),
      );
      small.opened('Aspect Ratio').select('9:16');
      expect(
        (small.update()!.novelai.width, small.update()!.novelai.height),
        (448, 832),
      );

      final custom = _build(
        const ImageGenSettings(
          novelai: NovelAIImageSettings(width: 1000, height: 1000),
        ),
      );
      custom.opened('Resolution').select('big');
      expect(
        (custom.update()!.novelai.width, custom.update()!.novelai.height),
        (1024, 1536),
      );
    });

    test('every option label is public under the NovelAI text guard', () {
      final built = _build(const ImageGenSettings());
      final guard = ImageNovelAiDestinations.knownSecretFreeValue;
      for (final title in ['Resolution', 'Aspect Ratio']) {
        for (final label in built.opened(title).labels) {
          expect(guard(SecretRedactor(), label), isTrue, reason: label);
        }
      }
    });
  });

  group('public text guard', () {
    final guard = ImageNovelAiDestinations.knownSecretFreeValue;

    test('accepts labels that are merely not ASCII', () {
      final redactor = SecretRedactor();
      for (final label in [
        'Portrait \u00b7 832x1216',
        'café',
        'Квадрат · 1024x1024',
        'Square + test',
      ]) {
        expect(guard(redactor, label), isTrue, reason: label);
      }
    });

    test(
      'still rejects a known secret, with or without non-ASCII around it',
      () {
        final redactor = SecretRedactor(
          knownSecrets: const ['SYNTHETIC_LABEL'],
        );
        expect(guard(redactor, 'SYNTHETIC_LABEL'), isFalse);
        expect(guard(redactor, 'Квадрат · SYNTHETIC_LABEL'), isFalse);
      },
    );

    test('reads a plus as the space it becomes in a query', () {
      final redactor = SecretRedactor(knownSecrets: const ['two words']);
      expect(guard(redactor, 'two+words'), isFalse);
      expect(guard(redactor, 'two words'), isFalse);
      expect(guard(SecretRedactor(), 'two+words'), isTrue);
    });
  });
}
