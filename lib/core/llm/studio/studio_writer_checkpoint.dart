import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../models/chat_message.dart';
import '../../models/studio_config.dart';
import '../../models/studio_regex.dart';
import '../studio_activation_gate.dart';
import '../studio_stage_brief.dart';
import '../studio_turn_config_snapshot.dart';
import 'studio_context.dart';

/// The completed pre-generation phase, stored on its own outer variation.
/// Never recover this phase from the assembled/streamed reasoning string.
class StudioWriterCheckpoint {
  static const key = 'studioWriterCheckpoint';
  static const pendingSessionKey = '_studio_writer_pending_phase_v1';

  final String presetId;
  final String source;
  final List<StudioStageBrief> briefs;
  final String phaseInputs;
  final int version;

  /// Reproduces the canon/summary projection used when the controller phase
  /// was built. Full regeneration supplies the replaced message ID even though
  /// that message is absent from the prompt session; ordinary sends use null.
  final String? excludeSnapshotMessageId;

  StudioWriterCheckpoint({
    required this.presetId,
    required this.source,
    required List<StudioStageBrief> briefs,
    this.phaseInputs = '',
    this.version = 1,
    this.excludeSnapshotMessageId,
  }) : briefs = List.unmodifiable(briefs);

  static String sourceFor(ChatSession promptSession, String? guidanceText) {
    final encoded = jsonEncode([
      promptSession.id,
      guidanceText,
      promptSession.authorsNote?.toJson(),
      promptSession.summary?.toJson(),
      for (final msg in promptSession.messages)
        [
          msg.id,
          msg.role,
          msg.content,
          msg.reasoning,
          msg.swipeId,
          msg.agentSwipeId,
          msg.isHidden,
          msg.imageHidden,
          msg.attachments,
        ],
    ]);
    return sha256.convert(utf8.encode(encoded)).toString();
  }

  static StudioWriterCheckpoint? forMessage(ChatMessage message) {
    final index = message.swipeId;
    if (index < 0 || index >= message.swipesMeta.length) return null;
    return fromJson(message.swipesMeta[index][key]);
  }

  static StudioWriterCheckpoint? fromJson(Object? data) {
    if (data is! Map) return null;
    final version = data['version'];
    if (version is! int || (version != 1 && version != 2)) return null;
    final preset = data['presetId'];
    final source = data['source'];
    final outputs = data['briefs'];
    final phaseInputs = data['phaseInputs'];
    final excludeSnapshotMessageId = data['excludeSnapshotMessageId'];
    if (preset is! String || source is! String || outputs is! List) return null;
    if (phaseInputs is! String ||
        (excludeSnapshotMessageId != null &&
            excludeSnapshotMessageId is! String)) {
      return null;
    }
    final briefs = <StudioStageBrief>[];
    for (final item in outputs) {
      if (item is! Map) return null;
      final id = item['id'];
      final name = item['name'];
      final content = item['content'];
      final isThink = item['think'];
      final native = item['native'];
      final status = item['status'];
      if (id is! String ||
          name is! String ||
          content is! String ||
          isThink is! bool ||
          native is! String ||
          (status != 'ok' && status != 'cached')) {
        return null;
      }
      briefs.add(
        StudioStageBrief(
          agentId: id,
          agentName: name,
          brief: content,
          isThinkReplacement: isThink,
          nativeReasoning: native,
          status: status == 'cached' ? 'cached' : 'ok',
        ),
      );
    }
    return StudioWriterCheckpoint(
      presetId: preset,
      source: source,
      briefs: briefs,
      phaseInputs: phaseInputs,
      version: version,
      excludeSnapshotMessageId: excludeSnapshotMessageId as String?,
    );
  }

  /// V2 binds the completed briefs to the authored phase, not to the result
  /// of rebuilding mutable Ledger, retrieval and history projections. A
  /// Writer retry builds a fresh prompt from the same transcript and briefs.
  /// Connection and Writer sampling changes are allowed for transport repair.
  static String fingerprintConfiguration(
    StudioTurnConfigSnapshot turn,
    List<StudioRegex> regexes,
  ) {
    final preset = turn.preset!;
    final settings = turn.pipelineSettings.studioAgent;
    final agents = preset.agents.where((agent) => agent.enabled).toList()
      ..sort((a, b) => a.order.compareTo(b.order));
    final split = StudioActivationGate.splitAgentsByPhase(agents);
    final encoded = jsonEncode([
      for (final agent in [...split.preGenTrackers, ?split.finalAgent])
        agent.toJson(),
      for (final block in _phaseBlocks(preset)) block.toJson(),
      for (final regex in regexes)
        if (!regex.script.disabled &&
            regex.stages.any(
              const {'pregen', 'specificAgent', 'final'}.contains,
            ))
          regex.toJson(),
      preset.runtime.reasoningTagStart,
      preset.runtime.reasoningTagEnd,
      turn.ledgerPromptInjectionPolicy.identity,
      settings.studioControllerContextSize,
      settings.studioFinalContextSize > 0
          ? settings.studioFinalContextSize
          : preset.maxFinalHistoryMessages,
      settings.studioFinalReasoningHistoryCount,
      settings.studioFinalExcludeReasoningFromContextBudget,
    ]);
    return sha256.convert(utf8.encode(encoded)).toString();
  }

  static Iterable<StudioPresetBlock> _phaseBlocks(StudioPreset preset) =>
      preset.blocks.where(
        (block) =>
            block.enabled &&
            block.section != 'cleaner' &&
            block.section != 'ledger' &&
            block.section != 'build' &&
            block.section != 'brief_parser',
      );

  /// Legacy checkpoints contain only the combined digest. Keep their exact
  /// check; a mismatch cannot prove that the authored preset stayed the same.
  static String fingerprintPhase(
    StudioPreset preset,
    StudioContext trackerContext,
    StudioContext finalContext,
  ) {
    Object contextJson(StudioContext context) {
      final slots = context.slots.entries.toList()
        ..sort((a, b) => a.key.name.compareTo(b.key.name));
      final vars = context.sessionVars.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final globals = context.globalVars.entries.toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      return [
        for (final slot in slots)
          [slot.key.name, for (final message in slot.value) message.toApiMap()],
        [for (final message in context.history) message.toApiMap()],
        {for (final entry in vars) entry.key: entry.value},
        {for (final entry in globals) entry.key: entry.value},
        context.continueInstruction,
      ];
    }

    final encoded = jsonEncode([
      for (final block in _phaseBlocks(preset)) block.toJson(),
      contextJson(trackerContext),
      contextJson(finalContext),
      preset.maxFinalHistoryMessages,
    ]);
    return sha256.convert(utf8.encode(encoded)).toString();
  }

  bool matchesTopology(String currentPresetId, AgentPhaseSplit split) {
    if (presetId != currentPresetId ||
        split.finalAgent == null ||
        briefs.length != split.preGenTrackers.length) {
      return false;
    }
    for (var i = 0; i < briefs.length; i++) {
      final agent = split.preGenTrackers[i];
      if (briefs[i].agentId != agent.id ||
          briefs[i].isThinkReplacement !=
              (agent.reasoningMode == 'think-replacement')) {
        return false;
      }
    }
    return true;
  }

  Map<String, dynamic> toJson() => {
    'version': version,
    'presetId': presetId,
    'source': source,
    'phaseInputs': phaseInputs,
    if (excludeSnapshotMessageId != null)
      'excludeSnapshotMessageId': excludeSnapshotMessageId,
    'briefs': [
      for (final brief in briefs)
        {
          'id': brief.agentId,
          'name': brief.agentName,
          'content': brief.brief,
          'think': brief.isThinkReplacement,
          'native': brief.nativeReasoning,
          'status': brief.status,
        },
    ],
  };
}
