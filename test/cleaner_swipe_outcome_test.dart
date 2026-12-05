import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/features/chat/services/stages/cleaner_swipe_outcome.dart';

void main() {
  test('cleaned and no-change results take precedence over streamed text', () {
    expect(
      CleanerSwipeOutcome.resolve(
        wasCleaned: true,
        status: 'ok',
        streamedText: 'draft',
        hasPreparedSwipe: false,
      ),
      CleanerSwipeOutcome.cleaned,
    );
    expect(
      CleanerSwipeOutcome.resolve(
        wasCleaned: false,
        status: 'ok',
        streamedText: 'draft',
        hasPreparedSwipe: true,
      ),
      CleanerSwipeOutcome.useOriginal,
    );
  });

  test('partial text wins over fallback even without a prepared swipe', () {
    for (final status in ['timeout', 'skipped', 'error']) {
      expect(
        CleanerSwipeOutcome.resolve(
          wasCleaned: false,
          status: status,
          streamedText: 'partial rewrite',
          hasPreparedSwipe: false,
        ),
        CleanerSwipeOutcome.partial,
        reason: status,
      );
    }
  });

  test('empty failures fall back only for a skip or a prepared swipe', () {
    for (final status in ['skipped', 'error', 'timeout', 'disabled']) {
      for (final prepared in [false, true]) {
        expect(
          CleanerSwipeOutcome.resolve(
            wasCleaned: false,
            status: status,
            streamedText: '  \n',
            hasPreparedSwipe: prepared,
          ),
          status == 'skipped' || prepared
              ? CleanerSwipeOutcome.useOriginal
              : CleanerSwipeOutcome.noSwipeAction,
          reason: '$status with prepared swipe: $prepared',
        );
      }
    }
  });
}
