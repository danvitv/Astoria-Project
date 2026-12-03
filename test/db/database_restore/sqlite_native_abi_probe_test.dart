import 'package:flutter_test/flutter_test.dart';

import 'restore_test_environment.dart';
import 'sqlite_native_abi_probe.dart';

void main() {
  test(
    'SQLite restore ABI shipped module exposes required native controls',
    () {
      final status = probeSqliteNativeRestoreAbi(
        approvedTempRoot: restoreTestScratchRoot,
      );
      expect(status, SqliteNativeAbiStatus.supported);
    },
  );
}
