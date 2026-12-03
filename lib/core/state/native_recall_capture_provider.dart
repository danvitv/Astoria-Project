import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../preferences/native_recall_capture_key.dart';
import 'shared_prefs_provider.dart';

final nativeRecallCaptureProvider =
    AsyncNotifierProvider<NativeRecallCaptureSetting, bool>(
      NativeRecallCaptureSetting.new,
    );

class NativeRecallCaptureSetting extends AsyncNotifier<bool> {
  @override
  Future<bool> build() async {
    final prefs = await ref.watch(sharedPreferencesProvider.future);
    return prefs.get(nativeRecallCaptureKey) == true;
  }

  Future<void> setEnabled(bool enabled) async {
    if (state.isLoading) {
      try {
        await future;
      } catch (_) {
        // Still allow an explicit setting change after a failed read.
      }
      if (!ref.mounted || state.isLoading) return;
    }
    state = const AsyncLoading();
    state = await AsyncValue.guard(() async {
      final prefs = await ref.read(sharedPreferencesProvider.future);
      if (!await prefs.setBool(nativeRecallCaptureKey, enabled)) {
        throw StateError('Could not save Recall capture setting');
      }
      return enabled;
    });
  }
}
