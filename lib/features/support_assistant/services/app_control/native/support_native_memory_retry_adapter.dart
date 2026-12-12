import '../../../../../core/db/app_db.dart';
import '../../../../../core/db/repositories/memory_consolidation_job_repo.dart';
import '../../../../../core/services/memory_consolidation_batch_service.dart';
import '../../../../chat/state/chat_native_owner_registry.dart';
import '../../../models/support_app_action.dart';
import '../support_app_repair_runtime.dart';
import 'support_native_domain_sources.dart';

/// Discovery issues opaque, run-local handles only from the loaded native
/// Memory Books queue. Neither a session ID nor a job ID is accepted as input.
final class SupportNativeMemoryRetryAdapter implements SupportAppActionAdapter {
  SupportNativeMemoryRetryAdapter({
    required this.sources,
    required this.loadedQueue,
    required this.captureModeGuard,
    required this.observeRetry,
    required this.holdRetry,
  });

  static const discoverAction = 'astoria_memory_failed_packages';
  static const retryAction = 'astoria_memory_package_retry';

  final SupportNativeDomainSources sources;
  final List<MemoryConsolidationJobRow>? Function(String sessionId) loadedQueue;
  final bool Function()? Function() captureModeGuard;
  final Future<MemoryConsolidationRetryPlan?> Function(
    MemoryConsolidationJobRow job,
    int packageNumber,
    bool Function() current,
  )
  observeRetry;
  final Future<bool> Function(
    MemoryConsolidationRetryPlan plan,
    bool Function() current,
  )
  holdRetry;

  final _handles = Expando<(String, _PackageObservation)>();
  final _consumed = Expando<bool>();

  static final _definitions = [
    SupportAppActionDefinition(
      name: discoverAction,
      description:
          'Find only the failed package at the exact number written by the user '
          'in the original native Memory Books session. Empty arguments. '
          'Event rebuilds are unavailable. Returns at most one temporary handle for this Send.',
      risk: SupportAppActionRisk.metadata,
    ),
    SupportAppActionDefinition(
      name: retryAction,
      description:
          'Stage one failed Memory consolidation package named by the user for retry. '
          'Use only its handle returned by astoria_memory_failed_packages in '
          'this Send. Exact native confirmation is required. May stage a '
          'verified subset and retire the original. This is local only; '
          'the user must separately start it from the native Memory Books queue. '
          'No Undo.',
      risk: SupportAppActionRisk.destructive,
      fields: {
        'handle': const SupportAppActionField.text(
          64,
          pattern: r'^memory-retry-[a-f0-9]{32}$',
        ),
      },
      requiredFields: {'handle'},
    ),
  ];

  @override
  List<SupportAppActionDefinition> get definitions => _definitions;

  @override
  Future<SupportAppPreparedAction?> prepare(
    String action,
    Map<String, Object?> arguments,
    SupportAppActionContext context,
  ) async {
    if (!context.current ||
        context.domainRoot == null ||
        context.memoryRetryNumber == null ||
        context.currentMemorySession?.call() == null ||
        _consumed[context] == true ||
        !sources.isOriginalOwnerCurrent()) {
      return null;
    }
    if (action == discoverAction && _definitions.first.accepts(arguments)) {
      return _discover(context);
    }
    if (action != retryAction || !_definitions.last.accepts(arguments)) {
      return null;
    }
    final handle = arguments['handle']! as String;
    final issued = _handles[context];
    if (issued == null || issued.$1 != handle) return null;
    _consumed[context] = true;
    final observed = issued.$2;
    final sessionId = observed.job.sessionId;
    final modeCurrent = captureModeGuard();
    if (modeCurrent == null) return null;
    bool nativeCurrent() =>
        modeCurrent() &&
        sessionId == context.currentMemorySession?.call() &&
        _retains(observed);
    bool preparationCurrent() =>
        context.current &&
        nativeCurrent() &&
        observed.owner.queue.isIdle &&
        observed.source.current;
    if (!preparationCurrent()) return null;

    final plan = await observeRetry(
      observed.job,
      observed.packageNumber,
      preparationCurrent,
    );
    if (plan == null || !preparationCurrent()) return null;
    return SupportAppPreparedAction(
      target: observed.job.id,
      observation: plan,
      observationIsCurrent: preparationCurrent,
      preview: {
        'sessionId': sessionId,
        'packageNumber': observed.packageNumber,
        'version': plan.job.version,
        'sourceCount': plan.sourceCount,
        'retryCount': plan.retryCount,
        'retiresOriginal': plan.retiresOriginal,
        'revivesReplacement': plan.revivesReplacement,
      },
      execute: (admitted) async {
        final publication = context.domainPublication(sessionId);
        bool current() =>
            admitted() &&
            nativeCurrent() &&
            publication != null &&
            observed.owner.queue.isCurrentPublication(publication) &&
            context.domainEffectForSession(sessionId) &&
            context.domainEffectForOperation(
              SupportAppDomainOperation.memoryPackageRetry,
            ) &&
            context.domainEffectMatches(observed.job.id, plan);
        if (!current()) {
          return SupportAppActionOutcome(SupportAppActionCode.stale);
        }
        if (!await holdRetry(plan, current)) {
          return SupportAppActionOutcome(
            current()
                ? SupportAppActionCode.conflict
                : SupportAppActionCode.stale,
          );
        }
        return SupportAppActionOutcome(
          SupportAppActionCode.completed,
          effect: SupportAppActionEffect.persisted,
          data: {
            'status': plan.retiresOriginal ? 'held_subset' : 'held',
            'sourceCount': plan.retryCount,
            'originalRetired': plan.retiresOriginal,
          },
        );
      },
    );
  }

  SupportAppPreparedAction _discover(SupportAppActionContext context) =>
      SupportAppPreparedAction(
        target: 'current-memory-package-queue',
        observation: Object(),
        observationIsCurrent: sources.isOriginalOwnerCurrent,
        execute: (admitted) async {
          final previous = _handles[context];
          final id = context.currentMemorySession?.call();
          final number = context.memoryRetryNumber;
          if (!admitted() || id == null || number == null || number < 1) {
            return SupportAppActionOutcome(SupportAppActionCode.stale);
          }
          final owner = sources.owners.existing(id);
          final queue = loadedQueue(id);
          final source = sources.observe([id], queuedSession: id);
          if (owner == null ||
              !owner.queue.isIdle ||
              queue == null ||
              source == null ||
              number > queue.length) {
            return SupportAppActionOutcome(SupportAppActionCode.unavailable);
          }
          // The stream is newest first and the native panel counts every row.
          final job = queue[queue.length - number];
          if (job.status != 'failed' ||
              MemoryConsolidationJobRepo.isEventRebuild(job) ||
              MemoryConsolidationJobRepo.awaitsNativeDispatch(job) ||
              job.sessionId != id ||
              job.branchId != id) {
            return SupportAppActionOutcome(SupportAppActionCode.unavailable);
          }
          // A second discovery must not silently rebind the same request after
          // its original queue observation has moved.
          if (previous != null &&
              (!_retains(previous.$2) ||
                  !previous.$2.source.current ||
                  previous.$2.job != job)) {
            return SupportAppActionOutcome(SupportAppActionCode.conflict);
          }
          final handle = previous?.$1 ?? supportRepairOpaqueId('memory-retry');
          _handles[context] ??= (
            handle,
            _PackageObservation(job, number, queue, owner, source),
          );
          return SupportAppActionOutcome(
            SupportAppActionCode.completed,
            data: {
              'handle': handle,
              'packageNumber': number,
              'attemptCount': job.attemptCount,
            },
          );
        },
      );

  bool _retains(_PackageObservation observed) =>
      sources.isOriginalOwnerCurrent() &&
      sources.owners.retains(observed.owner, observed.job.sessionId) &&
      identical(loadedQueue(observed.job.sessionId), observed.queue);
}

final class _PackageObservation {
  const _PackageObservation(
    this.job,
    this.packageNumber,
    this.queue,
    this.owner,
    this.source,
  );
  final MemoryConsolidationJobRow job;
  final int packageNumber;
  final List<MemoryConsolidationJobRow> queue;
  final ChatNativeOwner owner;
  final SupportNativeDomainObservation source;
}
