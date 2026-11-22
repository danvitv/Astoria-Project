/// Names reserved for the local reconciliation cache. Native snapshots omit
/// these derived objects; restoring a snapshot builds a fresh cache on demand.
abstract final class SyncIndexSchema {
  static const prefix = 'drift_cloud_sync_reconciliation_';
  static const tables = [
    '${prefix}meta',
    '${prefix}dirty',
    '${prefix}hashes',
    '${prefix}reset',
  ];
  static const sources = [
    'reconciliation_successful_runs',
    'ledger_reconciliation_effects',
    'reconciliation_run_invalidations',
    'lorebook_use_manifests',
    'lorebook_use_manifest_entries',
    'lorebook_use_acceptance_records',
    'card_evolution_collector_runs',
    'card_evolution_observations',
    'card_evolution_claims',
  ];
  static const events = [
    'INSERT',
    'UPDATE',
    'DELETE',
    'before_INSERT',
    'before_UPDATE',
  ];
  static String watcher(String source, String event) =>
      '${prefix}watch_${source}_$event';
}
