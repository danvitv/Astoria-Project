import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../../core/llm/diagnostics/studio_runtime_diagnostics.dart';
import '../../../core/models/chat_message.dart';
import '../../../core/db/repositories/lorebook_use_manifest_repo.dart';
import '../../../core/llm/prompt/exact_lorebook_manifest.dart';
import '../../../core/llm/studio/studio_history_limiter.dart';
import '../../../core/llm/studio/studio_stream_interceptor.dart';
import '../../../core/llm/studio/studio_writer_checkpoint.dart';
import 'studio_writer_pending.dart';
import '../../../core/llm/studio_turn_config_snapshot.dart';
import '../../../core/state/db_provider.dart';
import '../../../core/state/lorebook_embedding_provider.dart';
import '../../../core/utils/time_helpers.dart';
import '../state/studio_history_rotation_provider.dart';
import 'stages/stage_context.dart';

/// Settles the generated turn through the repository and reports its durable outcome.
final class GenerationResultCommitter {
  const GenerationResultCommitter(this.ctx);

  final StageContext ctx;

  Future<ChatSession?> commit({
    required ChatSession baseSession,
    required ChatSession generatedSession,
    required String? regenTargetId,
    required ExactLorebookManifest? manifest,
    required StudioTurnConfigSnapshot studioTurnConfig,
    int? genId,
    ChatSession? promptSession,
    String? guidanceText,
    StudioResponseCommitEvidence? studioResponseCommitEvidence,
    bool isContinuation = false,
  }) async {
    final durableManifest = validateGenerationManifestForCommit(manifest);
    var sessionToCommit = generatedSession;
    StudioHistoryWindowPlan? rotation;
    if (regenTargetId == null &&
        studioTurnConfig.enabled &&
        generatedSession.messages.lastOrNull?.isError != true) {
      final settings = studioTurnConfig.pipelineSettings.studioAgent;
      final finalContextSize = settings.studioFinalContextSize > 0
          ? settings.studioFinalContextSize
          : studioTurnConfig.preset!.maxFinalHistoryMessages;
      rotation = StudioStreamInterceptor.planCompletedHistoryWindow(
        generatedSession.messages,
        finalContextSize: finalContextSize,
        historyWindowStartMessageId:
            baseSession.sessionVars[StudioHistoryLimiter.historyWindowStartVar],
        reasoningHistoryCount: settings.studioFinalReasoningHistoryCount,
        excludeReasoningFromContextBudget:
            settings.studioFinalExcludeReasoningFromContextBudget,
      );
      final startId = rotation.startMessageId;
      if (rotation.didRotate && startId != null) {
        sessionToCommit = generatedSession.copyWith(
          sessionVars: {
            ...generatedSession.sessionVars,
            StudioHistoryLimiter.historyWindowStartVar: startId,
          },
        );
      }
    }
    var wakeLoreEmbeddingWorker = false;
    final chatRepo = ctx.ref.read(chatRepoProvider);
    final pendingOwnerId = genId == null
        ? null
        : ctx.abortHandler.studioWriterPendingOwnerFor(genId);
    Future<ChatSession?> commit(
      ExactLorebookManifest? manifest,
    ) => chatRepo.commitGenerationResult(
      baseSession: baseSession,
      generatedSession: sessionToCommit,
      regenTargetId: regenTargetId,
      manifest: manifest,
      canCommit: genId == null
          ? null
          : (latest) {
              if (!ctx.ref.mounted || !ctx.abortHandler.isCurrentGen(genId)) {
                return false;
              }
              if (promptSession == null || !studioTurnConfig.enabled) {
                return true;
              }
              if (regenTargetId != null &&
                  latest.messages.lastOrNull?.id != regenTargetId) {
                return false;
              }
              final prompt = regenTargetId == null
                  ? latest
                  : latest.copyWith(
                      messages: latest.messages
                          .take(latest.messages.length - 1)
                          .toList(),
                    );
              return StudioWriterCheckpoint.sourceFor(prompt, guidanceText) ==
                  StudioWriterCheckpoint.sourceFor(promptSession, guidanceText);
            },
      sessionVarKeysToRemove: pendingOwnerId == null
          ? const {}
          : {
              StudioWriterCheckpoint.pendingSessionKey: (raw) =>
                  StudioWriterPending.owns(raw, pendingOwnerId),
            },
      beforeWrite: (before, after) async {
        final changedIds = changedRegenerationEvidenceIds(
          before: before,
          after: after,
          regenTargetId: regenTargetId,
        );
        if (changedIds.isNotEmpty) {
          await ctx.ref
              .read(cardEvolutionProposalRunRepoProvider)
              .cancelPendingForMessageMutationInTransaction(
                sessionId: after.id,
                messageIds: changedIds,
              );
          await ctx.ref
              .read(ledgerReconciliationRunRepoProvider)
              .invalidateForMessageMutation(
                sessionId: after.id,
                messageIds: changedIds,
                reason: 'message_evidence_changed',
                createdAt: currentTimestampSeconds(),
              );
        }
        final canonRollback = await ctx.ref
            .read(sessionCanonRollbackRepoProvider)
            .reconcileInTransaction(
              sessionId: after.id,
              survivingMessages: after.messages,
            );
        wakeLoreEmbeddingWorker = canonRollback.shouldWakeLoreEmbeddingWorker;
      },
    );
    final ChatSession? committed;
    try {
      committed = await commitGenerationWithManifestFallback(
        manifest: durableManifest,
        commit: commit,
        onManifestFailure: () => wakeLoreEmbeddingWorker = false,
      );
    } catch (_) {
      studioResponseCommitEvidence?.settle(
        generatedSession.id,
        StudioResponseCommit.failed,
        continuation: isContinuation,
      );
      rethrow;
    }
    studioResponseCommitEvidence?.settle(
      generatedSession.id,
      committed == null
          ? StudioResponseCommit.rejected
          : StudioResponseCommit.committed,
      continuation: isContinuation,
    );
    if (committed == null) {
      debugPrint(
        '[GenerationPipeline] generation commit rejected by stale anchor '
        'session=${generatedSession.id} regenTarget=$regenTargetId',
      );
    }
    if (wakeLoreEmbeddingWorker) {
      unawaited(ctx.ref.read(sessionLorebookEmbeddingWorkerProvider).drain());
    }
    if (committed != null && rotation?.didRotate == true && ctx.ref.mounted) {
      ctx.ref
          .read(studioHistoryRotationProvider(ctx.charId).notifier)
          .state = StudioHistoryRotationNotice(
        sessionId: committed.id,
        droppedMessageCount: rotation!.droppedMessageCount,
      );
    }
    return committed;
  }
}

@visibleForTesting
Set<String> changedRegenerationEvidenceIds({
  required ChatSession before,
  required ChatSession after,
  required String? regenTargetId,
}) {
  if (regenTargetId == null || regenTargetId.isEmpty) return const {};
  final previous = before.messages
      .where((message) => message.id == regenTargetId)
      .firstOrNull;
  final current = after.messages
      .where((message) => message.id == regenTargetId)
      .firstOrNull;
  if (previous == null ||
      current == null ||
      previous.role != current.role ||
      previous.content != current.content ||
      previous.swipeId != current.swipeId ||
      previous.agentSwipeId != current.agentSwipeId ||
      previous.isHidden != current.isHidden ||
      previous.isError != current.isError ||
      previous.isTyping != current.isTyping) {
    return {regenTargetId};
  }
  return const {};
}

@visibleForTesting
ExactLorebookManifest? validateGenerationManifestForCommit(
  ExactLorebookManifest? manifest,
) {
  if (manifest == null) return null;
  try {
    return ExactLorebookManifest.decodeDurable(manifest.toJson());
  } catch (error, stackTrace) {
    // Lorebook provenance is auxiliary. A malformed manifest must not roll
    // back an otherwise valid generated message or regenerated swipe.
    debugPrint(
      '[GenerationPipeline] discarding invalid lorebook manifest: '
      '$error\n$stackTrace',
    );
    return null;
  }
}

@visibleForTesting
Future<T?> commitGenerationWithManifestFallback<T>({
  required ExactLorebookManifest? manifest,
  required Future<T?> Function(ExactLorebookManifest? manifest) commit,
  void Function()? onManifestFailure,
}) async {
  try {
    return await commit(manifest);
  } on LorebookUseManifestIntegrityConflict catch (error, stackTrace) {
    // Provenance is auxiliary to the generated message. Preserve the strict
    // manifest transaction, then retry the same guarded message commit
    // without provenance so a malformed/conflicting manifest cannot eat a
    // completed response or regenerated swipe.
    debugPrint(
      '[GenerationPipeline] lorebook manifest commit failed; preserving '
      'generated message without provenance: $error\n$stackTrace',
    );
    onManifestFailure?.call();
    return commit(null);
  }
}
