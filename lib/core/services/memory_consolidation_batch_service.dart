import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart';

import '../db/app_db.dart';
import '../db/repositories/memory_consolidation_job_repo.dart';
import '../db/repositories/memory_consolidation_pack_builder.dart';
import '../db/repositories/memory_event_registry_repo.dart';
import '../llm/memory_book_api_config_resolver.dart';
import '../llm/memory_consolidation_batch_planner.dart';
import '../llm/memory_consolidation_follow_up.dart';
import '../llm/memory_consolidation_package_parser.dart';
import '../llm/memory_draft_api_source.dart';
import '../models/memory_book.dart';
import '../models/memory_book_api_settings.dart';
import '../models/memory_consolidation.dart';
import '../credentials/memory_custom_api_credential_owner.dart';
import '../credentials/native_provider_credentials.dart';
import 'memory_consolidation_acceptance_service.dart';
import 'memory_consolidation_service.dart';

/// One reviewable package draft: the frozen pack the model actually saw plus
/// its strict parsed response. The registry transaction re-verifies every
/// live source at acceptance time, so this pair is display and parse context
/// only — never authority.
final class MemoryConsolidationPackageReview {
  const MemoryConsolidationPackageReview({
    required this.jobId,
    required this.pack,
    required this.response,
    this.boundedStoryInput = false,
    this.modelCallCount = 1,
    this.rebuildOriginal,
    this.jobVersion,
  });

  final String jobId;
  final MemoryConsolidationSourcePack pack;
  final MemoryConsolidationPackageResponse response;
  final bool boundedStoryInput;
  final int modelCallCount;
  final MemoryEventRow? rebuildOriginal;
  final int? jobVersion;
}

/// One bounded slice of the initial book scan: the entries that would be
/// consolidated together in a single package job.
final class MemoryConsolidationScanPackage {
  const MemoryConsolidationScanPackage({
    required this.entries,
    required this.estimatedChars,
    this.oversized = false,
  });

  final List<MemoryEntry> entries;
  final int estimatedChars;
  final bool oversized;
}

/// Dry-run plan for the one-time initial pass over an existing book: which
/// eligible, uncovered entries would be consolidated and how they split into
/// bounded packages. [MemoryConsolidationBatchService.planScan] writes
/// nothing; [MemoryConsolidationBatchService.enqueueScan] turns a confirmed
/// plan into durable, idempotent jobs.
final class MemoryConsolidationScanPlan {
  const MemoryConsolidationScanPlan({
    required this.packages,
    required this.eligibleCount,
    required this.coveredCount,
    required this.ineligibleCount,
    this.reservedCount = 0,
  });

  final List<MemoryConsolidationScanPackage> packages;
  final int eligibleCount;
  final int coveredCount;
  final int ineligibleCount;
  final int reservedCount;
}

enum MemoryConsolidationRetryResult {
  queued,
  queuedSubset,
  noCurrentSources,
  heldRetryRetired,
  changed,
}

/// Local-only confirmation snapshot. The Assistant receives counts and status,
/// while the transaction compares the original and selected durable rows.
final class MemoryConsolidationRetryPlan {
  MemoryConsolidationRetryPlan._(
    this.job,
    this.packageNumber,
    List<MemoryConsolidationJobItemRow> items,
    List<MemoryConsolidationJobItemRow> retryItems,
    this._replacement, {
    List<MemoryConsolidationJobItemRow> replacementItems = const [],
  }) : _items = List.unmodifiable(items),
       _retryItems = List.unmodifiable(retryItems),
       _replacementItems = List.unmodifiable(replacementItems);

  final MemoryConsolidationJobRow job;
  final int packageNumber;
  final List<MemoryConsolidationJobItemRow> _items,
      _retryItems,
      _replacementItems;
  final MemoryConsolidationJobRow? _replacement;

  static const _sameItems =
      UnorderedIterableEquality<MemoryConsolidationJobItemRow>();

  int get sourceCount => _items.length;
  int get retryCount => _retryItems.length;
  bool get retiresOriginal => retryCount < sourceCount;
  bool get revivesReplacement => _replacement != null;

  bool _matches(MemoryConsolidationRetryPlan other) =>
      job == other.job &&
      packageNumber == other.packageNumber &&
      _replacement == other._replacement &&
      _sameItems.equals(_items, other._items) &&
      _sameItems.equals(_retryItems, other._retryItems) &&
      _sameItems.equals(_replacementItems, other._replacementItems);
}

final class _RetryObservationChanged implements Exception {
  const _RetryObservationChanged();
}

/// Connects durable consolidation jobs to generation and reviewed acceptance.
///
/// One package attempt makes one initial call and at most one bounded read.
/// A crashed run is recovered through the job lease; a rejected or cancelled
/// package never writes registry rows; acceptance is always explicit and
/// re-verified inside the job repository's transaction.
class MemoryConsolidationBatchService {
  MemoryConsolidationBatchService({
    required this.db,
    required this.jobRepo,
    required this.packBuilder,
    required this.service,
    required this.acceptance,
    this.planner = const MemoryConsolidationBatchPlanner(),
  });

  final AppDatabase db;
  final MemoryConsolidationJobRepo jobRepo;
  final MemoryConsolidationPackBuilder packBuilder;
  final MemoryConsolidationService service;
  final MemoryConsolidationAcceptanceService acceptance;
  final MemoryConsolidationBatchPlanner planner;

  /// Explicitly requests a new review of an invalidated event's current
  /// sources. A null result means no new pending work was created.
  Future<MemoryConsolidationJobRow?> enqueueEventRebuild({
    required String sessionId,
    required String branchId,
    required String eventId,
  }) => jobRepo.enqueueEventRebuild(
    sessionId: sessionId,
    branchId: branchId,
    eventId: eventId,
  );

  /// Snapshots active eligible entries into a durable, idempotent package
  /// job. A cancelled package with the same snapshot is revived: enqueueing
  /// the same sources again means the caller wants them drafted, not that the
  /// old rejection should stand forever. Re-enqueuing live sources returns the
  /// existing job; the repository rejects a request key bound to a different
  /// snapshot.
  Future<MemoryConsolidationJobRow> enqueue({
    required String sessionId,
    required String branchId,
    required List<MemoryEntry> entries,
  }) async {
    if (entries.isEmpty) {
      throw ArgumentError('A consolidation package needs at least one source.');
    }
    final items = _sourceItems(sessionId, branchId, entries);
    final job = await jobRepo.createOrGet(
      sessionId: sessionId,
      branchId: branchId,
      requestKey: _requestKey(sessionId, branchId, items),
      items: items,
    );
    if (job.status == 'cancelled') {
      return jobRepo.revive(job.id);
    }
    return job;
  }

  List<MemoryConsolidationJobItemInput> _sourceItems(
    String sessionId,
    String branchId,
    List<MemoryEntry> entries,
  ) {
    final items = <MemoryConsolidationJobItemInput>[];
    for (final entry in entries) {
      final revision = _activeRevision(entry);
      final fingerprint = MemoryEventRegistryRepo.sourceFingerprint(
        revision,
        sourceSwipeId: entry.sourceSwipeId,
        sourceAgentSwipeId: entry.sourceAgentSwipeId,
      );
      final proposedEventId = _proposedEventId(
        sessionId,
        branchId,
        entry.id,
        revision.id,
        fingerprint,
      );
      items.add(
        MemoryConsolidationJobItemInput(
          memoryEntryId: entry.id,
          revisionId: revision.id,
          fingerprint: fingerprint,
          proposedEventId: proposedEventId,
        ),
      );
    }
    return items;
  }

  /// Enqueues one package for the eligible entries that are not already
  /// covered by an accepted event or reserved by a durable job, gated by
  /// [minCount] (the consolidation threshold; 1 for manual runs). Returns null
  /// when there is nothing new to consolidate.
  Future<MemoryConsolidationJobRow?> enqueuePending({
    required String sessionId,
    required String branchId,
    required List<MemoryEntry> entries,
    int minCount = 1,
    MemoryConsolidationRequestBudget? budget,
    int maxEntriesPerPackage = 10,
  }) async {
    if (minCount < 1) {
      throw ArgumentError.value(minCount, 'minCount', 'must be at least 1');
    }
    final covered = await coveredEntryIds(
      sessionId: sessionId,
      branchId: branchId,
    );
    final pending = entries
        .where(
          (entry) =>
              !covered.contains(entry.id) &&
              entry.status == 'active' &&
              isEligibleSource(entry, sessionId),
        )
        .toList();
    return db.transaction(() async {
      final verified = await packBuilder.getVerifiedScanSources(
        sessionId: sessionId,
        branchId: branchId,
        memoryEntryIds: pending.map((entry) => entry.id),
      );
      final packages = planner.plan(
        entries: pending.where((entry) {
          final item = _sourceItems(sessionId, branchId, [entry]).single;
          return _matchesVerified(item.sourceIdentity, verified);
        }).toList(),
        budget: budget ?? _fallbackBudget,
        maxEntriesPerPackage: maxEntriesPerPackage,
      );
      final rows = await jobRepo.createUnreservedPackages(
        sessionId: sessionId,
        branchId: branchId,
        packages: [
          for (final package in packages)
            _sourceItems(sessionId, branchId, package.entries),
        ],
        minCount: minCount,
        reviveCancelled: false,
        requestKeyForItems: (items) => _requestKey(sessionId, branchId, items),
      );
      return rows.firstOrNull;
    });
  }

  /// Memory-entry IDs that already participate in a current, non-invalidated
  /// accepted event. Such entries are consolidated; re-drafting them would
  /// only duplicate the registry.
  Future<Set<String>> coveredEntryIds({
    required String sessionId,
    required String branchId,
  }) => MemoryEventRegistryRepo(
    db,
  ).getCoveredEntryIds(sessionId: sessionId, branchId: branchId);

  /// Whether the entry's active revision carries a complete, non-invalidated
  /// provenance manifest rooted in [sessionId] — the same bar the single-entry
  /// manual review applies before it lets a source into a pack.
  static bool isEligibleSource(MemoryEntry entry, String sessionId) {
    final revisionId = entry.activeRevisionId;
    if (revisionId == null) return false;
    MemoryEntryRevision? activeRevision;
    for (final revision in entry.revisions) {
      if (revision.id == revisionId) {
        activeRevision = revision;
        break;
      }
    }
    if (activeRevision == null) return false;
    final manifest = activeRevision.sourceManifest;
    return manifest != null &&
        !manifest.invalidated &&
        manifest.version == 1 &&
        manifest.originSessionId == sessionId &&
        activeRevision.messageIds.isNotEmpty &&
        manifest.messages.length == activeRevision.messageIds.length &&
        activeRevision.messageIds.asMap().entries.every(
          (item) => manifest.messages[item.key].messageId == item.value,
        ) &&
        entry.messageIds.length == activeRevision.messageIds.length &&
        entry.messageIds.asMap().entries.every(
          (item) => activeRevision!.messageIds[item.key] == item.value,
        );
  }

  /// Computes the deterministic, bounded plan for the initial pass over an
  /// existing book. This is the saved-before-launch dry run: nothing is
  /// enqueued or generated until the caller confirms the estimate through
  /// [enqueueScan]. Slicing is stable (oldest entries first), so re-planning
  /// an unchanged book reproduces the same packages — and therefore the same
  /// idempotent request keys. A single entry larger than [maxPackageChars]
  /// still becomes its own package instead of being silently dropped; it will
  /// fail honestly at pack-build time if it truly cannot fit.
  Future<MemoryConsolidationScanPlan> planScan({
    required String sessionId,
    required String branchId,
    required List<MemoryEntry> entries,
    int maxEntriesPerPackage = 10,
    int? maxPackageChars,
    MemoryConsolidationRequestBudget? budget,
  }) async {
    if (maxEntriesPerPackage < 1) {
      throw ArgumentError.value(
        maxEntriesPerPackage,
        'maxEntriesPerPackage',
        'must be at least 1',
      );
    }
    if (maxPackageChars != null && maxPackageChars < 1000) {
      throw ArgumentError.value(
        maxPackageChars,
        'maxPackageChars',
        'must be at least 1000',
      );
    }
    final covered = await coveredEntryIds(
      sessionId: sessionId,
      branchId: branchId,
    );
    final reserved = await jobRepo.getReservedSources(
      sessionId: sessionId,
      branchId: branchId,
    );
    final verified = await packBuilder.getVerifiedScanSources(
      sessionId: sessionId,
      branchId: branchId,
      includeInherited: true,
      memoryEntryIds: entries
          .where((entry) => !covered.contains(entry.id))
          .map((entry) => entry.id),
    );
    var coveredCount = 0;
    var ineligibleCount = 0;
    var reservedCount = 0;
    final eligible = <MemoryEntry>[];
    for (final entry in entries) {
      if (covered.contains(entry.id)) {
        coveredCount++;
        continue;
      }
      if (verified.containsKey(entry.id) && entry.status == 'active') {
        final identity = _sourceItems(sessionId, branchId, [
          entry,
        ]).single.sourceIdentity;
        if (!_matchesVerified(identity, verified)) {
          ineligibleCount++;
        } else if (reserved.contains(identity)) {
          reservedCount++;
        } else {
          eligible.add(entry);
        }
      } else {
        ineligibleCount++;
      }
    }
    final effectiveBudget =
        budget ??
        (maxPackageChars == null
            ? _fallbackBudget
            : MemoryConsolidationRequestBudget(
                contextTokens:
                    (maxPackageChars ~/ 4) +
                    kMemoryConsolidationFramingReserveTokens +
                    1,
                outputReserveTokens: 1,
              ));
    final planned = planner.plan(
      entries: eligible,
      budget: effectiveBudget,
      maxEntriesPerPackage: maxEntriesPerPackage,
    );
    final packages = [
      for (final package in planned)
        MemoryConsolidationScanPackage(
          entries: package.entries,
          estimatedChars: package.estimatedTokens * 4,
          oversized: package.oversized,
        ),
    ];
    return MemoryConsolidationScanPlan(
      packages: List.unmodifiable(packages),
      eligibleCount: eligible.length,
      coveredCount: coveredCount,
      ineligibleCount: ineligibleCount,
      reservedCount: reservedCount,
    );
  }

  /// Conservative serialized-size estimate of one entry inside a source pack:
  /// the pack ships the full revision text plus the provenance manifest, so
  /// roughly double the plain title and content, plus fixed metadata.
  static int estimatedEntryChars(MemoryEntry entry) =>
      MemoryConsolidationBatchPlanner.estimatedEntryTokens(entry) * 4;

  /// Turns a confirmed scan plan into durable package jobs, oldest package
  /// first. Only still-unreserved sources are enqueued: confirmation may race
  /// with threshold enqueue or reviewed acceptance. Existing jobs stay intact;
  /// a cancelled package with the same snapshot can be revived for redrafting.
  Future<List<MemoryConsolidationJobRow>> enqueueScan({
    required String sessionId,
    required String branchId,
    required MemoryConsolidationScanPlan plan,
  }) => db.transaction(() async {
    if (plan.packages.isEmpty) return [];
    final verified = await packBuilder.getVerifiedScanSources(
      sessionId: sessionId,
      branchId: branchId,
      includeInherited: true,
      memoryEntryIds: plan.packages.expand(
        (package) => package.entries.map((entry) => entry.id),
      ),
    );
    return jobRepo.createUnreservedPackages(
      sessionId: sessionId,
      branchId: branchId,
      packages: [
        for (final package in plan.packages)
          _sourceItems(sessionId, branchId, package.entries)
              .where((item) => _matchesVerified(item.sourceIdentity, verified))
              .toList(),
      ],
      requestKeyForItems: (items) => _requestKey(sessionId, branchId, items),
    );
  });

  static bool _matchesVerified(
    MemoryConsolidationSourceIdentity identity,
    Map<String, MemoryConsolidationSource> verified,
  ) {
    final source = verified[identity.memoryEntryId];
    return source?.revisionId == identity.revisionId &&
        source?.fingerprint == identity.fingerprint;
  }

  /// Retry an ordinary source failure with only the still-exact sources. The
  /// old snapshot is kept as a cancelled job; a new package gets its own key.
  /// Never substitute a newer revision or narrow an event rebuild.
  Future<MemoryConsolidationRetryResult> retryPackage(
    MemoryConsolidationJobRow displayed,
  ) => db.transaction(() => _retryPackage(displayed));

  /// Stages an Assistant-confirmed retry locally. The transaction never
  /// publishes a dispatchable job, including for a new or revived subset.
  Future<bool> holdFailedRetry(
    MemoryConsolidationRetryPlan confirmed, {
    required bool Function() isCurrent,
  }) async {
    if (!isCurrent()) return false;
    try {
      return await db.transaction(() async {
        final displayed = confirmed.job;
        final latest = await _observeFailedRetry(
          displayed,
          confirmed.packageNumber,
          isCurrent,
        );
        if (latest == null || !confirmed._matches(latest) || !isCurrent()) {
          return false;
        }
        final result = await _retryPackage(
          displayed,
          isCurrent: isCurrent,
          confirmed: latest,
        );
        final expected = latest.retiresOriginal
            ? MemoryConsolidationRetryResult.queuedSubset
            : MemoryConsolidationRetryResult.queued;
        if (result != expected || !isCurrent()) {
          throw const _RetryObservationChanged();
        }
        final pending = latest.retiresOriginal
            ? await jobRepo.getByRequestKey(
                _requestKey(
                  displayed.sessionId,
                  displayed.branchId,
                  latest._retryItems.map(_retryItemInput).toList(),
                ),
              )
            : await jobRepo.getJob(displayed.id);
        // Roll back the retirement as well if the hold or admission is lost.
        if (pending == null ||
            !isCurrent() ||
            !await jobRepo.holdForNativeDispatch(pending) ||
            !isCurrent()) {
          throw const _RetryObservationChanged();
        }
        return true;
      });
    } on _RetryObservationChanged {
      return false;
    }
  }

  /// The native queue calls this only after a separate dispatch confirmation.
  /// Revalidate the fixed source set; dispatch can never narrow it again.
  Future<MemoryConsolidationRetryResult> dispatchHeldRetry(
    MemoryConsolidationJobRow displayed, {
    required int packageNumber,
    required bool Function() isCurrent,
  }) async {
    try {
      return await db.transaction(() async {
        final job = await jobRepo.getJob(displayed.id);
        if (!isCurrent() ||
            job == null ||
            job != displayed ||
            !MemoryConsolidationJobRepo.awaitsNativeDispatch(job)) {
          return MemoryConsolidationRetryResult.changed;
        }
        if (await jobRepo.packageNumber(job) != packageNumber || !isCurrent()) {
          return MemoryConsolidationRetryResult.changed;
        }
        final items = await jobRepo.getItems(job.id);
        final stale =
            MemoryConsolidationJobRepo.isEventRebuild(job) ||
            items.isEmpty ||
            items.any((item) => item.status != 'pending') ||
            (await _uncoveredRetryItems(job, items)).length != items.length;
        final exact = stale
            ? const <MemoryConsolidationJobItemRow>[]
            : await _verifiedRetryItems(job, items, requireMode: true);
        if (stale || exact.length != items.length) {
          // A temporary mode change must not discard a still-valid package.
          if (!stale &&
              (await _verifiedRetryItems(job, items)).length == items.length) {
            return MemoryConsolidationRetryResult.changed;
          }
          if (!isCurrent() ||
              !await jobRepo.cancel(job.id, expectedVersion: job.version)) {
            return MemoryConsolidationRetryResult.changed;
          }
          if (!isCurrent()) throw const _RetryObservationChanged();
          return MemoryConsolidationRetryResult.heldRetryRetired;
        }
        if (!isCurrent() || !await jobRepo.releaseNativeDispatch(job)) {
          return MemoryConsolidationRetryResult.changed;
        }
        if (!isCurrent()) throw const _RetryObservationChanged();
        return MemoryConsolidationRetryResult.queued;
      });
    } on _RetryObservationChanged {
      return MemoryConsolidationRetryResult.changed;
    }
  }

  Future<MemoryConsolidationRetryPlan?> observeFailedRetry(
    MemoryConsolidationJobRow displayed, {
    required int packageNumber,
    required bool Function() isCurrent,
  }) => db.transaction(
    () => _observeFailedRetry(displayed, packageNumber, isCurrent),
  );

  Future<MemoryConsolidationRetryPlan?> _observeFailedRetry(
    MemoryConsolidationJobRow displayed,
    int packageNumber,
    bool Function() isCurrent,
  ) async {
    if (!isCurrent() ||
        displayed.status != 'failed' ||
        MemoryConsolidationJobRepo.isEventRebuild(displayed) ||
        MemoryConsolidationJobRepo.awaitsNativeDispatch(displayed)) {
      return null;
    }
    final job = await jobRepo.getJob(displayed.id);
    if (job == null || job != displayed || !isCurrent()) return null;
    if (await jobRepo.packageNumber(job) != packageNumber || !isCurrent()) {
      return null;
    }
    final items = await jobRepo.getItems(job.id);
    if (items.isEmpty ||
        items.any(
          (item) => item.status != 'pending' && item.status != 'failed',
        ) ||
        !isCurrent()) {
      return null;
    }
    final exact = await _verifiedRetryItems(job, items, requireMode: true);
    if (exact.isEmpty || !isCurrent()) return null;
    if (job.lastError != 'package_source_unavailable') {
      return exact.length == items.length &&
              (await _uncoveredRetryItems(job, exact)).length == items.length &&
              isCurrent()
          ? MemoryConsolidationRetryPlan._(
              job,
              packageNumber,
              items,
              items,
              null,
            )
          : null;
    }
    final available = await _uncoveredRetryItems(job, exact);
    if (!isCurrent() || available.isEmpty) return null;
    if (available.length == items.length) {
      return MemoryConsolidationRetryPlan._(
        job,
        packageNumber,
        items,
        items,
        null,
      );
    }
    final reserved = await jobRepo.getReservedSources(
      sessionId: job.sessionId,
      branchId: job.branchId,
      excludingJobId: job.id,
    );
    final subset = available
        .where(
          (item) => !reserved.contains(_retryItemInput(item).sourceIdentity),
        )
        .toList();
    if (subset.isEmpty || !isCurrent()) return null;
    final key = _requestKey(
      job.sessionId,
      job.branchId,
      subset.map(_retryItemInput).toList(),
    );
    final replacement = await jobRepo.getByRequestKey(key);
    if (!isCurrent()) return null;
    if (replacement == null) {
      return MemoryConsolidationRetryPlan._(
        job,
        packageNumber,
        items,
        subset,
        null,
      );
    }
    if (!MemoryConsolidationJobRepo.canRevive(replacement) ||
        replacement.sessionId != job.sessionId ||
        replacement.branchId != job.branchId) {
      return null;
    }
    final replacementItems = await jobRepo.getItems(replacement.id);
    if (!isCurrent() ||
        replacementItems.any((item) => item.status == 'accepted') ||
        _requestKey(
              job.sessionId,
              job.branchId,
              replacementItems.map(_retryItemInput).toList(),
            ) !=
            key) {
      return null;
    }
    return MemoryConsolidationRetryPlan._(
      job,
      packageNumber,
      items,
      subset,
      replacement,
      replacementItems: replacementItems,
    );
  }

  Future<MemoryConsolidationRetryResult> _retryPackage(
    MemoryConsolidationJobRow displayed, {
    MemoryConsolidationRetryPlan? confirmed,
    bool Function()? isCurrent,
  }) async {
    final job = confirmed?.job ?? await jobRepo.getJob(displayed.id);
    if (job == null || job.version != displayed.version) {
      return MemoryConsolidationRetryResult.changed;
    }
    final cancelledByUser =
        job.status == 'cancelled' && job.lastError == 'cancelled_by_user';
    if (job.status != 'failed' && !cancelledByUser) {
      return MemoryConsolidationRetryResult.changed;
    }
    Future<MemoryConsolidationRetryResult> requeueOriginal() async {
      if (isCurrent?.call() == false) {
        return MemoryConsolidationRetryResult.changed;
      }
      final queued = cancelledByUser
          ? (await jobRepo.revive(job.id)).status == 'pending'
          : await jobRepo.retryFailed(job.id);
      return queued
          ? MemoryConsolidationRetryResult.queued
          : MemoryConsolidationRetryResult.changed;
    }

    // A user cancellation replaces lastError, so it cannot tell us whether
    // this package was previously blocked by stale sources.
    if ((confirmed != null && !confirmed.retiresOriginal) ||
        MemoryConsolidationJobRepo.isEventRebuild(job) ||
        (!cancelledByUser && job.lastError != 'package_source_unavailable')) {
      return requeueOriginal();
    }
    final List<MemoryConsolidationJobItemRow> available;
    if (confirmed != null) {
      available = confirmed._retryItems;
    } else {
      final items = await jobRepo.getItems(job.id);
      final exact = await _verifiedRetryItems(job, items);
      if (exact.isEmpty) return MemoryConsolidationRetryResult.noCurrentSources;
      available = await _uncoveredRetryItems(job, exact);
      if (available.length == items.length) return requeueOriginal();
    }
    if (isCurrent?.call() == false) {
      return MemoryConsolidationRetryResult.changed;
    }
    if (!cancelledByUser &&
        !await jobRepo.cancel(
          job.id,
          reason: 'source_context_changed',
          expectedVersion: job.version,
        )) {
      return MemoryConsolidationRetryResult.changed;
    }
    if (isCurrent?.call() == false) {
      return MemoryConsolidationRetryResult.changed;
    }
    final retryItems = available.map(_retryItemInput).toList();
    final rows = await jobRepo.createUnreservedPackages(
      sessionId: job.sessionId,
      branchId: job.branchId,
      packages: [retryItems],
      requestKeyForItems: (items) =>
          _requestKey(job.sessionId, job.branchId, items),
    );
    final replacement = confirmed?._replacement;
    if (confirmed != null &&
        (rows.length != 1 ||
            rows.single.requestKey !=
                _requestKey(job.sessionId, job.branchId, retryItems) ||
            (replacement != null && rows.single.id != replacement.id))) {
      return MemoryConsolidationRetryResult.changed;
    }
    return rows.any((row) => row.status == 'pending')
        ? MemoryConsolidationRetryResult.queuedSubset
        : MemoryConsolidationRetryResult.changed;
  }

  static MemoryConsolidationJobItemInput _retryItemInput(
    MemoryConsolidationJobItemRow item,
  ) => MemoryConsolidationJobItemInput(
    memoryEntryId: item.memoryEntryId,
    revisionId: item.revisionId,
    fingerprint: item.fingerprint,
    proposedEventId: item.proposedEventId,
  );

  Future<List<MemoryConsolidationJobItemRow>> _verifiedRetryItems(
    MemoryConsolidationJobRow job,
    List<MemoryConsolidationJobItemRow> items, {
    bool requireMode = false,
  }) async {
    final verified = await packBuilder.getVerifiedScanSources(
      sessionId: job.sessionId,
      branchId: job.branchId,
      includeInherited: true,
      requireConsolidationMode: requireMode,
      memoryEntryIds: items.map((item) => item.memoryEntryId),
    );
    return items
        .where(
          (item) =>
              _matchesVerified(_retryItemInput(item).sourceIdentity, verified),
        )
        .toList();
  }

  Future<List<MemoryConsolidationJobItemRow>> _uncoveredRetryItems(
    MemoryConsolidationJobRow job,
    List<MemoryConsolidationJobItemRow> exact,
  ) async {
    final covered = await coveredEntryIds(
      sessionId: job.sessionId,
      branchId: job.branchId,
    );
    return exact
        .where((item) => !covered.contains(item.memoryEntryId))
        .toList();
  }

  /// Claims the oldest pending package and runs its whole generation: claims
  /// every source item, builds a bounded pack, runs the bounded read protocol,
  /// and persists the reviewed envelope. Returns true when a package
  /// reached review (or reached a durable, package-local failure if
  /// [continueAfterPackageFailure] is set); false when no job was claimable. [sessionId]
  /// restricts the claim to that session's queue — a UI run must execute the
  /// package the user is looking at.
  Future<bool> runOnce({
    required String ownerId,
    required int leaseDurationSeconds,
    required MemoryBookApiSettings settings,
    required MemoryDraftApiSourceResolver apiResolver,
    required NativeConnectionStamp? originalStamp,
    MemoryCustomApiInvocation? originalCustomApi,
    required bool Function() isCurrent,
    CancelToken? cancelToken,
    String? sessionId,
    void Function(String jobId)? onClaimed,
    Future<bool> Function()? beforeRequest,
    Future<bool> Function()? beforeSave,
    bool continueAfterPackageFailure = false,
  }) async {
    await jobRepo.recoverExpiredLeases();
    final job = await jobRepo.claimNext(
      ownerId: ownerId,
      leaseDurationSeconds: leaseDurationSeconds,
      sessionId: sessionId,
    );
    if (job == null) return false;
    onClaimed?.call(job.id);
    final isEventRebuild = MemoryConsolidationJobRepo.isEventRebuild(job);
    final items = await jobRepo.getItems(job.id);
    MemoryConsolidationSourcePack? requestedPack;
    List<Map<String, String>>? requestMessages;
    var modelCallCount = 0;
    var requestInProgress = false;
    var preparingFollowUp = false;
    var sentReadOffers = false;
    var failureReason = 'package_source_unavailable';
    String? requestedModel;
    String? requestedProtocol;
    int? requestedMaxTokens;
    double? requestedTemperature;
    int? requestedTimeoutMs;
    bool current() => isCurrent() && cancelToken?.isCancelled != true;

    Future<void> fenceRequest({
      MemoryConsolidationSourcePack? recheck,
      void Function()? dispatch,
    }) async {
      if (!current() || (beforeRequest != null && !await beforeRequest())) {
        throw StateError(
          'Package context or lease changed before the model request started.',
        );
      }
      final requestZone = Zone.current;
      await db.transaction(() async {
        if ((recheck != null &&
                !await packBuilder.isPackCurrent(
                  recheck,
                  requireRebuildMode: isEventRebuild,
                )) ||
            (isEventRebuild &&
                await jobRepo.hasAcceptedRebuildCollision(
                  job,
                  items.map((item) => item.proposedEventId),
                )) ||
            !await jobRepo.ownsRunningLease(job.id, ownerId) ||
            !current()) {
          throw StateError(
            'Package context or lease changed before the model request started.',
          );
        }
        // Start dispatch before releasing the database snapshot; the network
        // response is awaited by the transport, outside this transaction.
        if (dispatch != null) requestZone.run(dispatch);
      });
    }

    try {
      for (final _ in items) {
        final claimed = await jobRepo.claimNextItem(
          jobId: job.id,
          ownerId: ownerId,
        );
        if (claimed == null) {
          throw StateError(
            'Package sources could not be claimed for drafting.',
          );
        }
      }
      if (!isCurrent() || (beforeRequest != null && !await beforeRequest())) {
        throw StateError(
          'Package sources changed before the model request started.',
        );
      }
      failureReason = 'package_api_unavailable';
      final resolved = await apiResolver.resolve(
        settings: settings,
        originalStamp: originalStamp,
        originalCustomApi: originalCustomApi,
        isCurrent: () => isCurrent() && cancelToken?.isCancelled != true,
      );
      failureReason = 'package_source_unavailable';
      requestedModel = resolved.config.model;
      requestedProtocol = resolved.config.protocol;
      final maxTokens = MemoryBookApiConfigResolver.maxTokensFor(
        settings,
        resolved.configuration,
      );
      final temperature = MemoryBookApiConfigResolver.temperatureFor(settings);
      final timeoutMs = resolved.receiveTimeoutMs ?? 0;
      requestedMaxTokens = maxTokens;
      requestedTemperature = temperature;
      requestedTimeoutMs = timeoutMs;
      final requestBudget = MemoryConsolidationRequestBudget.forApi(
        settings: settings,
        config: resolved.configuration,
      );
      final memoryEntryIds = [for (final item in items) item.memoryEntryId];
      final proposedEventIds = [for (final item in items) item.proposedEventId];
      MemoryConsolidationFollowUp? followUp;
      final boundedStoryInput = MemoryConsolidationService.hasBoundedStoryInput(
        resolved.config,
      );
      var pack = await packBuilder.build(
        sessionId: job.sessionId,
        branchId: job.branchId,
        proposedEventId: proposedEventIds.first,
        proposedEventIds: proposedEventIds,
        memoryEntryIds: memoryEntryIds,
        maxContextTokens: requestBudget.packTokenLimit,
        selectedSourcesOnly: isEventRebuild,
        onFollowUp: !isEventRebuild && service.supportsFollowUp(resolved.config)
            ? (option) => followUp = option
            : null,
      );
      if (pack == null) {
        throw StateError('Package sources are not eligible for a source pack.');
      }
      final selectedSources = pack.sources.take(items.length).toList();
      if (selectedSources.length != items.length ||
          !items.asMap().entries.every((entry) {
            final source = selectedSources[entry.key];
            final item = entry.value;
            return source.memoryEntryId == item.memoryEntryId &&
                source.revisionId == item.revisionId &&
                source.fingerprint == item.fingerprint;
          })) {
        throw StateError(
          'Package sources no longer match the queued snapshot.',
        );
      }
      final frozen = await jobRepo.saveFrozenPackage(
        jobId: job.id,
        ownerId: ownerId,
        packJson: pack.toJsonString(),
      );
      if (!frozen) {
        throw StateError('Lease was lost while freezing the source pack.');
      }
      final offered = followUp;
      final offeredEvidence = offered?.expand(offered.options.values);
      final hasInheritedSources = pack.sources.any(
        (source) => source.sourceManifest.originSessionId != job.sessionId,
      );
      final requireSourceFence =
          isEventRebuild ||
          (hasInheritedSources && service.supportsFollowUp(resolved.config));
      Future<
        ({
          MemoryConsolidationPackageResponse? response,
          MemoryConsolidationSourcePack? expandedPack,
          bool offeredReads,
        })
      >
      request(
        MemoryConsolidationSourcePack input, {
        bool finalAfterRead = false,
      }) => service.requestPackage(
        pack: input,
        config: resolved.config,
        maxTokens: maxTokens,
        temperature: temperature,
        timeoutMs: timeoutMs,
        isCurrent: current,
        cancelToken: cancelToken,
        followUp: finalAfterRead ? null : followUp,
        requireSourceFence: requireSourceFence,
        finalAfterRead: finalAfterRead,
        inputTokenLimit:
            requestBudget.contextTokens - requestBudget.outputReserveTokens,
        beforeDispatch: (dispatch) => fenceRequest(
          recheck: finalAfterRead || isEventRebuild
              ? input
              : offeredEvidence ?? (requireSourceFence ? input : null),
          dispatch: dispatch,
        ),
        onRequest: (messages) {
          modelCallCount++;
          requestInProgress = true;
          requestedPack = input;
          requestMessages = messages;
        },
      );
      await fenceRequest(recheck: hasInheritedSources ? pack : null);
      failureReason = 'package_request_failed';
      var result = await request(pack);
      sentReadOffers = result.offeredReads;
      requestInProgress = false;
      if (result.expandedPack case final expanded?) {
        preparingFollowUp = true;
        pack = expanded;
        result = await request(expanded, finalAfterRead: true);
        preparingFollowUp = false;
        requestInProgress = false;
      }
      failureReason = 'package_generation_failed';
      if (!current() ||
          (beforeSave != null && !await beforeSave()) ||
          ((isEventRebuild || modelCallCount == 2) &&
              !await packBuilder.isPackCurrent(
                pack,
                requireRebuildMode: isEventRebuild,
              )) ||
          !current()) {
        throw StateError(
          'Package context changed before the review draft was saved.',
        );
      }
      final saved = await jobRepo.savePackageDraft(
        jobId: job.id,
        ownerId: ownerId,
        draftJson: _encodeEnvelope(
          pack,
          result.response!,
          // Offer cards are outside the legacy fork proof. An aggregate count
          // adds no story evidence when no cards were sent.
          boundedStoryInput: boundedStoryInput && !sentReadOffers,
          modelCallCount: modelCallCount,
        ),
      );
      if (!saved) {
        throw StateError('Lease was lost while saving the package draft.');
      }
      return true;
    } catch (error) {
      if (error is MemoryConsolidationPackTooLargeException ||
          (error is MemoryConsolidationRequestBudgetException &&
              modelCallCount == 0)) {
        final failed = await jobRepo.failRunningPackage(
          jobId: job.id,
          ownerId: ownerId,
          reason: 'source_pack_exceeds_context_budget',
        );
        if (failed && continueAfterPackageFailure && current()) return true;
        rethrow;
      }
      if (requestedPack != null && requestMessages != null) {
        await jobRepo.saveFrozenPackage(
          jobId: job.id,
          ownerId: ownerId,
          packJson: _encodeFailureDiagnostics(
            requestedPack!,
            error,
            requestMessages: requestMessages!,
            requestNumber: modelCallCount,
            stage: error is MemoryConsolidationPackageParseFailure
                ? 'response_parse'
                : requestInProgress
                ? 'request'
                : preparingFollowUp
                ? 'follow_up_not_sent'
                : 'review_not_saved',
            model: requestedModel,
            protocol: requestedProtocol,
            maxTokens: requestedMaxTokens,
            temperature: requestedTemperature,
            timeoutMs: requestedTimeoutMs,
          ),
        );
      }
      final reason = error is MemoryConsolidationPackageParseFailure
          ? 'package_response_invalid'
          : error is DioException
          ? 'package_request_failed'
          : failureReason;
      final failed = await jobRepo.failRunningPackage(
        jobId: job.id,
        ownerId: ownerId,
        reason: reason,
      );
      // A connection/transport failure can affect the entire queue. Do not
      // send the rest of the book after a shared route failure.
      if (failed &&
          continueAfterPackageFailure &&
          reason == 'package_response_invalid' &&
          current()) {
        return true;
      }
      rethrow;
    }
  }

  static const _fallbackBudget = MemoryConsolidationRequestBudget(
    contextTokens: kMemoryConsolidationCustomContextFallback,
    outputReserveTokens: kMemoryDraftFallbackMaxTokens,
  );

  /// Loads the stored review envelope for UI display. Returns null unless the
  /// job is in the review-pending state with a persisted draft.
  Future<MemoryConsolidationPackageReview?> loadReview(String jobId) async {
    final job =
        await (db.select(db.memoryConsolidationJobRows)..where(
              (row) =>
                  row.id.equals(jobId) &
                  row.status.equals('review_pending') &
                  row.packageDraftJson.isNotNull(),
            ))
            .getSingleOrNull();
    if (job == null) return null;
    return _loadReviewEnvelope(job);
  }

  /// Returns a portable local-only diagnostic report for a failed package.
  /// New parser failures include the exact request and raw response. Older
  /// failures still expose their frozen source pack and explicitly report that
  /// the provider response was not retained by that app version.
  Future<String?> loadFailureDiagnostics(String jobId) async {
    final job =
        await (db.select(db.memoryConsolidationJobRows)..where(
              (row) =>
                  row.id.equals(jobId) &
                  row.status.equals('failed') &
                  row.packageDraftJson.isNotNull(),
            ))
            .getSingleOrNull();
    if (job == null) return null;
    final Object? stored;
    try {
      stored = jsonDecode(job.packageDraftJson!);
    } on Object {
      return null;
    }
    final isDiagnostic =
        stored is Map &&
        stored['kind'] == 'memory_consolidation_package_failure';
    return const JsonEncoder.withIndent('  ').convert({
      'kind': 'memory_consolidation_failure_export',
      'version': 1,
      'job': {
        'id': job.id,
        'status': job.status,
        'attemptCount': job.attemptCount,
        'lastError': job.lastError,
      },
      'capture': isDiagnostic
          ? stored
          : {
              'kind': 'frozen_request_only',
              'note':
                  'A source pack was prepared, but dispatch and provider response were not recorded.',
              'pack': stored,
            },
    });
  }

  /// Loads the newest review-pending package of a session, so a UI run can
  /// open the package it just drafted even when the queue held an older one.
  Future<MemoryConsolidationPackageReview?> loadSessionReview(
    String sessionId,
  ) async {
    final job =
        await (db.select(db.memoryConsolidationJobRows)
              ..where(
                (row) =>
                    row.sessionId.equals(sessionId) &
                    row.status.equals('review_pending') &
                    row.packageDraftJson.isNotNull(),
              )
              ..orderBy([(row) => OrderingTerm.desc(row.createdAt)])
              ..limit(1))
            .getSingleOrNull();
    if (job == null) return null;
    return _loadReviewEnvelope(job);
  }

  Future<MemoryConsolidationPackageReview> _loadReviewEnvelope(
    MemoryConsolidationJobRow job,
  ) async {
    final review = _decodeEnvelope(job.id, job.packageDraftJson!);
    return MemoryConsolidationPackageReview(
      jobId: review.jobId,
      jobVersion: job.version,
      pack: review.pack,
      response: review.response,
      boundedStoryInput: review.boundedStoryInput,
      modelCallCount: review.modelCallCount,
      rebuildOriginal: await jobRepo.resolveRebuildOriginal(
        job,
        reviewedPack: review.pack,
      ),
    );
  }

  /// Accepts the reviewed package graph atomically: the acceptance callback
  /// runs inside the job repository transaction on this same database and
  /// performs no network work.
  Future<bool> acceptReviewed({
    required String jobId,
    required bool Function() isCurrent,
    int? expectedVersion,
    String acceptedBy = 'user',
    String? replacementEventId,
  }) async {
    try {
      return await jobRepo.acceptReviewedPackage(
        jobId: jobId,
        expectedVersion: expectedVersion,
        replacementEventId: replacementEventId,
        acceptReviewed: (draftJson, job) async {
          final review = _decodeEnvelope(jobId, draftJson);
          if (replacementEventId != null &&
              (!review.response.events.any(
                    (event) => event.eventId == replacementEventId,
                  ) ||
                  await jobRepo.resolveRebuildOriginal(
                        job,
                        reviewedPack: review.pack,
                      ) ==
                      null)) {
            throw const _InvalidReplacementSelection();
          }
          final isEventRebuild = MemoryConsolidationJobRepo.isEventRebuild(job);
          if ((isEventRebuild || review.modelCallCount == 2) &&
              !await packBuilder.isPackCurrent(
                review.pack,
                requireRebuildMode: isEventRebuild,
              )) {
            throw const MemoryConsolidationStaleException();
          }
          final accepted = await acceptance.acceptReviewedPackage(
            response: review.response,
            pack: review.pack,
            isCurrent: isCurrent,
            acceptedBy: acceptedBy,
            boundedStoryInput: review.boundedStoryInput,
          );
          if (!accepted || !isCurrent()) {
            throw const MemoryConsolidationStaleException();
          }
        },
      );
    } on _InvalidReplacementSelection {
      return false;
    } on MemoryConsolidationStaleException {
      await jobRepo.cancel(
        jobId,
        reason: 'source_context_changed',
        expectedVersion: expectedVersion,
      );
      return false;
    }
  }

  /// Rejects a reviewed package: the draft stays diagnosable in the row until
  /// cancellation clears it from the active flow, and nothing is written to
  /// the registry.
  /// A rejected review is also a user decision, but distinct from a plain
  /// cancel so the queue can tell "отклонено при проверке" from "отменено".
  Future<bool> reject(String jobId, {int? expectedVersion}) => jobRepo.cancel(
    jobId,
    reason: 'rejected_by_user',
    expectedVersion: expectedVersion,
  );

  MemoryEntryRevision _activeRevision(MemoryEntry entry) {
    final revisionId = entry.activeRevisionId;
    if (revisionId == null || entry.status != 'active') {
      throw ArgumentError(
        'Only active entries with a current revision can be consolidated.',
      );
    }
    for (final revision in entry.revisions) {
      if (revision.id == revisionId) return revision;
    }
    throw ArgumentError('Entry revision disappeared while enqueuing.');
  }

  static String _proposedEventId(
    String sessionId,
    String branchId,
    String entryId,
    String revisionId,
    String fingerprint,
  ) {
    final digest = sha256
        .convert(
          utf8.encode('$sessionId|$branchId|$entryId|$revisionId|$fingerprint'),
        )
        .toString();
    return 'event-${digest.substring(0, 24)}';
  }

  static String _requestKey(
    String sessionId,
    String branchId,
    List<MemoryConsolidationJobItemInput> items,
  ) {
    final snapshot = [
      for (final item in items)
        '${item.memoryEntryId}|${item.revisionId}|'
            '${item.fingerprint}|${item.proposedEventId}',
    ]..sort();
    final digest = sha256
        .convert(utf8.encode('$sessionId|$branchId|${snapshot.join(';')}'))
        .toString();
    return 'pkg-$digest';
  }

  static String _encodeEnvelope(
    MemoryConsolidationSourcePack pack,
    MemoryConsolidationPackageResponse response, {
    required bool boundedStoryInput,
    required int modelCallCount,
  }) => jsonEncode({
    'pack': pack.toJson(includeLocalEvidence: true),
    'response': response.toStrictJson(),
    if (boundedStoryInput) 'boundedStoryInputVersion': 3,
    'modelCallCount': modelCallCount,
  });

  static String _encodeFailureDiagnostics(
    MemoryConsolidationSourcePack pack,
    Object failure, {
    required List<Map<String, String>> requestMessages,
    required int requestNumber,
    required String stage,
    required String? model,
    required String? protocol,
    required int? maxTokens,
    required double? temperature,
    required int? timeoutMs,
  }) => jsonEncode({
    'kind': 'memory_consolidation_package_failure',
    'version': 1,
    'capturedAt': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    'stage': stage,
    'requestNumber': requestNumber,
    'modelCallCount': requestNumber,
    'requestParameters': {
      'model': model,
      'protocol': protocol,
      'maxTokens': maxTokens,
      'temperature': temperature,
      'timeoutMs': timeoutMs,
    },
    'requestMessages': requestMessages,
    'pack': pack.toJson(),
    if (failure is MemoryConsolidationPackageParseFailure)
      'rawResponse': failure.rawResponse,
    'error': {
      'type':
          (failure is MemoryConsolidationPackageParseFailure
                  ? failure.cause
                  : failure)
              .runtimeType
              .toString(),
      if (failure is MemoryConsolidationPackageParseFailure)
        'message': failure.cause.toString(),
    },
  });

  static MemoryConsolidationPackageReview _decodeEnvelope(
    String jobId,
    String draftJson,
  ) {
    final Map<String, dynamic> envelope;
    try {
      envelope = jsonDecode(draftJson) as Map<String, dynamic>;
    } catch (_) {
      throw const FormatException('Stored package draft is not valid JSON.');
    }
    final packJson = envelope['pack'];
    final responseJson = envelope['response'];
    if (packJson is! Map<String, dynamic> || responseJson is! Map) {
      throw const FormatException(
        'Stored package draft envelope is malformed.',
      );
    }
    final pack = MemoryConsolidationSourcePack.fromJson(packJson);
    final response = MemoryConsolidationPackageParser.parse(
      jsonEncode(responseJson),
      pack,
    );
    return MemoryConsolidationPackageReview(
      jobId: jobId,
      pack: pack,
      response: response,
      boundedStoryInput: envelope['boundedStoryInputVersion'] == 3,
      modelCallCount: envelope['modelCallCount'] == 2 ? 2 : 1,
    );
  }
}

class _InvalidReplacementSelection implements Exception {
  const _InvalidReplacementSelection();
}
