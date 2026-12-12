import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../../../core/credentials/credential_vault.dart';
import 'xai_image_io_adapter.dart';

/// Do not modify the shared client's adapter: each operation gets a guard
/// with its own immutable route and credential lease.
Future<T> dispatchXaiImageRequest<T>({
  required Dio dio,
  required String url,
  required String method,
  required String key,
  required void Function() checkCurrent,
  CancelToken? cancelToken,
  bool requireDirectHttps = false,
  required Future<T> Function(Dio) request,
}) async {
  final client = dio.clone();
  final adapter = _XaiImageDispatch(
    dio.httpClientAdapter,
    url,
    method,
    key,
    checkCurrent,
    cancelToken,
    requireDirectHttps,
  );
  client.httpClientAdapter = adapter;
  try {
    final response = await request(client);
    checkCurrent();
    if (!adapter.dispatched) throw const CredentialVaultAdmissionDenied();
    return response;
  } finally {
    client.close(force: true);
  }
}

final class _XaiImageDispatch implements HttpClientAdapter {
  _XaiImageDispatch(
    this._inner,
    this._url,
    this._method,
    this._key,
    this._checkCurrent,
    this._cancelToken,
    this._requireDirectHttps,
  );

  final HttpClientAdapter _inner;
  final String _url, _method, _key;
  final void Function() _checkCurrent;
  final CancelToken? _cancelToken;
  final bool _requireDirectHttps;
  bool _closed = false;
  XaiImageIoAdapter? _native;
  bool dispatched = false;

  void _check() {
    if (_closed) throw const CredentialVaultAdmissionDenied();
    if (_cancelToken?.isCancelled == true) throw _cancelToken!.cancelError!;
    _checkCurrent();
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancelFuture,
  ) async {
    // The IO adapter reads options again after opening the connection. Do not
    // let references retained by an interceptor mutate the admitted options.
    final request = options.copyWith();
    final authentication = request.headers.entries.where(
      (entry) => entry.key.toLowerCase() == 'authorization',
    );
    final overridesDestination = request.headers.keys.any(
      (key) => const {
        'host',
        ':authority',
        'proxy-authorization',
      }.contains(key.toLowerCase()),
    );
    if (_closed ||
        dispatched ||
        request.method != _method ||
        request.uri.toString() != _url ||
        (_requireDirectHttps && request.uri.scheme != 'https') ||
        request.followRedirects ||
        request.maxRedirects != 0 ||
        !identical(request.cancelToken, _cancelToken) ||
        overridesDestination ||
        authentication.length != 1 ||
        authentication.single.value != 'Bearer $_key') {
      throw const CredentialVaultAdmissionDenied();
    }
    _check();
    dispatched = true;
    final inner = _inner;
    if (inner is IOHttpClientAdapter) {
      if (inner.validateCertificate != null ||
          (_requireDirectHttps && inner.createHttpClient != null)) {
        throw const CredentialVaultAdmissionDenied();
      }
      final native = _native = XaiImageIoAdapter(
        _check,
        createClient: inner.createHttpClient,
        direct: _requireDirectHttps,
      );
      return native.fetch(request, body, cancelFuture);
    }
    // Non-IO adapters are trusted transport fixtures supplied by native callers.
    return inner.fetch(request, body, cancelFuture);
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    _native?.close(force: force);
  }
}
