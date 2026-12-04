import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/cloud_sync/sync_provider.dart';

void main() {
  test('local diagnostics do not initialize the sync service', () {
    var starts = 0;
    final container = ProviderContainer(
      overrides: [
        syncServiceProvider.overrideWith((ref) async {
          starts++;
          throw StateError('Sync must not start for diagnostics');
        }),
      ],
    );
    addTearDown(container.dispose);

    final observation = container.read(cloudSyncLocalReaderProvider)();
    expect(observation.facts, isNull);
    expect(observation.isCurrent(), isTrue);
    expect(starts, 0);
  });
}
