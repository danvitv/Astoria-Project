import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../utils/error_format.dart';
import '../converters/reasoning_effort.dart';
import '../converters/structured_response.dart';
import '../provider_token_usage.dart';
import 'chat_stream_exception.dart';
import 'chat_transport.dart';
import 'chat_transport_completion_metadata.dart';
import 'chat_transport_request.dart';
import 'endpoint_normalizer.dart';
import 'endpoint_resolution_cache.dart';
import 'extra_request_parameters.dart';
import 'llm_protocol.dart';

/// OpenAI Chat Completions transport. Also handles any OpenAI-compatible
/// custom endpoint (LM Studio, Koboldcpp, vLLM, OpenRouter-as-custom, etc.).
///
/// This is the exact behavior the legacy `SseClient` had — the class is the
/// canonical home for that logic; `SseClient` is now a thin compatibility
/// shim that delegates here.
class OpenAiChatTransport implements ChatTransport {
  final Dio _dio;
  final String _protocol;

  /// Number of automatic retries on HTTP 408 (Request Timeout) — common on
  /// mobile networks where the upload is too slow for the provider.
  static const int _maxRetries = 1;

  /// Extra headers merged into every HTTP request. Used by
  /// `OpenRouterChatTransport` to inject `HTTP-Referer` and `X-Title`.
  final Map<String, String> _extraHeaders;
  final bool retryHttp408;

  OpenAiChatTransport({
    Dio? dio,
    Map<String, String>? extraHeaders,
    this._protocol = LlmProtocol.openai,
    this.retryHttp408 = true,
  }) : _dio =
           dio ??
           Dio(
             BaseOptions(
               connectTimeout: const Duration(seconds: 30),
               sendTimeout: const Duration(seconds: 60),
               receiveTimeout: const Duration(seconds: 120),
             ),
           ),
       _extraHeaders = extraHeaders ?? const {};

  static const String _modelsRoute = '/models';

  static String normalizeEndpoint(String endpoint) =>
      EndpointNormalizer.baseUrl(endpoint);

  static String buildChatUrl(String endpoint) =>
      EndpointNormalizer.chatCompletionsUrl(endpoint);

  @override
  Future<void> stream({
    required ChatTransportRequest request,
    CancelToken? cancelToken,
    ChatTransportOnUpdate? onUpdate,
    ChatTransportOnComplete? onComplete,
    ChatTransportOnError? onError,
  }) async {
    if (request.apiKey.isEmpty) {
      onError?.call(Exception('API key is empty'));
      return;
    }
    final url = request.endpoint.trim();
    final uri = Uri.tryParse(url);
    if (url.isEmpty ||
        uri == null ||
        !uri.hasAuthority ||
        (uri.scheme != 'http' && uri.scheme != 'https')) {
      onError?.call(Exception('Endpoint is empty or not a valid URL'));
      return;
    }

    final Map<String, dynamic> body;
    try {
      body = buildBody(request, protocol: _protocol);
    } catch (e) {
      onError?.call(e);
      return;
    }

    try {
      await _send(
        url: url,
        request: request,
        body: body,
        cancelToken: cancelToken,
        onUpdate: onUpdate,
        onComplete: onComplete,
      );
    } on DioException catch (e) {
      onError?.call(await decodeStreamingError(e));
    } catch (e) {
      onError?.call(e);
    }
  }

  /// One POST against [url], with the 408 retry that slow mobile uploads need.
  Future<void> _send({
    required String url,
    required ChatTransportRequest request,
    required Map<String, dynamic> body,
    required CancelToken? cancelToken,
    required ChatTransportOnUpdate? onUpdate,
    required ChatTransportOnComplete? onComplete,
  }) async {
    final omitReasoning =
        !(request.showNativeReasoning ?? !request.omitReasoning);

    // Structured output is unwrapped from a complete JSON object, so it runs
    // one-shot regardless of the stream flag.
    final oneShot = !request.stream || request.responseJsonSchema != null;

    for (var attempt = 0; attempt <= _maxRetries; attempt++) {
      try {
        if (oneShot) {
          await _oneShotResponse(
            url,
            request.apiKey,
            body,
            cancelToken,
            onComplete,
            omitReasoning: omitReasoning,
            receiveTimeoutMs: request.receiveTimeoutMs,
            unwrapStructured: request.responseJsonSchema != null,
            completionMetadataSink: request.completionMetadataSink,
          );
        } else {
          await _streamResponse(
            url,
            request.apiKey,
            body,
            cancelToken,
            onUpdate,
            onComplete,
            omitReasoning: omitReasoning,
            receiveTimeoutMs: request.receiveTimeoutMs,
            completionMetadataSink: request.completionMetadataSink,
          );
        }
        return;
      } on DioException catch (e) {
        if (retryHttp408 &&
            attempt < _maxRetries &&
            e.response?.statusCode == 408 &&
            cancelToken?.isCancelled != true) {
          debugPrint(
            '[OpenAI] HTTP 408 on attempt ${attempt + 1}/$_maxRetries — retrying',
          );
          await Future<void>.delayed(const Duration(seconds: 1));
          continue;
        }
        rethrow;
      }
    }
  }

  /// Builds the JSON body for a chat completion request. Public so the
  /// OpenRouter transport (which reuses the same shape with extra fields) and
  /// the request-preview UI can reproduce the exact on-the-wire body.
  static Map<String, dynamic> buildBody(
    ChatTransportRequest r, {
    String protocol = LlmProtocol.openai,
  }) {
    final body = <String, dynamic>{
      'model': r.model,
      'messages': r.messages,
      'stream': r.stream,
    };

    if (r.maxTokens > 0) {
      body['max_tokens'] = r.maxTokens;
    }
    // The omit* flags are the ONLY switch for these — never suppress a
    // parameter because of its value. `temperature: 0` and `top_p: 1` are
    // settings the user can pick in the UI, and dropping them silently made
    // the slider a no-op with no trace in the prompt inspector.
    if (!r.omitTemperature) {
      body['temperature'] = r.temperature;
    }
    if (!r.omitTopP) {
      body['top_p'] = r.topP;
    }
    // top_k is the exception: 0 is not a legal value upstream (Anthropic and
    // Gemini both require >= 1), so 0 keeps meaning "not set".
    if (!r.omitTopK && r.topK > 0) {
      body['top_k'] = r.topK;
    }
    if (!r.omitFrequencyPenalty) {
      body['frequency_penalty'] = r.frequencyPenalty;
    }
    if (!r.omitPresencePenalty) {
      body['presence_penalty'] = r.presencePenalty;
    }
    if (!r.omitReasoning && r.requestReasoning && !r.omitReasoningEffort) {
      // Wire values are protocol-specific: official OpenAI caps at `high`,
      // while a selected Custom Chat Completion protocol keeps `max`.
      final effort = resolveReasoningEffort(
        protocol: protocol,
        effort: r.reasoningEffort,
        model: r.model,
      );
      if (effort != null) body['reasoning_effort'] = effort;
    }

    if (r.cacheControlTtl == '5min' || r.cacheControlTtl == '1h') {
      body['cache_control'] = <String, dynamic>{
        'type': 'ephemeral',
        if (r.cacheControlTtl == '1h') 'ttl': '1h',
      };
    }
    if (r.shouldSendOpenAiSessionId) {
      body['session_id'] = r.sessionId;
    }

    if (r.tools != null && r.tools!.isNotEmpty) {
      body['tools'] = r.tools;
      body['tool_choice'] = r.toolChoice ?? 'auto';
    }

    if (r.responseJsonSchema != null) {
      body['response_format'] = <String, dynamic>{
        'type': 'json_schema',
        'json_schema': <String, dynamic>{
          'name': 'glaze_prefill_response',
          'strict': true,
          'schema': r.responseJsonSchema,
        },
      };
    }

    applyExtraRequestParameters(body, r.extraRequestParameters);

    return body;
  }

  Future<void> _streamResponse(
    String url,
    String apiKey,
    Map<String, dynamic> body,
    CancelToken? cancelToken,
    ChatTransportOnUpdate? onUpdate,
    ChatTransportOnComplete? onComplete, {
    bool omitReasoning = false,
    int? receiveTimeoutMs,
    void Function(ChatTransportCompletionMetadata metadata)?
    completionMetadataSink,
  }) async {
    final response = await _dio.post<ResponseBody>(
      url,
      options: Options(
        headers: {
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
          ..._extraHeaders,
        },
        responseType: ResponseType.stream,
        receiveTimeout: _receiveTimeout(receiveTimeoutMs),
      ),
      data: body,
      cancelToken: cancelToken,
    );

    final responseBody = response.data;
    if (responseBody == null) {
      throw DioException(
        requestOptions: response.requestOptions,
        response: response,
        type: DioExceptionType.badResponse,
        message: 'Empty stream response body',
      );
    }
    final responseStream = responseBody.stream;
    final completer = Completer<void>();
    StreamSubscription<String>? subscription;
    var buffer = '';
    var fullText = '';
    var fullReasoning = '';
    var doneReceived = false;
    var stopping = false;
    var errorEvent = false;
    String? finishReason;
    String? lastRawJsonPayload;

    Future<void> finishAfterCancel([Object? error, StackTrace? stack]) async {
      if (stopping) return;
      stopping = true;
      await subscription?.cancel();
      if (completer.isCompleted) return;
      if (error == null) {
        completer.complete();
      } else {
        completer.completeError(error, stack);
      }
    }

    ChatStreamException failure(String reason, String message) =>
        ChatStreamException(
          reason: reason,
          message: message,
          partialText: fullText,
          partialReasoning: fullReasoning,
        );

    void consumeLine(String line) {
      if (line.trim().isEmpty) {
        errorEvent = false;
        return;
      }
      if (line.startsWith('event:')) {
        errorEvent = line.substring(6).trim() == 'error';
        return;
      }
      final data = _sseData(line);
      if (data == null) return;
      if (data == '[DONE]') {
        doneReceived = true;
        return;
      }

      String contentDelta;
      String? reasoningDelta;
      try {
        final json = jsonDecode(data) as Map<String, dynamic>;
        if (errorEvent || json['error'] != null) {
          final error = json['error'] ?? json;
          final message = error is Map ? error['message'] : error;
          throw failure(
            'provider_error',
            message?.toString() ?? 'Provider reported a streaming error',
          );
        }
        final choices = json['choices'] as List?;
        final choice = choices != null && choices.isNotEmpty
            ? choices.first as Map<String, dynamic>
            : null;
        final delta = choice?['delta'] as Map<String, dynamic>?;
        final reason = choice?['finish_reason'] as String?;
        if (reason != null && reason.isNotEmpty) finishReason = reason;
        contentDelta = delta?['content'] as String? ?? '';
        // Respect the response-side native reasoning display control.
        reasoningDelta = omitReasoning
            ? null
            : (delta?['reasoning_content'] as String? ??
                  delta?['reasoning'] as String?);
        lastRawJsonPayload = data;
      } on ChatStreamException {
        rethrow;
      } catch (_) {
        throw failure('malformed_event', 'Malformed JSON stream event');
      }
      fullText += contentDelta;
      if (reasoningDelta != null) fullReasoning += reasoningDelta;
      if (contentDelta.isNotEmpty || reasoningDelta != null) {
        onUpdate?.call(contentDelta, reasoningDelta);
      }
    }

    subscription = utf8.decoder
        .bind(responseStream)
        .listen(
          (chunk) {
            if (stopping) return;
            if (cancelToken?.isCancelled == true) {
              debugPrint(
                '[SSE] cancel detected in listen callback, stopping stream',
              );
              unawaited(finishAfterCancel());
              return;
            }
            buffer += chunk;
            final lines = buffer.split('\n');
            buffer = lines.removeLast();

            for (final line in lines) {
              if (cancelToken?.isCancelled == true) {
                debugPrint(
                  '[SSE] cancel detected while parsing lines, stopping immediately',
                );
                buffer = '';
                unawaited(finishAfterCancel());
                return;
              }
              try {
                consumeLine(line);
              } catch (error, stack) {
                unawaited(finishAfterCancel(error, stack));
                return;
              }
              if (doneReceived) {
                unawaited(finishAfterCancel());
                return;
              }
            }
          },
          onDone: () => unawaited(finishAfterCancel()),
          onError: (Object e, StackTrace stack) => unawaited(
            finishAfterCancel(
              cancelToken?.isCancelled == true
                  ? null
                  : failure(
                      e is FormatException
                          ? 'malformed_event'
                          : 'transport_error',
                      e.toString(),
                    ),
              stack,
            ),
          ),
          cancelOnError: true,
        );

    if (cancelToken != null) {
      unawaited(
        cancelToken.whenCancel.then((_) async {
          debugPrint(
            '[SSE] CancelToken fired — cancelling stream subscription',
          );
          await finishAfterCancel();
        }),
      );
    }

    await completer.future;

    if (cancelToken != null && cancelToken.isCancelled) {
      debugPrint(
        '[SSE] stream completed with cancel active; suppressing onComplete',
      );
      return;
    }

    // Some compatible providers omit the final newline as well as [DONE].
    if (!doneReceived && buffer.isNotEmpty) consumeLine(buffer);
    if (cancelToken?.isCancelled == true) return;
    if (doneReceived || finishReason != null) {
      ChatTransportCompletionCapture.record(
        ChatTransportCompletionMetadata.provider(
          wireProtocol: 'openai_chat',
          finishReasonSource: finishReason == null
              ? 'openai_finish_reason_absent'
              : 'openai_finish_reason',
          termination: doneReceived ? 'done_marker' : 'finish_reason_eof',
          finishReason: finishReason,
        ),
        sink: completionMetadataSink,
      );
      onComplete?.call(
        fullText,
        fullReasoning.isNotEmpty ? fullReasoning : null,
        rawResponseJson: _buildAggregatedRawResponse(
          fullText: fullText,
          fullReasoning: fullReasoning,
          finishReason: finishReason,
          termination: doneReceived ? 'done' : 'finish_reason_eof',
          fallbackRawJsonPayload: lastRawJsonPayload,
        ),
      );
      return;
    }
    throw failure(
      'unexpected_eof',
      'Stream ended without [DONE] or finish_reason (server dropped connection)',
    );
  }

  Future<void> _oneShotResponse(
    String url,
    String apiKey,
    Map<String, dynamic> body,
    CancelToken? cancelToken,
    ChatTransportOnComplete? onComplete, {
    bool omitReasoning = false,
    int? receiveTimeoutMs,
    bool unwrapStructured = false,
    void Function(ChatTransportCompletionMetadata metadata)?
    completionMetadataSink,
  }) async {
    final response = await _dio.post<dynamic>(
      url,
      options: Options(
        headers: {
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
          'Accept': 'application/json',
          ..._extraHeaders,
        },
        receiveTimeout: _receiveTimeout(receiveTimeoutMs),
      ),
      data: body,
      cancelToken: cancelToken,
    );

    final raw = response.data;
    Map<String, dynamic>? data;

    String? rawResponseJson;
    if (raw is Map<String, dynamic>) {
      data = raw;
      try {
        rawResponseJson = jsonEncode(raw);
      } catch (_) {}
    } else if (raw is String && raw.trim().isNotEmpty) {
      final trimmed = raw.trim();
      rawResponseJson = trimmed;
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map<String, dynamic>) data = decoded;
      } catch (_) {}
      if (data == null && trimmed.contains('data:')) {
        final agg = _aggregateSseString(trimmed);
        ChatTransportCompletionCapture.record(
          ChatTransportCompletionMetadata.provider(
            wireProtocol: 'openai_chat',
            finishReasonSource: 'openai_finish_reason_absent',
            termination: 'one_shot_sse_body',
            statusCode: response.statusCode,
            emptyTextShape: agg.$1.trim().isEmpty
                ? ChatTransportEmptyTextShape.sseBody
                : null,
            hasReasoningText: agg.$2.trim().isNotEmpty,
          ),
          sink: completionMetadataSink,
        );
        onComplete?.call(
          agg.$1,
          (omitReasoning || agg.$2.isEmpty) ? null : agg.$2,
          rawResponseJson: rawResponseJson,
        );
        return;
      }
    }

    if (data == null) {
      throw DioException(
        requestOptions: response.requestOptions,
        response: response,
        type: DioExceptionType.badResponse,
        message: 'Unexpected response body (${raw.runtimeType})',
      );
    }

    final choice =
        (data['choices'] is List && (data['choices'] as List).isNotEmpty)
        ? (data['choices'] as List).first
        : null;
    final messageRaw = choice is Map<String, dynamic>
        ? choice['message']
        : null;
    final message = messageRaw is Map<String, dynamic> ? messageRaw : null;
    final content = message?['content'] as String?;
    final reasoningRaw = message?['reasoning_content'] ?? message?['reasoning'];
    final reasoning = omitReasoning
        ? null
        : (reasoningRaw is String ? reasoningRaw : null);

    final unwrapped = unwrapStructured
        ? unwrapStructuredResponse(content ?? '')
        : (content ?? '');
    final emptyTextShape = switch ((unwrapped.trim().isEmpty, message)) {
      (false, _) => null,
      _ when data['error'] != null => ChatTransportEmptyTextShape.errorEnvelope,
      _ when choice == null => ChatTransportEmptyTextShape.noChoice,
      (_, {'refusal': String refusal}) when refusal.trim().isNotEmpty =>
        ChatTransportEmptyTextShape.refusal,
      (_, {'tool_calls': List<Object?> calls}) when calls.isNotEmpty =>
        ChatTransportEmptyTextShape.toolCalls,
      (_, null) => ChatTransportEmptyTextShape.noMessage,
      (_, final m?) when !m.containsKey('content') =>
        ChatTransportEmptyTextShape.missing,
      _ when content == null => ChatTransportEmptyTextShape.nullContent,
      _ => ChatTransportEmptyTextShape.blank,
    };
    final usage = data['usage'];
    final details = usage is Map ? usage['completion_tokens_details'] : null;
    int? count(Object? value) => value is int ? value : null;
    ChatTransportCompletionCapture.record(
      ChatTransportCompletionMetadata.provider(
        wireProtocol: 'openai_chat',
        finishReasonSource:
            choice is Map<String, dynamic> && choice['finish_reason'] != null
            ? 'openai_finish_reason'
            : 'openai_finish_reason_absent',
        termination: 'one_shot_response',
        finishReason: choice is Map<String, dynamic>
            ? choice['finish_reason']
            : null,
        statusCode: response.statusCode,
        emptyTextShape: emptyTextShape,
        hasReasoningText:
            reasoningRaw is String && reasoningRaw.trim().isNotEmpty,
        usage: emptyTextShape != null && usage is Map
            ? ProviderTokenUsage(
                inputTokens: count(usage['prompt_tokens']),
                outputTokens: count(usage['completion_tokens']),
                reasoningTokens: details is Map
                    ? count(details['reasoning_tokens'])
                    : null,
              )
            : null,
      ),
      sink: completionMetadataSink,
    );
    onComplete?.call(
      unwrapped,
      reasoning,
      rawResponseJson: rawResponseJson ?? jsonEncode(data),
    );
  }

  Duration? _receiveTimeout(int? timeoutMs) =>
      timeoutMs == null ? null : Duration(milliseconds: timeoutMs);

  (String, String) _aggregateSseString(String body) {
    var fullText = '';
    var fullReasoning = '';
    for (final line in body.split('\n')) {
      final payload = _sseData(line);
      if (payload == null) continue;
      if (payload == '[DONE]') break;
      try {
        final json = jsonDecode(payload) as Map<String, dynamic>;
        final choice =
            (json['choices'] is List && (json['choices'] as List).isNotEmpty)
            ? (json['choices'] as List).first
            : null;
        final delta = choice is Map<String, dynamic> ? choice['delta'] : null;
        final msg = choice is Map<String, dynamic> ? choice['message'] : null;
        final src = delta is Map<String, dynamic>
            ? delta
            : (msg is Map<String, dynamic> ? msg : null);
        if (src == null) continue;
        final c = src['content'];
        if (c is String) fullText += c;
        final r = src['reasoning_content'] ?? src['reasoning'];
        if (r is String) fullReasoning += r;
      } catch (_) {}
    }
    return (fullText, fullReasoning);
  }

  String? _buildAggregatedRawResponse({
    required String fullText,
    required String fullReasoning,
    String? finishReason,
    String? termination,
    String? fallbackRawJsonPayload,
  }) {
    if (fullText.isEmpty && fullReasoning.isEmpty && finishReason == null) {
      return fallbackRawJsonPayload;
    }

    final message = <String, dynamic>{'role': 'assistant', 'content': fullText};
    if (fullReasoning.isNotEmpty) {
      message['reasoning'] = fullReasoning;
    }

    if (fallbackRawJsonPayload != null) {
      try {
        final base = jsonDecode(fallbackRawJsonPayload) as Map<String, dynamic>;
        final rawChoices = base['choices'];
        List<dynamic> newChoices;
        if (rawChoices is List && rawChoices.isNotEmpty) {
          newChoices = rawChoices.asMap().entries.map((entry) {
            final choice = Map<String, dynamic>.from(
              entry.value is Map
                  ? entry.value as Map<String, dynamic>
                  : <String, dynamic>{},
            );
            if (entry.key == 0) {
              choice.remove('delta');
              choice['message'] = message;
              if (finishReason != null) choice['finish_reason'] = finishReason;
            }
            return choice;
          }).toList();
        } else {
          newChoices = [
            {
              'index': 0,
              'message': message,
              'finish_reason': finishReason ?? 'stop',
            },
          ];
        }

        final merged = Map<String, dynamic>.from(base);
        merged['choices'] = newChoices;
        if (termination != null) {
          merged['astoria_stream_termination'] = termination;
        }
        merged['object'] = merged['object'] ?? 'chat.completion';

        return jsonEncode(merged);
      } catch (_) {}
    }

    return jsonEncode({
      'astoria_stream_termination': ?termination,
      'object': 'chat.completion',
      'choices': [
        {
          'index': 0,
          'message': message,
          'finish_reason': finishReason ?? 'stop',
        },
      ],
    });
  }

  /// Extract an SSE data field without trimming its JSON payload. The optional
  /// single space after `data:` is framing, not content.
  String? _sseData(String line) {
    final normalized = line.endsWith('\r')
        ? line.substring(0, line.length - 1)
        : line;
    if (!normalized.startsWith('data:')) return null;
    final value = normalized.substring(5);
    return value.startsWith(' ') ? value.substring(1) : value;
  }

  @override
  Future<List<Map<String, dynamic>>> fetchModels({
    required String endpoint,
    required String apiKey,
  }) async {
    final urls = EndpointResolutionCache.order(
      endpoint,
      _modelsRoute,
      EndpointNormalizer.modelsCandidates(endpoint),
    );

    for (final url in urls) {
      try {
        final response = await _dio.get<Map<String, dynamic>>(
          url,
          options: Options(headers: {'Authorization': 'Bearer $apiKey'}),
        );
        final data = response.data?['data'] as List?;
        if (data == null) continue;
        EndpointResolutionCache.record(endpoint, _modelsRoute, url);
        return data.cast<Map<String, dynamic>>();
      } catch (_) {
        continue;
      }
    }
    return [];
  }
}
