import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/llm/transport/guarded_native_io_adapter.dart';

void main() {
  test(
    'admits headers and body only after open and never waits for response inside admission',
    () async {
      final client = _Client();
      final request = _Request();
      final admitted = Completer<void>();
      final adapter = GuardedNativeIoAdapter(
        () {},
        createClient: () => client,
        admitWrite: (write) async {
          expect(request.operations, isEmpty);
          write();
          expect(request.operations, ['headers', 'body', 'close']);
          admitted.complete();
        },
      );
      addTearDown(() => adapter.close(force: true));
      final response = adapter.fetch(
        RequestOptions(
          path: 'https://test.invalid/exact',
          method: 'POST',
          headers: {'Authorization': 'Bearer fixture'},
        ),
        Stream.value(Uint8List.fromList([1, 2, 3])),
        null,
      );
      await client.opening.future;
      expect(admitted.isCompleted, isFalse);
      client.opened.complete(request);
      await admitted.future;
      expect(request.response.isCompleted, isFalse);
      request.response.completeError(StateError('synthetic completion'));
      await expectLater(response, throwsStateError);
    },
  );

  test('staleness while opening writes no headers or body', () async {
    final client = _Client();
    final request = _Request();
    var current = true;
    final adapter = GuardedNativeIoAdapter(
      () {
        if (!current) throw StateError('retired');
      },
      createClient: () => client,
      admitWrite: (_) async => fail('Admission reached the retired request'),
    );
    final response = adapter.fetch(
      RequestOptions(path: 'https://test.invalid/exact', method: 'POST'),
      Stream.value(Uint8List.fromList([4])),
      null,
    );
    await client.opening.future;
    current = false;
    client.opened.complete(request);
    await expectLater(response, throwsStateError);
    expect(request.operations, ['abort']);
  });
}

final class _Client implements HttpClient {
  final opening = Completer<void>();
  final opened = Completer<HttpClientRequest>();

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    opening.complete();
    return opened.future;
  }

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Request implements HttpClientRequest {
  final operations = <String>[];
  final response = Completer<HttpClientResponse>();

  @override
  Future<HttpClientResponse> get done => response.future;

  @override
  HttpHeaders get headers {
    operations.add('headers');
    return _Headers();
  }

  @override
  bool followRedirects = true;
  @override
  int maxRedirects = 5;
  @override
  bool persistentConnection = true;
  @override
  bool bufferOutput = true;

  @override
  void add(List<int> data) {
    expect(bufferOutput, isFalse);
    expect(followRedirects, isFalse);
    expect(maxRedirects, 0);
    expect(data, [1, 2, 3]);
    operations.add('body');
  }

  @override
  Future<HttpClientResponse> close() {
    operations.add('close');
    return done;
  }

  @override
  void abort([Object? exception, StackTrace? stackTrace]) {
    operations.add('abort');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Headers implements HttpHeaders {
  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
