import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

/// The standard Dio IO adapter has no callback between opening the connection
/// and writing its headers. This single-request adapter guards that boundary.
final class GuardedNativeIoAdapter implements HttpClientAdapter {
  GuardedNativeIoAdapter(
    this._check, {
    HttpClient Function()? createClient,
    this.direct = false,
    this.admitWrite,
  }) : _createClient = createClient ?? HttpClient.new;

  final void Function() _check;
  final HttpClient Function() _createClient;
  final bool direct;
  final Future<void> Function(void Function() write)? admitWrite;
  HttpClient? _client;
  bool _closed = false;

  void _requireOpen() {
    if (_closed) throw StateError('Native request admission ended.');
    _check();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final client = _client = _createClient();
    if (direct) client.findProxy = (_) => 'DIRECT';
    if (_closed) client.close(force: true);
    // Failure and cancellation abort the request instead of sending it via close().
    // ignore: close_sinks
    HttpClientRequest? pending;
    void cancel() {
      pending?.abort();
      close(force: true);
    }

    cancelFuture?.then<void>((_) => cancel()).ignore();
    try {
      _requireOpen();
      final admit = admitWrite;
      // Guarded callers need fully materialized bytes. addStream would defer
      // consuming the body until after the admission callback has returned.
      final upload = admit == null || requestStream == null
          ? null
          : await _withTimeout(
              requestStream.fold(BytesBuilder(copy: true), (bytes, chunk) {
                bytes.add(chunk);
                return bytes;
              }),
              options.sendTimeout,
            );
      _requireOpen();
      client.connectionTimeout = options.connectTimeout;
      final opening = client.openUrl(options.method, options.uri);
      final request = await _withTimeout(opening, options.connectTimeout);
      pending = request;
      if (admit != null) request.done.ignore();
      _requireOpen();
      void configureHeaders() {
        _requireOpen();
        request.followRedirects = false;
        request.maxRedirects = 0;
        request.persistentConnection = false;
        for (final header in options.headers.entries) {
          final Object? value = header.value;
          if (value != null) request.headers.set(header.key, value);
        }
      }

      final Future<HttpClientResponse> receiving;
      if (admit == null) {
        configureHeaders();
        if (requestStream != null) {
          await _withTimeout(
            request.addStream(requestStream),
            options.sendTimeout,
          );
          _check();
        }
        receiving = request.close();
      } else {
        final body = upload?.takeBytes();
        Future<HttpClientResponse>? started;
        var open = true;
        try {
          await admit(() {
            if (!open || _closed || started != null) {
              throw StateError('Native request admission ended.');
            }
            configureHeaders();
            request.bufferOutput = false;
            if (body != null) request.add(body);
            started = request.close();
            started!.ignore();
          });
        } finally {
          open = false;
        }
        receiving = started ?? (throw StateError('Native request denied.'));
      }
      final response = await _withTimeout(receiving, options.receiveTimeout);
      _check();
      final headers = <String, List<String>>{};
      response.headers.forEach((name, values) => headers[name] = values);
      final stream = response.cast<Uint8List>();
      final receiveTimeout = options.receiveTimeout;
      return ResponseBody(
        admit != null &&
                receiveTimeout != null &&
                receiveTimeout > Duration.zero
            ? stream.timeout(receiveTimeout)
            : stream,
        response.statusCode,
        headers: headers,
        isRedirect: response.isRedirect,
      );
    } catch (_) {
      cancel();
      rethrow;
    }
  }

  static Future<T> _withTimeout<T>(Future<T> future, Duration? timeout) =>
      timeout == null || timeout <= Duration.zero
      ? future
      : future.timeout(timeout);

  @override
  void close({bool force = false}) {
    _closed = true;
    _client?.close(force: force);
    _client = null;
  }
}
