import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/cloud_sync/cloud_adapter.dart';
import 'package:glaze_flutter/features/cloud_sync/services/dropbox/dropbox_adapter.dart';
import 'package:glaze_flutter/features/cloud_sync/services/dropbox/dropbox_auth.dart';
import 'package:glaze_flutter/core/credentials/cloud_oauth_record.dart';

import 'credentials/cloud_oauth_fixture.dart';

class _DropboxResponseAdapter implements HttpClientAdapter {
  _DropboxResponseAdapter(this.body, this.status, this.inspect);

  final String body;
  final int status;
  final void Function(RequestOptions)? inspect;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    inspect?.call(options);
    return ResponseBody.fromString(
      body,
      status,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
        if (options.extra['revision'] != null)
          'Dropbox-API-Result': [
            jsonEncode({'rev': options.extra['revision']}),
          ],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<DropboxAdapter> dropboxWithResponse(
    String body, {
    int status = 409,
    void Function(RequestOptions)? inspect,
  }) async {
    final fixture = await CloudOAuthFixture.create();
    addTearDown(fixture.redaction.dispose);
    final owner = fixture.owner(CloudOAuthProvider.dropbox);
    await owner.store(
      CloudOAuthPair(
        accessToken: 'test-token',
        refreshToken: 'test-refresh',
        expiresAt: DateTime.now()
            .add(const Duration(hours: 1))
            .millisecondsSinceEpoch,
      ),
      owner.beginOperation(),
    );
    final auth = DropboxAuth(credentials: owner);
    final dio = Dio()
      ..httpClientAdapter = _DropboxResponseAdapter(body, status, inspect);
    addTearDown(auth.dispose);
    return DropboxAdapter(auth, dio: dio);
  }

  test(
    'conditional Dropbox publication never falls back on conflict',
    () async {
      final modes = <Object?>[];
      final dropbox = await dropboxWithResponse(
        '{}',
        inspect: (options) {
          final args = jsonDecode(options.headers['Dropbox-API-Arg'] as String);
          expect(args['strict_conflict'], isTrue);
          expect(args['autorename'], isFalse);
          modes.add(args['mode']);
        },
      );
      for (final revision in [null, '123456789']) {
        await expectLater(
          dropbox.uploadConditional(
            '/Astoria-dev/manifest.json',
            '{}',
            expectedRevision: revision,
          ),
          throwsStateError,
        );
      }
      expect(modes, [
        'add',
        {'.tag': 'update', 'update': '123456789'},
      ]);
    },
  );

  test('versioned Dropbox read pairs bytes with response revision', () async {
    final dropbox = await dropboxWithResponse(
      '{"version":18}',
      status: 200,
      inspect: (options) => options.extra['revision'] = 'abc123456',
    );
    final snapshot = await dropbox.downloadVersioned(
      '/Astoria-dev/manifest.json',
    );
    expect(snapshot, (data: '{"version":18}', revision: 'abc123456'));
  });

  test('versioned Dropbox read rejects missing revision', () async {
    final dropbox = await dropboxWithResponse('{}', status: 200);
    await expectLater(
      dropbox.downloadVersioned('/Astoria-dev/manifest.json'),
      throwsStateError,
    );
  });

  const missing =
      '{"error_summary":"path/not_found/...",'
      '"error":{".tag":"path","path":{".tag":"not_found"}}}';

  test('Ledger inventory lists metadata under the dev folder only', () async {
    final dropbox = await dropboxWithResponse(
      '{"entries":[{".tag":"file","name":"run.json",'
      '"path_display":"/dev/reconciliation_state/run.json","size":123}],'
      '"has_more":false}',
      status: 200,
      inspect: (options) {
        expect(options.uri.path, '/2/files/list_folder');
        expect(jsonDecode(options.data as String), {
          'path': '/dev/reconciliation_state',
          'recursive': true,
        });
      },
    );
    final file = (await dropbox.listLedgerInventory()).single;
    expect(file.path, '/reconciliation_state/run.json');
    expect(file.sizeBytes, 123);
  });

  test('missing binary returns CloudFileNotFoundException', () async {
    final dropbox = await dropboxWithResponse(missing);

    await expectLater(
      dropbox.downloadBinary('/Astoria-dev/gallery/card/avatar.png'),
      throwsA(isA<CloudFileNotFoundException>()),
    );
  });

  test('missing JSON returns CloudFileNotFoundException', () async {
    final dropbox = await dropboxWithResponse(missing);

    await expectLater(
      dropbox.download('/Astoria-dev/manifest.json'),
      throwsA(isA<CloudFileNotFoundException>()),
    );
  });

  test('another Dropbox 409 is not treated as a missing file', () async {
    final dropbox = await dropboxWithResponse(
      jsonEncode({
        'error_summary': 'path/restricted_content/...',
        'error': {
          '.tag': 'path',
          'path': {'.tag': 'restricted_content'},
        },
      }),
    );

    await expectLater(
      dropbox.downloadBinary('/Astoria-dev/gallery/card/avatar.png'),
      throwsA(isA<DioException>()),
    );
  });
}
