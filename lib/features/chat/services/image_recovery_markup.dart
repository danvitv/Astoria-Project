import 'dart:convert';

import '../../../core/constants/image_gen_patterns.dart';
import '../../image_gen/services/image_tag_markup.dart';

/// Pure markup rewrites for interrupted generations and recovered images.
abstract final class ImageRecoveryMarkup {
  static String cleanStuckImgGenTags(String text) {
    if (!ImgGenPatterns.imgGenRegex.hasMatch(text) &&
        !ImgGenPatterns.htmlIigTagRegex.hasMatch(text) &&
        !ImgGenPatterns.htmlIigTagDoubleRegex.hasMatch(text) &&
        !ImgGenPatterns.imgSrcGenRegex.hasMatch(text)) {
      return text;
    }
    var result = text;
    result = result.replaceAll(
      ImgGenPatterns.imgSrcGenRegex,
      '[IMG:ERROR:${jsonEncode({'error': 'Generation interrupted'})}]',
    );
    // Only elements still waiting for a picture; the same element with an
    // image in its `src` is a finished block, which an interrupted generation
    // must never turn into an error card.
    String interrupted(Match m) {
      if (!ImgGenPatterns.isPendingIigElement(m.group(0)!)) return m.group(0)!;
      final errorJson = jsonEncode({
        'error': 'Generation interrupted',
        'instruction': m.group(1) ?? '',
      });
      return '[IMG:ERROR:$errorJson]';
    }

    result = result.replaceAllMapped(
      ImgGenPatterns.htmlIigTagRegex,
      interrupted,
    );
    result = result.replaceAllMapped(
      ImgGenPatterns.htmlIigTagDoubleRegex,
      interrupted,
    );
    result = result.replaceAllMapped(ImgGenPatterns.imgGenRegex, (m) {
      final instruction = m.group(1) ?? '';
      final errorJson = instruction.isNotEmpty
          ? jsonEncode({
              'error': 'Generation interrupted',
              'instruction': instruction,
            })
          : jsonEncode({'error': 'Generation interrupted'});
      return '[IMG:ERROR:$errorJson]';
    });
    return result;
  }

  static String replaceFirstImgErrorOrGen(String text, String resultPath) {
    final replacement = ImageTagMarkup.encodeResultElement(
      ImageBlockPayload(paths: [resultPath]),
    );
    if (ImgGenPatterns.imgErrorRegex.hasMatch(text)) {
      return text.replaceFirst(ImgGenPatterns.imgErrorRegex, replacement);
    }
    if (ImgGenPatterns.imgGenHtmlRegex.hasMatch(text)) {
      return text.replaceFirst(ImgGenPatterns.imgGenHtmlRegex, replacement);
    }
    if (text.contains('[IMG:GEN]')) {
      return text.replaceFirst('[IMG:GEN]', replacement);
    }
    if (ImgGenPatterns.imgGenRegex.hasMatch(text)) {
      return text.replaceFirst(ImgGenPatterns.imgGenRegex, replacement);
    }
    return text;
  }
}
