import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:glaze_flutter/core/models/preset.dart';
import 'package:glaze_flutter/core/state/global_regex_provider.dart';
import 'package:glaze_flutter/core/state/shared_prefs_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'edits queued during hydration preserve existing global regexes',
    () async {
      const key = 'gz_global_regex_scripts';
      SharedPreferences.setMockInitialValues({
        key: '[{"id":"existing","name":"Existing","regex":"x"}]',
      });
      final prefs = await SharedPreferences.getInstance();
      final hydration = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          sharedPreferencesProvider.overrideWith((ref) => hydration.future),
        ],
      );
      addTearDown(container.dispose);

      final notifier = container.read(globalRegexProvider.notifier);
      final first = notifier.addRegex(
        const PresetRegex(id: 'first', name: 'First', regex: 'y'),
      );
      final second = notifier.importFromJsBackup([
        {'id': 'second', 'name': 'Second', 'regex': 'z'},
      ]);
      expect(container.read(globalRegexProvider).isLoading, isTrue);
      hydration.complete(prefs);
      await Future.wait([first, second]);

      final expected = ['existing', 'first', 'second'];
      expect(
        container.read(globalRegexProvider).requireValue.map((e) => e.id),
        expected,
      );
      expect(
        (jsonDecode(prefs.getString(key)!) as List).map((e) => e['id']),
        expected,
      );
    },
  );
}
