import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

/// The standard Dio IO adapter has no callback between opening the connection
/// and writing its headers. This single-request adapter guards that boundary.
final class XaiImageIoAdapter implements HttpClientAdapter {
  XaiImageIoAdapter(
    this._check, {
    HttpClient Function()? createClient,
    this.direct = false,
  }) : _createClient = createClient ?? HttpClient.new;

  final void Function() _check;
  final HttpClient Function() _createClient;
  final bool direct;
  HttpClient? _client;
  bool _closed = false;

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
      _check();
      client.connectionTimeout = options.connectTimeout;
      final opening = client.openUrl(options.method, options.uri);
      final request = await _withTimeout(opening, options.connectTimeout);
      pending = request;
      _check(); // No await from here to setting headers and starting the send.
      request.followRedirects = false;
      request.maxRedirects = 0;
      request.persistentConnection = false;
      for (final header in options.headers.entries) {
        final Object? value = header.value;
        if (value != null) request.headers.set(header.key, value);
      }
      if (requestStream != null) {
        await _withTimeout(
          request.addStream(requestStream),
          options.sendTimeout,
        );
        _check();
      }
      final response = await _withTimeout(
        request.close(),
        options.receiveTimeout,
      );
      _check();
      final headers = <String, List<String>>{};
      response.headers.forEach((name, values) => headers[name] = values);
      return ResponseBody(
        response.cast<Uint8List>(),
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
