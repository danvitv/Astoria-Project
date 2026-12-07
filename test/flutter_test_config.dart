import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  if (binding is AutomatedTestWidgetsFlutterBinding) {
    // testWidgets otherwise overrides dart_test.yaml with Flutter's 10 minutes.
    binding.defaultTestTimeout = const Timeout(Duration(minutes: 2));
  }
  await testMain();
}
