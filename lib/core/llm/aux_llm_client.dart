import 'dart:async';

import 'package:dio/dio.dart';

import '../models/pipeline_settings.dart';
import '../credentials/native_provider_credentials.dart';
import '../credentials/memory_custom_api_credential_owner.dart';
import 'transport/memory_custom_api_transport.dart';
import 'native_saved_connection_source.dart';
import '../models/extra_request_parameter.dart';
import '../utils/id_generator.dart';
import 'aux_retry_runner.dart';
import 'idle_timeout_guard.dart';
import 'transport/chat_transport.dart';
import 'transport/chat_transport_completion_metadata.dart';
import 'transport/chat_transport_request.dart';
import 'transport/llm_capture_context.dart';
import 'transport/llm_call_event.dart';
import 'transport/llm_protocol.dart';
import 'transport/transport_factory.dart';

typedef AuxTransportPicker = ChatTransport Function(String protocol);

/// Receives the provider's own response fields for a non-streaming aux call:
/// the separate reasoning stream (when the model emitted one) and the raw JSON
/// payload. Callers use them for diagnostics when the assistant text alone does
/// not explain a failure.
typedef AuxRawResponseSink =
    void Function(String? reasoning, String? rawResponseJson);

/// Resolved auxiliary API configuration for a non-streaming LLM call.
class AuxApiConfig {
  final String? savedConnectionId;
  final SavedConnectionAuth? savedConnectionAuth;
  final NativePreparedSavedConnection? nativeSource;
  final MemoryCustomApiInvocation? memoryCustomApi;
  final String endpoint;
  final String apiKey;
  final String model;
  final String protocol;
  final int maxTokens;
  final bool useResponsesApi;
  final bool requestReasoning;
  final String reasoningEffort;
  final bool omitReasoning;
  final bool omitReasoningEffort;

  /// Whether the connection forbids a `temperature` field. Aux calls pin their
  /// own temperature, but a provider that rejects the parameter outright
  /// (OpenAI reasoning models, several proxies) rejects it here too — so a
  /// connection the chat can talk to would answer an aux call with HTTP 400
  /// unless this travels with it.
  final bool omitTemperature;

  final List<ExtraRequestParameter> extraRequestParameters;

  /// Arbitrary provider parameters may add instructions or refer to external
  /// conversation state. The caller cannot certify those requests as bounded.
  bool get hasBoundedStoryInput =>
      !extraRequestParameters.any((parameter) => parameter.enabled);

  const AuxApiConfig({
    this.savedConnectionId,
    this.savedConnectionAuth,
    this.nativeSource,
    this.memoryCustomApi,
    required this.endpoint,
    required this.apiKey,
    required this.model,
    required this.protocol,
    this.maxTokens = 8000,
    this.useResponsesApi = false,
    this.requestReasoning = false,
    this.reasoningEffort = 'medium',
    this.omitReasoning = false,
    this.omitReasoningEffort = false,
    this.omitTemperature = false,
    this.extraRequestParameters = const [],
  });
}

/// Shared helper for auxiliary (non-streaming) LLM calls.
///
/// Provides transport (`callOnce`, `callOnceWithLog`, `callStreamWithLog`) and
/// timeout resolution. API config resolution is handled by callers:
/// - Pipeline services (cleaner, fact-checker, Ledger) use `StudioSlotResolver`
///   to resolve their configured slots.
/// - MemoryBook services (drafts, dedup) resolve `MemoryBookApiSettings`
///   inline.
///
/// Usage:
/// ```dart
/// const client = AuxLlmClient();
/// final config = StudioSlotResolver.resolve(
///   apiConfigs: apiConfigs,
///   apiConfigId: studioPreset.cleanerApiConfigId,
///   modelOverride: pipeline.cleaner.postCleanerModel,
/// );
/// final raw = await client.callOnce(
///   config: config,
///   prompt: '...',
///   maxTokens: 1000,
///   temperature: 0.2,
///   timeoutMs: client.resolveCleanerTimeout(pipeline),
///   cancelToken: cancelToken,
///   captureContext: const LlmCaptureContext(stage: 'cleaner.rewrite'),
/// );
/// ```
class AuxLlmClient {
  final AuxTransportPicker transportPicker;
  final AuxRetryPolicy retryPolicy;
  final NativeSavedConnectionSourceResolver? sources;
  final NativeProviderPurpose? purpose;
  final HttpClientAdapter Function()? memoryCustomAdapterFactory;

  const AuxLlmClient({
    this.transportPicker = pickChatTransport,
    this.retryPolicy = const AuxRetryPolicy(),
    this.sources,
    this.purpose,
    this.memoryCustomAdapterFactory,
  });

  /// Resolves the post-cleaner's first-output timeout from settings.
  int resolveCleanerTimeout(PipelineSettings settings) {
    final configured = settings.cleaner.postCleanerTimeoutMs;
    if (configured > 0) return configured;
    return defaultGenerationTimeoutMs;
  }

  /// Resolves the Ledger's first-output timeout from settings.
  ///
  /// Resolution order:
  /// 1. `studioLedgerTimeoutMs` (> 0, with seconds→ms normalization for legacy
  ///    values < 1000).
  /// 2. `postCleanerTimeoutMs` (> 0), for compatibility with the shared slot.
  /// 3. [defaultGenerationTimeoutMs].
  int resolveLedgerTimeout(PipelineSettings settings) {
    final configured = settings.ledger.studioLedgerTimeoutMs;
    if (configured > 0) {
      // Early UI builds edited this value as seconds while the field name stores
      // milliseconds. Treat small persisted values as seconds to avoid
      // accidental sub-second Ledger timeouts (for example, 180 → 180000).
      return configured < 1000 ? configured * 1000 : configured;
    }
    final cleanerTimeout = settings.cleaner.postCleanerTimeoutMs;
    return cleanerTimeout > 0 ? cleanerTimeout : defaultGenerationTimeoutMs;
  }

  /// Makes a single non-streaming LLM call and returns the raw text response.
  ///
  /// Retries on 5xx server errors (502/503/500) and timeouts using a 3-attempt
  /// backoff (1s/2s/4s) via [AuxRetryRunner]. Throws [TimeoutException] if
  /// all attempts time out. Throws [DioException] (cancel) if [cancelToken] is
  /// cancelled.
  ///
  /// Prefer [callOnceWithLog] when the caller wants the per-attempt log for
  /// the agentic operations UI.
  ///
  /// Pass [messages] instead of [prompt] for a call that needs a full chat
  /// (a `system` prompt plus the user turn) rather than a single user message.
  Future<String> callOnce({
    required AuxApiConfig config,
    String prompt = '',
    List<Map<String, String>>? messages,
    required int maxTokens,
    required double temperature,
    required int timeoutMs,
    CancelToken? cancelToken,
    LlmCaptureContext? captureContext,
    AuxRawResponseSink? onRawResponse,
    Future<void> Function(void Function() dispatch)? beforeMemoryCustomDispatch,
    void Function()? onMemoryCustomDispatch,
  }) async {
    final outcome = await callOnceWithLog(
      config: config,
      prompt: prompt,
      messages: messages,
      maxTokens: maxTokens,
      temperature: temperature,
      timeoutMs: timeoutMs,
      cancelToken: cancelToken,
      captureContext: captureContext,
      onRawResponse: onRawResponse,
      beforeMemoryCustomDispatch: beforeMemoryCustomDispatch,
      onMemoryCustomDispatch: onMemoryCustomDispatch,
    );
    if (outcome.isOk && outcome.text != null) return outcome.text!;
    throw _descriptiveError(outcome);
  }

  /// Same as [callOnce] but returns a [AuxCallOutcome] with the per-attempt
  /// log so callers can record it in the agentic operations log. With
  /// [requireVisibleText], a blank reply is a failure and can be retried once
  /// within the ordinary retry budget, unless the provider reported a stop
  /// such as a length limit or moderation.
  Future<AuxCallOutcome> callOnceWithLog({
    required AuxApiConfig config,
    String prompt = '',
    List<Map<String, String>>? messages,
    required int maxTokens,
    required double temperature,
    required int timeoutMs,
    CancelToken? cancelToken,
    bool omitReasoning = false,
    bool omitReasoningEffort = true,
    bool requestReasoning = false,
    String? reasoningEffort,
    bool omitTopP = true,
    LlmCaptureContext? captureContext,
    AuxRawResponseSink? onRawResponse,
    FutureOr<void> Function(int attempt, int maxAttempts)? onAttemptStart,
    bool requireVisibleText = false,
    FutureOr<bool> Function()? isRetryCurrent,
    bool checkCurrentOnFirstAttempt = false,
    Future<void> Function(void Function() dispatch)? beforeMemoryCustomDispatch,
    void Function()? onMemoryCustomDispatch,
  }) async {
    _requireConfigured(config);
    if (beforeMemoryCustomDispatch != null && config.memoryCustomApi == null) {
      throw ArgumentError(
        'Final dispatch check requires a private custom Memory route.',
      );
    }
    await _requireLegacyScope(config, cancelToken);
    if (messages == null && prompt.isEmpty) {
      throw ArgumentError('Provide a prompt or messages');
    }
    _requireNativeScope(config);
    final runner = AuxRetryRunner(
      policy:
          beforeMemoryCustomDispatch == null &&
              config.savedConnectionAuth == null
          ? retryPolicy
          : const AuxRetryPolicy(maxAttempts: 1),
    );
    final identifiedContext =
        config.savedConnectionAuth == null && config.memoryCustomApi == null
        ? _identifiedContext(captureContext)
        : null;
    final appOwnsReceiveDeadline =
        config.memoryCustomApi == null &&
        _usesPipelineFirstOutputDeadline(captureContext);
    return runner.run(
      cancelToken: cancelToken,
      captureContext: identifiedContext,
      isRetryCurrent: isRetryCurrent,
      checkCurrentOnFirstAttempt: checkCurrentOnFirstAttempt,
      onAttemptStart: config.memoryCustomApi == null || onAttemptStart == null
          ? onAttemptStart
          : (attempt, maximum) async {
              final original = config.memoryCustomApi!;
              original.requireCurrent();
              final snapshot = original.captureRedactor();
              try {
                await onAttemptStart(attempt, maximum);
              } catch (error) {
                throw StateError(original.redact(error.toString(), snapshot));
              }
              original.requireCurrent();
            },
      onAttemptComplete: identifiedContext == null
          ? null
          : (attempt, responseText) => LlmCallEventCapture.record(
              LlmCallEvent.transport(
                context: identifiedContext,
                attempt: attempt,
                responseText: responseText,
              ),
            ),
      attemptWithCancelToken: (i, attemptCancelToken) => _callOnce(
        config: config,
        prompt: prompt,
        messages: messages,
        maxTokens: maxTokens,
        temperature: temperature,
        timeoutMs: timeoutMs,
        receiveTimeoutMs: appOwnsReceiveDeadline || timeoutMs <= 0
            ? 0
            : timeoutMs,
        cancelToken: attemptCancelToken,
        omitReasoning: omitReasoning,
        omitReasoningEffort: omitReasoningEffort,
        requestReasoning: requestReasoning,
        reasoningEffort: reasoningEffort,
        omitTopP: omitTopP,
        captureContext: identifiedContext?.withAttempt(i + 1),
        onRawResponse: onRawResponse,
        requireVisibleText: requireVisibleText,
        beforeMemoryCustomDispatch: beforeMemoryCustomDispatch,
        onMemoryCustomDispatch: onMemoryCustomDispatch,
        isCurrent: config.nativeSource?.isNative == true
            ? () => cancelToken?.isCancelled != true
            : null,
      ),
    );
  }

  /// Streaming variant of [callOnceWithLog]. Makes a streaming LLM call
  /// (`stream: true`) and invokes [onChunk] with the accumulated text on
  /// every delta. Returns the same [AuxCallOutcome] (final text = last
  /// accumulation).
  ///
  /// On retry, the accumulator resets and [onChunk] is called with the new
  /// attempt's accumulated text (starting from `''`). Callers that render the
  /// chunks into a chat bubble should reset their view on the first chunk of
  /// each new attempt — a simple way is to overwrite with the incoming
  /// accumulated text (which starts at `''` on a fresh attempt).
  ///
  /// Used by the POST-cleaner to stream its rewrite into the chat bubble
  /// and by Ledger reconciliation. The cleaner auditor uses [callOnceWithLog].
  Future<AuxCallOutcome> callStreamWithLog({
    required AuxApiConfig config,
    required String prompt,
    required int maxTokens,
    required double temperature,
    required int timeoutMs,
    CancelToken? cancelToken,
    void Function(String accumulatedText)? onChunk,
    bool omitReasoning = false,
    bool omitReasoningEffort = true,
    bool requestReasoning = false,
    String? reasoningEffort,
    LlmCaptureContext? captureContext,
  }) async {
    _requireConfigured(config);
    await _requireLegacyScope(config, cancelToken);
    _requireNativeScope(config);
    final runner = AuxRetryRunner(
      policy: config.savedConnectionAuth == null
          ? retryPolicy
          : const AuxRetryPolicy(maxAttempts: 1),
    );
    final identifiedContext = config.savedConnectionAuth == null
        ? _identifiedContext(captureContext)
        : null;
    return runner.run(
      cancelToken: cancelToken,
      captureContext: identifiedContext,
      onAttemptComplete: identifiedContext == null
          ? null
          : (attempt, responseText) => LlmCallEventCapture.record(
              LlmCallEvent.transport(
                context: identifiedContext,
                attempt: attempt,
                responseText: responseText,
              ),
            ),
      attemptWithCancelToken: (i, attemptCancelToken) => _callStream(
        config: config,
        prompt: prompt,
        maxTokens: maxTokens,
        temperature: temperature,
        timeoutMs: timeoutMs,
        receiveTimeoutMs: _usesPipelineFirstOutputDeadline(captureContext)
            ? 0
            : timeoutMs,
        cancelToken: attemptCancelToken,
        onChunk: onChunk,
        omitReasoning: omitReasoning,
        omitReasoningEffort: omitReasoningEffort,
        requestReasoning: requestReasoning,
        reasoningEffort: reasoningEffort,
        captureContext: identifiedContext?.withAttempt(i + 1),
        isCurrent: config.nativeSource?.isNative == true
            ? () => cancelToken?.isCancelled != true
            : null,
      ),
    );
  }

  /// OpenRouter's transport hardcodes its base URL and ignores the config's
  /// endpoint, so an empty endpoint is legitimate there — and a connection the
  /// chat can talk to must not fail every auxiliary call with "not configured".
  static void _requireConfigured(AuxApiConfig config) {
    final endpointRequired = config.protocol != LlmProtocol.openrouter;
    if ((endpointRequired && config.endpoint.isEmpty) || config.model.isEmpty) {
      throw Exception('Aux API not configured');
    }
  }

  void _requireNativeScope(AuxApiConfig config) {
    final custom = config.memoryCustomApi;
    if (custom != null) {
      custom.requireCurrent();
      if (config.apiKey.isNotEmpty ||
          config.savedConnectionAuth != null ||
          config.savedConnectionId != null ||
          config.nativeSource != null ||
          config.protocol != LlmProtocol.customChatCompletion ||
          config.useResponsesApi ||
          config.endpoint != custom.settings.generationEndpoint ||
          config.model != custom.settings.generationModel ||
          config.extraRequestParameters.isNotEmpty) {
        throw const NativeProviderException(NativeProviderFailure.denied);
      }
    }
    final auth = config.savedConnectionAuth;
    if (auth == null) return;
    config.nativeSource?.requireCurrent();
    if (sources == null ||
        config.nativeSource == null ||
        transportPicker == pickChatTransport ||
        purpose != auth.purpose ||
        config.apiKey.isNotEmpty ||
        config.savedConnectionId != auth.connection.id ||
        config.model != auth.connection.model ||
        config.endpoint != auth.connection.endpoint ||
        config.protocol != auth.connection.protocol ||
        config.useResponsesApi != auth.connection.useResponsesApi ||
        config.extraRequestParameters.isNotEmpty) {
      throw const NativeProviderException(NativeProviderFailure.denied);
    }
  }

  Future<void> _requireLegacyScope(
    AuxApiConfig config,
    CancelToken? token,
  ) async {
    if (sources == null ||
        config.savedConnectionAuth != null ||
        config.savedConnectionId == null) {
      return;
    }
    final original = sources!.captureOriginalStamp();
    await sources!.requireLegacyOnly(
      originalStamp: original,
      savedConnectionId: config.savedConnectionId!,
      isCurrent: () => token?.isCancelled != true,
    );
  }

  static LlmCaptureContext? _identifiedContext(LlmCaptureContext? context) {
    if (context == null) return null;
    return context.withCallIdentity(
      pipelineRunId: context.pipelineRunId ?? 'llm-pipeline-${generateId()}',
      callId: context.callId ?? 'llm-call-${generateId()}',
    );
  }

  // Only these pipeline calls disable Dio's receive timeout so the app guard
  // owns the receive deadline.
  // Classify from the caller's context before stripping native diagnostics:
  // the policy is the same on native and legacy connections.
  static bool _usesPipelineFirstOutputDeadline(LlmCaptureContext? context) =>
      switch (context?.stage) {
        'cleaner.rewrite' ||
        'cleaner.audit' ||
        'ledger.turn' ||
        'ledger.turn_repair' ||
        'ledger.reconciliation' ||
        'ledger.reconciliation_repair' => true,
        _ => false,
      };

  /// Builds a descriptive exception from a non-ok [AuxCallOutcome] so the
  /// caller's `catch` block can fall back to the original text with a useful
  /// error message.
  ///
  /// The last attempt's own exception is preferred when there is one: a
  /// [DioException] still carries the provider's response body, which
  /// `formatError()` renders as `HTTP 400: <provider message>` instead of the
  /// generic status text a reconstructed exception would produce.
  Object _descriptiveError(AuxCallOutcome outcome) {
    final original = outcome.lastError;
    if (original != null) return original;
    if (outcome.attempts.isEmpty) return Exception('Aux call failed');
    final last = outcome.attempts.last;
    if (last.status == 'timeout') {
      return TimeoutException('Aux timed out after retries');
    }
    if (last.statusCode != 0) {
      return DioException(
        requestOptions: RequestOptions(path: ''),
        response: Response(
          requestOptions: RequestOptions(path: ''),
          statusCode: last.statusCode,
        ),
        type: DioExceptionType.badResponse,
        message: last.error ?? 'HTTP ${last.statusCode}',
      );
    }
    return Exception(last.error ?? 'Aux call failed');
  }

  static ChatTransportRequest _buildRequest({
    required AuxApiConfig config,
    required bool Function() isAttemptCurrent,
    required List<Map<String, String>> messages,
    required int maxTokens,
    required double temperature,
    required int receiveTimeoutMs,
    required bool stream,
    required bool omitTopP,
    required bool omitReasoning,
    required bool omitReasoningEffort,
    required bool requestReasoning,
    required String? reasoningEffort,
    required LlmCaptureContext? captureContext,
    void Function(ChatTransportCompletionMetadata)? completionMetadataSink,
  }) => ChatTransportRequest(
    savedConnectionAuth: config.savedConnectionAuth,
    savedConnectionId: config.savedConnectionId,
    nativeSourceIsCurrent: config.nativeSource?.bindNativeCurrent(
      isCurrent: isAttemptCurrent,
    ),
    endpoint: config.endpoint,
    apiKey: config.apiKey,
    model: config.model,
    messages: messages,
    maxTokens: maxTokens,
    temperature: temperature,
    omitTemperature: config.omitTemperature,
    // Transports no longer interpret 1.0 as "unset". Use the explicit flag.
    topP: 1.0,
    omitTopP: omitTopP,
    stream: stream,
    requestReasoning: requestReasoning,
    useResponsesApi: config.useResponsesApi,
    reasoningEffort: reasoningEffort,
    omitReasoning: omitReasoning,
    omitReasoningEffort: omitReasoningEffort,
    extraRequestParameters: config.extraRequestParameters,
    receiveTimeoutMs: receiveTimeoutMs,
    captureContext: captureContext,
    completionMetadataSink: completionMetadataSink,
  );

  Future<String> _callOnce({
    required AuxApiConfig config,
    String prompt = '',
    List<Map<String, String>>? messages,
    required int maxTokens,
    required double temperature,
    required int timeoutMs,
    required int receiveTimeoutMs,
    CancelToken? cancelToken,
    bool omitReasoning = false,
    bool omitReasoningEffort = true,
    bool requestReasoning = false,
    String? reasoningEffort,
    bool omitTopP = true,
    LlmCaptureContext? captureContext,
    AuxRawResponseSink? onRawResponse,
    bool Function()? isCurrent,
    bool requireVisibleText = false,
    Future<void> Function(void Function() dispatch)? beforeMemoryCustomDispatch,
    void Function()? onMemoryCustomDispatch,
  }) async {
    _requireNativeScope(config);
    final custom = config.memoryCustomApi;
    final transport = custom == null
        ? transportPicker(config.protocol)
        : MemoryCustomApiTransport(
            custom,
            adapterFactory: memoryCustomAdapterFactory,
            beforeSingleDispatch: beforeMemoryCustomDispatch,
            onSingleDispatch: onMemoryCustomDispatch,
          );
    String? result;
    Object? transportError;
    ChatTransportCompletionMetadata? completion;
    var callbackReceived = false;
    var acceptingCallbacks = true;
    var timedOut = false;

    // Idle timeout: cancel the timer on the first chunk (text OR reasoning)
    // so a long (but progressing) generation is never cut off. Mirrors
    // AgentStreamRunner's pattern. `timeoutMs <= 0` means the caller owns the
    // deadline itself (a single long request whose answer only arrives at the
    // end, such as a lorebook rebuild) — no guard is armed at all.
    final guard = timeoutMs > 0
        ? IdleTimeoutGuard(timeoutMs, () {
            if (acceptingCallbacks) {
              timedOut = true;
              acceptingCallbacks = false;
              cancelToken?.cancel('Aux call idle timeout');
            }
          })
        : null;

    try {
      // Deliberately await the transport itself, not a callback completer. On
      // timeout the request is cancelled above and fully drained here before
      // this attempt may return and the retry runner may start another one.
      await transport.stream(
        request: _buildRequest(
          config: config,
          isAttemptCurrent: () =>
              acceptingCallbacks &&
              cancelToken?.isCancelled != true &&
              isCurrent?.call() != false,
          messages:
              messages ??
              [
                {'role': 'user', 'content': prompt},
              ],
          maxTokens: maxTokens,
          temperature: temperature,
          omitTopP: omitTopP,
          stream: false,
          requestReasoning: requestReasoning,
          reasoningEffort: reasoningEffort,
          omitReasoning: omitReasoning,
          omitReasoningEffort: omitReasoningEffort,
          receiveTimeoutMs: receiveTimeoutMs,
          captureContext: captureContext,
          completionMetadataSink: requireVisibleText
              ? (metadata) => completion = metadata
              : null,
        ),
        cancelToken: cancelToken,
        onUpdate: (delta, reasoningDelta) {
          if (!acceptingCallbacks ||
              cancelToken?.isCancelled == true ||
              config.nativeSource?.isCurrent == false ||
              config.memoryCustomApi?.isCurrent() == false) {
            return;
          }
          if (delta.isNotEmpty || reasoningDelta?.isNotEmpty == true) {
            guard?.cancel();
          }
        },
        onComplete: (text, reasoning, {rawResponseJson}) {
          guard?.dispose();
          if (!acceptingCallbacks ||
              cancelToken?.isCancelled == true ||
              config.nativeSource?.isCurrent == false ||
              config.memoryCustomApi?.isCurrent() == false) {
            return;
          }
          callbackReceived = true;
          result = text;
          // Handed to the caller even on a "successful" empty answer: a build
          // that parses the text needs the provider payload to explain why
          // there was nothing in it.
          onRawResponse?.call(reasoning, rawResponseJson);
        },
        onError: (error) {
          guard?.dispose();
          if (!acceptingCallbacks || cancelToken?.isCancelled == true) return;
          callbackReceived = true;
          transportError = error;
        },
      );
    } catch (e) {
      if (acceptingCallbacks) transportError = e;
    } finally {
      acceptingCallbacks = false;
      guard?.dispose();
    }
    if (timedOut) {
      throw TimeoutException('Aux call timed out (idle) after ${timeoutMs}ms');
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    if (isCurrent?.call() == false) {
      throw const NativeProviderException(NativeProviderFailure.stale);
    }
    config.nativeSource?.requireCurrent();
    config.memoryCustomApi?.requireCurrent();
    if (transportError != null) throw transportError!;
    if (!callbackReceived) {
      throw StateError('Aux transport ended without a result');
    }
    final text = result ?? '';
    if (requireVisibleText && text.trim().isEmpty) {
      throw AuxEmptyResponse(completion);
    }
    return text;
  }

  /// Streaming variant of [_callOnce]. Calls `transport.stream` with
  /// `stream: true` and forwards accumulated text to [onChunk] on every
  /// delta. Completes with the final accumulated text.
  Future<String> _callStream({
    required AuxApiConfig config,
    required String prompt,
    required int maxTokens,
    required double temperature,
    required int timeoutMs,
    required int receiveTimeoutMs,
    CancelToken? cancelToken,
    void Function(String accumulatedText)? onChunk,
    bool omitReasoning = false,
    bool omitReasoningEffort = true,
    bool requestReasoning = false,
    String? reasoningEffort,
    LlmCaptureContext? captureContext,
    bool Function()? isCurrent,
  }) async {
    _requireNativeScope(config);
    if (config.memoryCustomApi != null) {
      throw const NativeProviderException(NativeProviderFailure.denied);
    }
    final transport = transportPicker(config.protocol);
    final accumulated = StringBuffer();
    String? result;
    Object? transportError;
    var callbackReceived = false;
    var acceptingCallbacks = true;
    var timedOut = false;

    // Idle timeout: cancel the timer on the first chunk (text OR reasoning)
    // so a long (but progressing) generation is never cut off. Mirrors
    // AgentStreamRunner's pattern.
    final guard = IdleTimeoutGuard(timeoutMs, () {
      if (acceptingCallbacks) {
        timedOut = true;
        acceptingCallbacks = false;
        cancelToken?.cancel('Aux stream idle timeout');
      }
    });

    try {
      await transport.stream(
        request: _buildRequest(
          config: config,
          isAttemptCurrent: () =>
              acceptingCallbacks &&
              cancelToken?.isCancelled != true &&
              isCurrent?.call() != false,
          messages: [
            {'role': 'user', 'content': prompt},
          ],
          maxTokens: maxTokens,
          temperature: temperature,
          omitTopP: true,
          stream: true,
          requestReasoning: requestReasoning,
          reasoningEffort: reasoningEffort,
          omitReasoning: omitReasoning,
          omitReasoningEffort: omitReasoningEffort,
          receiveTimeoutMs: receiveTimeoutMs,
          captureContext: captureContext,
        ),
        cancelToken: cancelToken,
        onUpdate: (delta, reasoningDelta) {
          if (!acceptingCallbacks ||
              cancelToken?.isCancelled == true ||
              config.nativeSource?.isCurrent == false) {
            return;
          }
          if (delta.isNotEmpty) {
            guard.cancel();
            accumulated.write(delta);
            final text = accumulated.toString();
            if (onChunk != null) {
              try {
                onChunk(text);
              } catch (_) {
                // Callback errors must not abort the stream.
              }
            }
          } else if (reasoningDelta != null && reasoningDelta.isNotEmpty) {
            guard.cancel();
          }
        },
        onComplete: (text, _, {rawResponseJson}) {
          guard.dispose();
          // Prefer the transport's aggregated text (it may have post-processing
          // like trimming or final newline normalization). Fall back to our
          // own accumulation if the transport returned empty.
          final finalText = text.isNotEmpty ? text : accumulated.toString();
          if (acceptingCallbacks &&
              cancelToken?.isCancelled != true &&
              config.nativeSource?.isCurrent != false) {
            if (onChunk != null && finalText != accumulated.toString()) {
              try {
                onChunk(finalText);
              } catch (_) {}
            }
            callbackReceived = true;
            result = finalText;
          }
        },
        onError: (error) {
          guard.dispose();
          if (acceptingCallbacks && cancelToken?.isCancelled != true) {
            // Flush any partially-accumulated text to the chunk callback so
            // callers that rely on the onChunk side-channel (e.g. the cleaner's
            // _lastStreamedText partial-save) can recover content that arrived
            // before the connection broke. Without this, a mid-stream close
            // after real content deltas would lose them silently.
            final partial = accumulated.toString();
            if (partial.isNotEmpty && onChunk != null) {
              try {
                onChunk(partial);
              } catch (_) {
                // Callback errors must not mask the real transport error.
              }
            }
            callbackReceived = true;
            transportError = error;
          }
        },
      );
    } catch (e) {
      if (acceptingCallbacks) transportError = e;
    } finally {
      acceptingCallbacks = false;
      guard.dispose();
    }
    if (timedOut) {
      throw TimeoutException(
        'Aux stream timed out (idle) after ${timeoutMs}ms',
      );
    }
    if (cancelToken?.isCancelled == true) throw cancelToken!.cancelError!;
    if (isCurrent?.call() == false) {
      throw const NativeProviderException(NativeProviderFailure.stale);
    }
    config.nativeSource?.requireCurrent();
    if (transportError != null) throw transportError!;
    if (!callbackReceived) {
      throw StateError('Aux stream transport ended without a result');
    }
    return result ?? accumulated.toString();
  }
}
