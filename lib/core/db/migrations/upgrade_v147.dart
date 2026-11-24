part of '../app_db.dart';

extension _ReconciliationStateStorageMigration on AppDatabase {
  Future<void> _upgradeV147(Migrator m, int from) async {
    if (from >= 147) return;
    await m.createTable(reconciliationStateStorageRows);
    await m.createTable(reconciliationStateCheckpointRows);
    await m.createTable(reconciliationStateTransitionRows);
    await _installReconciliationStateStorage();
  }

  Future<void> _installReconciliationStateStorage() async {
    // Verification does not hold a Drift transaction. Any committed mutation
    // of its inputs cancels the ticket, including INSERT OR REPLACE when the
    // implicit delete would not fire triggers. No per-run rows accumulate.
    await customStatement('''
      CREATE TABLE IF NOT EXISTS reconciliation_publication_ticket (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        token TEXT NOT NULL
      )
    ''');
    for (final (table, suffix) in const [
      ('reconciliation_successful_runs', 'run'),
      ('ledger_reconciliation_effects', 'effect'),
      ('reconciliation_state_storage_rows', 'marker'),
      ('reconciliation_state_checkpoint_rows', 'checkpoint'),
      ('reconciliation_state_transition_rows', 'transition'),
    ]) {
      for (final event in ['INSERT', 'UPDATE', 'DELETE']) {
        await customStatement('''
          CREATE TRIGGER IF NOT EXISTS reconciliation_publication_${suffix}_${event.toLowerCase()}
          AFTER $event ON $table BEGIN
            DELETE FROM reconciliation_publication_ticket WHERE singleton = 1;
          END
        ''');
      }
    }
    // The only permitted rewrite retires the four redundant snapshots after
    // publication. All identity and integrity evidence stays immutable.
    await customStatement(
      'DROP TRIGGER IF EXISTS ledger_reconciliation_effects_no_update',
    );
    await customStatement('''
      CREATE TRIGGER ledger_reconciliation_effects_no_update
      BEFORE UPDATE ON ledger_reconciliation_effects
      WHEN NOT (
        NEW.run_id = OLD.run_id AND NEW.session_id = OLD.session_id
        AND NEW.actual_effects_json = OLD.actual_effects_json
        AND NEW.before_state_hash = OLD.before_state_hash
        AND NEW.after_state_hash = OLD.after_state_hash
        AND NEW.effects_hash = OLD.effects_hash AND NEW.created_at = OLD.created_at
        AND NEW.before_ledger_json = '[]' AND NEW.after_ledger_json = '[]'
        AND NEW.before_knowledge_json = '[]' AND NEW.after_knowledge_json = '[]'
        AND EXISTS (
          SELECT 1 FROM reconciliation_state_transition_rows t
          JOIN reconciliation_state_storage_rows s ON s.session_id = t.session_id
          WHERE s.is_published = 1 AND s.format_version = 1
            AND t.run_id = OLD.run_id AND t.session_id = OLD.session_id
            AND t.run_ordinal <= s.migrated_run_count
            AND t.before_state_hash = OLD.before_state_hash
            AND t.after_state_hash = OLD.after_state_hash
            AND t.effects_hash = OLD.effects_hash
        )
      ) BEGIN
        SELECT RAISE(ABORT, 'ledger_reconciliation_effects is immutable');
      END
    ''');
    // Kept explicit because backup/import and retained executor connections do
    // not all enable SQLite foreign keys uniformly.
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS reconciliation_state_session_delete
      AFTER DELETE ON chat_sessions BEGIN
        DELETE FROM reconciliation_state_storage_rows
          WHERE session_id = OLD.session_id;
        DELETE FROM reconciliation_state_checkpoint_rows
          WHERE session_id = OLD.session_id;
        DELETE FROM reconciliation_state_transition_rows
          WHERE session_id = OLD.session_id;
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS reconciliation_state_marker_delete
      AFTER DELETE ON reconciliation_state_storage_rows BEGIN
        DELETE FROM reconciliation_state_checkpoint_rows
          WHERE session_id = OLD.session_id;
        DELETE FROM reconciliation_state_transition_rows
          WHERE session_id = OLD.session_id;
      END
    ''');
    await customStatement('''
      CREATE TRIGGER IF NOT EXISTS reconciliation_state_effect_delete
      AFTER DELETE ON ledger_reconciliation_effects BEGIN
        DELETE FROM reconciliation_state_storage_rows
          WHERE session_id = OLD.session_id AND is_published = 0;
      END
    ''');
  }
}
