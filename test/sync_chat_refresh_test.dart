import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Body of the method named [signature] in [source], by brace matching.
String _methodBody(String source, String signature) {
  final start = source.indexOf(signature);
  expect(start, greaterThan(-1), reason: 'missing $signature');
  final asyncStart = source.indexOf('async {', start);
  expect(asyncStart, greaterThanOrEqualTo(start), reason: 'missing body');
  final open = asyncStart + 'async '.length;
  var depth = 0;
  for (var i = open; i < source.length; i++) {
    if (source[i] == '{') depth++;
    if (source[i] == '}') {
      depth--;
      if (depth == 0) return source.substring(open, i + 1);
    }
  }
  fail('unbalanced braces after $signature');
}

void main() {
  // A pull writes chat sessions straight into the database, past the two
  // layers that serve them: `ChatSessionService` keeps a static, process-
  // lifetime cache, and `ChatNotifier` reads its session once in `build()` and
  // calls `keepAlive()`, so neither ever notices. That is what was reported —
  // freshly pulled messages appearing only after the app was closed and
  // reopened, because killing the process was the only thing that cleared
  // either one. Both are dropped here now; this is what keeps them dropped.
  String controller() => File(
    'lib/features/cloud_sync/services/sync_controller.dart',
  ).readAsStringSync();

  test('a sync pull drops both in-memory chat layers', () {
    final refresh = _methodBody(
      controller(),
      'Future<void> refreshDataProvidersAfterPull(',
    );
    expect(refresh, contains('ChatSessionService.clearCache()'));
    expect(refresh, contains('invalidate(chatProvider, asReload: true)'));
  });

  test('every manual sync that pulls runs the refresh', () {
    // Both pull-capable modes share the same post-operation publication. A
    // push can reach it only when its preflight detects a conflict.
    final doSync = _methodBody(
      controller(),
      "Future<String?> doSync(String mode)",
    );
    expect(
      doSync,
      matches(RegExp(r"case 'pull':\s*pending = owned\.fullPull\(")),
    );
    expect(
      doSync,
      matches(RegExp(r"case 'full':\s*pending = owned\.fullSync\(")),
    );
    expect(
      doSync,
      matches(
        RegExp(
          r"await pending;[\s\S]*?if \(mode != 'push' \|\| owned\.status == SyncStatus\.conflict\)\s*\{\s*"
          r'await refreshDataProvidersAfterPull\(isCurrent: current\);',
        ),
      ),
    );
  });

  test('the pull still writes chat sessions behind those layers', () {
    // The guard above only matters while this is true. If a pull ever starts
    // going through the notifier instead, revisit it rather than deleting it.
    final engine = File(
      'lib/features/cloud_sync/services/sync_engine.dart',
    ).readAsStringSync();
    expect(engine, contains('final session = ChatSession.fromJson(data);'));
    expect(engine, contains('_chatRepo.put(session)'));
  });
}
