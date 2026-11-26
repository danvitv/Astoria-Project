part of '../app_db.dart';

extension _LorebookEntrySnapshotMigration on AppDatabase {
  Future<void> _upgradeV148(Migrator m, int from) async {
    if (from >= 148) return;
    await m.createTable(lorebookEntrySnapshots);
    // Existing manifests stay logical until the storage runner compacts them;
    // the trigger replacement and the lookup index are installed by
    // _ensureSchemaIntegrity, which runs after every create and upgrade.
  }
}
