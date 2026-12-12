import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../../core/credentials/image_openrouter_destinations.dart';
import '../../../core/credentials/image_xai_destinations.dart';
import '../image_gen_constants.dart';
import 'image_gen_http.dart';

/// xAI Imagine images API.
///
/// Ported from https://github.com/0xl0cal/sillyimages (`XAIProvider`): without
/// references the request goes to `/v1/images/generations`, with them to
/// `/v1/images/edits` — both JSON, unlike the OpenAI multipart `/edits`. One
/// reference travels in `image`, two or three in `images`, each as
/// `{type: 'image_url', url: <data URL>}`.
class XaiImageProvider {
  XaiImageProvider({
    this.baseUrl = XaiConstants.defaultEndpoint,
    ImageGenHttp? http,
  }) : _http = http ?? ImageGenHttp();

  final ImageGenHttp _http;
  final String baseUrl;

  Future<Uint8List> generate({
    required String apiKey,
    required String model,
    required String prompt,
    required String aspectRatio,
    required String resolution,
    required String quality,
    List<Map<String, String>>? references,
    CancelToken? cancelToken,
    void Function()? checkCurrent,
    bool Function(String)? isPublicValue,
    void Function(String url, int referenceCount)? onRequest,
  }) async {
    final destinations = ImageXaiDestinations(baseUrl);
    void check() {
      checkCurrent?.call();
      if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    }

    final refs = XaiConstants.supportsReferences(model)
        ? (references ?? const <Map<String, String>>[])
              .where((ref) => (ref['image'] ?? '').isNotEmpty)
              .take(XaiConstants.maxReferences)
              .toList()
        : const <Map<String, String>>[];

    final body = <String, dynamic>{
      'model': model,
      'prompt': prompt,
      'n': 1,
      'response_format': 'b64_json',
      'aspect_ratio': XaiConstants.normalizeAspectRatio(aspectRatio),
      'resolution': XaiConstants.normalizeResolution(resolution),
      if (XaiConstants.supportsQuality(model))
        'quality': XaiConstants.normalizeQuality(quality),
    };

    if (refs.length == 1) {
      body['image'] = _imageInput(refs.first);
    } else if (refs.length > 1) {
      body['images'] = refs.map(_imageInput).toList();
    }

    final url = refs.isEmpty ? destinations.generations : destinations.edits;
    check();
    bool public(String value) => isPublicValue?.call(value) ?? true;
    if (!refs.every((ref) => _imageInput(ref).values.every(public))) {
      throw StateError('xAI image reference unavailable');
    }
    onRequest?.call(url, refs.length);
    check();
    final json = await _http.post(
      url: url,
      apiKey: apiKey,
      body: body,
      cancelToken: cancelToken,
      followRedirects: false,
      checkXaiDispatch: check,
    );
    check();
    final bytes = await _extractImage(json, (url) {
      check();
      ImageOpenRouterDestinations.validateDownload(url);
      if (isPublicValue?.call(url) == false) {
        throw StateError('xAI image download unavailable');
      }
      // Use the separate unauthenticated client. Redirects must not turn the
      // validated response URL into an unchecked outbound destination.
      return ImageGenHttp.downloadImage(
        url,
        cancelToken: cancelToken,
        followRedirects: false,
      );
    });
    check();
    return bytes;
  }

  /// The collector hands over bare base64 plus the mime it read off the file;
  /// xAI wants a full data URL.
  static Map<String, String> _imageInput(Map<String, String> reference) {
    final image = reference['image'] ?? '';
    final mime = reference['mime'] ?? 'image/png';
    return {
      'type': 'image_url',
      'url': image.startsWith('data:') ? image : 'data:$mime;base64,$image',
    };
  }

  Future<Uint8List> _extractImage(
    Map<String, dynamic> json,
    Future<Uint8List> Function(String) download,
  ) async {
    final data = json['data'];
    if (data is List) {
      for (final item in data) {
        if (item is! Map) continue;
        final entry = Map<String, dynamic>.from(item);
        final b64 = entry['b64_json'] as String?;
        if (b64 != null && b64.isNotEmpty) {
          return ImageGenHttp.base64ToBytes(
            ImageGenHttp.stripBase64Prefix(b64),
          );
        }
        final url = entry['url'] as String?;
        if (url != null && url.isNotEmpty) {
          return download(url);
        }
      }
    }
    final url = json['url'];
    if (url is String && url.isNotEmpty) {
      return download(url);
    }
    throw Exception('No b64_json or url in xAI image response');
  }
}
