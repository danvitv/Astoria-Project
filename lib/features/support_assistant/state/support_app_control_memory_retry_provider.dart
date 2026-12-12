import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/llm/memory_retrieval_mode.dart';
import '../../../core/state/db_provider.dart';
import '../../../core/state/memory_settings_provider.dart';
import '../services/app_control/native/support_native_domain_sources.dart';
import '../services/app_control/native/support_native_memory_retry_adapter.dart';

SupportNativeMemoryRetryAdapter supportNativeMemoryRetry(
  Ref ref,
  SupportNativeDomainSources sources,
) {
  final batch = ref.watch(memoryConsolidationBatchProvider);
  var modeRevision = 0;
  ref.listen(memoryGlobalSettingsProvider, (previous, next) {
    if (previous?.enabled != next.enabled ||
        previous?.memoryMode != next.memoryMode) {
      modeRevision++;
    }
  });
  return SupportNativeMemoryRetryAdapter(
    sources: sources,
    loadedQueue: (sessionId) {
      final provider = memoryConsolidationSessionJobsProvider(sessionId);
      if (!ref.mounted || !ref.exists(provider)) return null;
      return ref.read(provider).asData?.value;
    },
    captureModeGuard: () {
      if (!ref.mounted) return null;
      final global = ref.read(memoryGlobalSettingsProvider);
      if (!global.enabled ||
          !MemoryRetrievalMode.fromValue(
            global.memoryMode,
          ).isConsolidationMode) {
        return null;
      }
      final revision = modeRevision;
      return () => ref.mounted && revision == modeRevision;
    },
    observeRetry: (job, number, current) => batch.observeFailedRetry(
      job,
      packageNumber: number,
      isCurrent: current,
    ),
    holdRetry: (plan, current) =>
        batch.holdFailedRetry(plan, isCurrent: current),
  );
}
