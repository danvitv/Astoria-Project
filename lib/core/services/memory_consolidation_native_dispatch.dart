part of 'memory_consolidation_batch_service.dart';

/// A local validation of the selected custom Memory route, retained across the
/// native confirmation. Credential custody rechecks the same lease at send.
final class MemoryNativeDispatchRoute {
  const MemoryNativeDispatchRoute._(this._invocation, this.endpoint);

  final MemoryCustomApiInvocation _invocation;
  final String endpoint;
  String get model => _invocation.settings.generationModel;

  static Future<MemoryNativeDispatchRoute?> validate(
    MemoryCustomApiInvocation invocation,
  ) async {
    final settings = invocation.settings;
    if (settings.generationSource != 'custom' ||
        settings.generationModel.trim().isEmpty ||
        settings.generationModel != settings.generationModel.trim()) {
      return null;
    }
    try {
      final endpoint = MemoryCustomApiCredentialOwner.destination(settings);
      final uri = Uri.parse(endpoint);
      // The destination displayed in the confirm sheet must be unambiguous.
      final invisible = RegExp(
        r'[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2060-\u206f\ufeff]',
      );
      if (endpoint != settings.generationEndpoint ||
          uri.scheme != 'https' ||
          uri.toString() != endpoint ||
          invisible.hasMatch(endpoint) ||
          invisible.hasMatch(settings.generationModel)) {
        return null;
      }
      await invocation.validateRoute();
      return invocation.isCurrent()
          ? MemoryNativeDispatchRoute._(invocation, endpoint)
          : null;
    } catch (_) {
      return null;
    }
  }
}

final class MemoryNativeDispatchPlan {
  MemoryNativeDispatchPlan._(this._job, this.packageNumber, this._items);

  final MemoryConsolidationJobRow _job;
  final int packageNumber;
  final List<MemoryConsolidationJobItemRow> _items;
  int get sourceCount => _items.length;
}

typedef _NativeDispatchClaim = ({
  MemoryConsolidationJobRow job,
  List<MemoryConsolidationJobItemRow> items,
});

extension MemoryConsolidationNativeDispatch on MemoryConsolidationBatchService {
  static const _sameItems =
      UnorderedIterableEquality<MemoryConsolidationJobItemRow>();

  /// Read only; bind the confirmation to the queue number, version and items.
  Future<MemoryNativeDispatchPlan?> observeHeldRetry(
    MemoryConsolidationJobRow displayed, {
    required int packageNumber,
    required bool Function() isCurrent,
  }) => db.transaction(() async {
    if (!isCurrent() ||
        !MemoryConsolidationJobRepo.awaitsNativeDispatch(displayed) ||
        MemoryConsolidationJobRepo.isEventRebuild(displayed) ||
        displayed.sessionId != displayed.branchId ||
        await jobRepo.getJob(displayed.id) != displayed ||
        await jobRepo.packageNumber(displayed) != packageNumber) {
      return null;
    }
    final items = await jobRepo.getItems(displayed.id);
    if (items.any((item) => item.status != 'pending') ||
        !await _nativeSourcesCurrent(displayed, items) ||
        !isCurrent()) {
      return null;
    }
    return MemoryNativeDispatchPlan._(
      displayed,
      packageNumber,
      List.unmodifiable(items),
    );
  });

  /// Run only the confirmed package. This path has no ordinary worker, queue
  /// release, recovery, API resolver, candidate expansion or follow-up call.
  Future<bool> dispatchHeldRetry(
    MemoryNativeDispatchPlan plan, {
    required MemoryNativeDispatchRoute route,
    required String ownerId,
    required bool Function() isCurrent,
    required CancelToken cancelToken,
    void Function()? onClaimSettled,
  }) async {
    final invocation = route._invocation;
    bool current() =>
        !cancelToken.isCancelled && isCurrent() && invocation.isCurrent();
    if (!current()) return false;
    try {
      await invocation.validateRoute();
    } catch (_) {
      return false;
    }
    final _NativeDispatchClaim? claimed;
    try {
      claimed = await db.transaction<_NativeDispatchClaim?>(() async {
        final observed = await observeHeldRetry(
          plan._job,
          packageNumber: plan.packageNumber,
          isCurrent: current,
        );
        if (observed == null ||
            !_sameItems.equals(observed._items, plan._items)) {
          return null;
        }
        final job = await jobRepo.claimNativeDispatch(
          held: plan._job,
          items: plan._items,
          ownerId: ownerId,
          leaseDurationSeconds: 900,
          isCurrent: current,
        );
        if (job == null) return null;
        final items = await jobRepo.getItems(job.id);
        if (!current()) throw const _RetryObservationChanged();
        return (job: job, items: items);
      });
    } on _RetryObservationChanged {
      return false;
    }
    if (claimed == null) return false;
    final job = claimed.job;
    final items = claimed.items;

    Future<bool> durableCurrent(MemoryConsolidationSourcePack pack) async =>
        current() &&
        await jobRepo.packageNumber(job) == plan.packageNumber &&
        _sameItems.equals(items, await jobRepo.getItems(job.id)) &&
        !await jobRepo.nativeDispatchHasEventCollision(items) &&
        (await _uncoveredRetryItems(job, items)).length == items.length &&
        await packBuilder.isPackCurrent(pack, requireRebuildMode: true) &&
        await jobRepo.ownsNativeDispatch(job) &&
        current();

    try {
      if (!current()) return false;
      final settings = invocation.settings;
      final budget = MemoryConsolidationRequestBudget.forApi(
        settings: settings,
        config: null,
      );
      final pack = await packBuilder.build(
        sessionId: job.sessionId,
        branchId: job.branchId,
        proposedEventId: items.first.proposedEventId,
        proposedEventIds: [for (final item in items) item.proposedEventId],
        memoryEntryIds: [for (final item in items) item.memoryEntryId],
        maxContextTokens: budget.packTokenLimit,
        selectedSourcesOnly: true,
      );
      if (pack == null ||
          pack.sources.length != items.length ||
          !items.asMap().entries.every((entry) {
            final source = pack.sources[entry.key];
            final item = entry.value;
            return source.memoryEntryId == item.memoryEntryId &&
                source.revisionId == item.revisionId &&
                source.fingerprint == item.fingerprint;
          }) ||
          !current()) {
        return false;
      }
      final result = await service.requestPackage(
        pack: pack,
        config: AuxApiConfig(
          endpoint: route.endpoint,
          model: route.model,
          protocol: LlmProtocol.customChatCompletion,
          apiKey: '',
          memoryCustomApi: invocation,
        ),
        maxTokens: MemoryBookApiConfigResolver.maxTokensFor(settings, null),
        temperature: MemoryBookApiConfigResolver.temperatureFor(settings),
        timeoutMs: defaultGenerationTimeoutMs,
        isCurrent: current,
        cancelToken: cancelToken,
        requireSourceFence: true,
        inputTokenLimit: budget.contextTokens - budget.outputReserveTokens,
        beforeDispatch: (dispatch) async {
          final requestZone = Zone.current;
          await db.transaction(() async {
            if (!current() ||
                !await jobRepo.lockNativeDispatch(job) ||
                !await durableCurrent(pack) ||
                !current()) {
              throw const _RetryObservationChanged();
            }
            // Opening the connection precedes this transaction. Admit headers
            // and the prepared body synchronously; await the response outside.
            requestZone.run(dispatch);
          });
        },
      );
      return await db.transaction(() async {
        if (!current() ||
            !await jobRepo.lockNativeDispatch(job) ||
            !await durableCurrent(pack) ||
            !current()) {
          return false;
        }
        final saved = await jobRepo.savePackageDraft(
          jobId: job.id,
          ownerId: ownerId,
          draftJson: MemoryConsolidationBatchService._encodeEnvelope(
            pack,
            result.response!,
            boundedStoryInput: true,
            modelCallCount: 1,
          ),
        );
        if (!current()) throw const _RetryObservationChanged();
        return saved;
      });
    } on _RetryObservationChanged {
      return false;
    } finally {
      // The CAS is a no-op after review was saved or if ownership was lost.
      await jobRepo.reholdNativeDispatch(job);
      onClaimSettled?.call();
    }
  }

  Future<bool> _nativeSourcesCurrent(
    MemoryConsolidationJobRow job,
    List<MemoryConsolidationJobItemRow> items,
  ) async =>
      items.isNotEmpty &&
      !await jobRepo.nativeDispatchHasEventCollision(items) &&
      (await _uncoveredRetryItems(job, items)).length == items.length &&
      (await _verifiedRetryItems(job, items, requireMode: true)).length ==
          items.length;
}
