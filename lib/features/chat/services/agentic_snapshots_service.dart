import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/db/repositories/tracker_snapshot_repo.dart';
import '../../../core/state/db_provider.dart';

final agenticSnapshotsServiceProvider = Provider<AgenticSnapshotsService>((
  ref,
) {
  return AgenticSnapshotsService(ref.watch(trackerSnapshotRepoProvider));
});

class AgenticSnapshotsService {
  const AgenticSnapshotsService(this._repo);

  final TrackerSnapshotRepo _repo;

  TrackerSnapshotPager openPager(String sessionId) =>
      _repo.openPager(sessionId);
}
