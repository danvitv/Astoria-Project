part of '../app_db.dart';

extension _ChatMessageStorageMigration on AppDatabase {
  Future<void> _installChatMessageStagingLifecycle() async {
    // A legacy edit or clear makes any incomplete copy obsolete, including
    // copies of messages the user deleted. Publication creates active state
    // before clearing the source, all in one transaction.
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS chat_message_staging_source_update
      AFTER UPDATE OF messages_json ON chat_sessions
      WHEN OLD.messages_json IS NOT NEW.messages_json
        AND NOT EXISTS(SELECT 1 FROM chat_message_storage_rows
          WHERE session_id=OLD.session_id)
      BEGIN
        DELETE FROM chat_message_rows WHERE session_id=OLD.session_id;
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS chat_message_staging_no_update
      BEFORE UPDATE ON chat_message_rows
      WHEN NOT EXISTS(SELECT 1 FROM chat_message_storage_rows
        WHERE session_id=OLD.session_id)
      BEGIN SELECT RAISE(ABORT, 'Staged chat rows are immutable'); END
    ''');
  }

  Future<void> _upgradeV145(Migrator m, int from) async {
    if (from >= 145) return;
    await m.createTable(chatMessageStorageRows);
    await m.createTable(chatMessageRows);
    await _installChatMessageStorageLifecycle();
    await _installHistoryInvalidation();
  }

  Future<void> _installChatMessageStorageLifecycle() async {
    // Foreign keys are not enabled uniformly on every retained/imported
    // connection. Keep row-backed history from surviving its owning session.
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS chat_message_rows_session_delete
      AFTER DELETE ON chat_sessions BEGIN
        DELETE FROM chat_message_rows WHERE session_id = OLD.session_id;
        DELETE FROM chat_message_storage_rows WHERE session_id = OLD.session_id;
      END
    ''');
    // State removal is an explicit fallback/repair operation. Its inactive and
    // active generations must disappear together even without FK enforcement.
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS chat_message_rows_state_delete
      AFTER DELETE ON chat_message_storage_rows BEGIN
        DELETE FROM chat_message_rows WHERE session_id = OLD.session_id;
      END
    ''');
  }
}
