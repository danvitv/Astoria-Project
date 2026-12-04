/// Finite process-local evidence. None of these values attest remote state.
enum CloudSyncPhase { idle, syncing, error, conflict }

enum CloudSyncBackend { dropbox, gdrive }

typedef CloudSyncFacts = ({
  CloudSyncBackend backend,
  CloudSyncPhase phase,
  bool connected,
  bool hasConflicts,
  int? lastSyncEpochMilliseconds,
});

final class CloudSyncObservation {
  const CloudSyncObservation(this.facts, this.isCurrent);

  final CloudSyncFacts? facts;
  final bool Function() isCurrent;

  Map<String, Object?> toProjection() {
    final facts = this.facts;
    if (facts == null) return {'status': 'local_sync_service_unavailable'};
    return {
      'scope': 'local_sync_service_only',
      'selectedProvider': facts.backend.name,
      'operationStatus': facts.phase.name,
      'localConnection': facts.connected ? 'connected' : 'not_connected',
      'providerAuthValidity': 'unknown_not_checked',
      'localConflictsPresent': facts.hasConflicts,
      'lastRecordedSyncEpochMilliseconds': facts.lastSyncEpochMilliseconds,
      'lastSyncScope': 'app_wide_not_provider_or_entity_specific',
      'memoryEventCloudPresence': 'unknown',
      'remoteConvergence': 'unknown',
    };
  }
}
