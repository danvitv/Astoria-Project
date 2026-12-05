part of '../chat_message_service.dart';

/// Pure variation edits and metadata conversion, independent of persistence.
abstract final class _SwipeTransforms {
  /// Pure removal plan, also used for pre-queue action eligibility.
  static ChatMessage? removeActiveSwipe(ChatMessage message) {
    if (message.swipes.length <= 1 ||
        message.swipeId < 0 ||
        message.swipeId >= message.swipes.length) {
      return null;
    }
    final removed = message.swipeId;
    final swipes = List<String>.from(message.swipes);
    final meta = List<Map<String, dynamic>>.generate(
      swipes.length,
      (index) => index < message.swipesMeta.length
          ? Map<String, dynamic>.from(message.swipesMeta[index])
          : <String, dynamic>{},
    );
    swipes.removeAt(removed);
    meta.removeAt(removed);
    final nextSwipeId = removed.clamp(0, swipes.length - 1);
    final nextMeta = meta[nextSwipeId];
    final nextIsError = nextMeta['isError'] == true;
    final stored = nextIsError ? null : agentSwipesFromMeta(nextMeta);
    final agentSwipes = stored == null || stored.isEmpty
        ? [
            AgentSwipe(
              content: swipes[nextSwipeId],
              reasoning: nextMeta['reasoning'] as String?,
              genTime: nextMeta['genTime'] as String?,
              tokens: nextMeta['tokens'] as int?,
              time: nextMeta['time'] as String?,
              studioOutputs: studioOutputsFromMeta(nextMeta),
            ),
          ]
        : stored;
    final agentSwipeId = ((nextMeta['agentSwipeId'] as int?) ?? 0).clamp(
      0,
      agentSwipes.length - 1,
    );
    final active = agentSwipes[agentSwipeId];
    meta[nextSwipeId] = nextIsError
        ? errorVariationMeta(nextMeta)
        : {
            ...nextMeta,
            'agentSwipes': agentSwipes.map((e) => e.toJson()).toList(),
            'agentSwipeId': agentSwipeId,
          };
    return message.copyWith(
      swipes: swipes,
      swipeId: nextSwipeId,
      swipesMeta: meta,
      agentSwipes: nextIsError ? const [] : agentSwipes,
      agentSwipeId: agentSwipeId,
      content: active.content,
      reasoning: active.reasoning,
      isAllReasoning:
          active.content.isEmpty && (active.reasoning?.isNotEmpty ?? false),
      genTime: active.genTime,
      tokens: active.tokens,
      // The surviving swipe owns its own boundary — or none (INV-CM7).
      continuationOffset: nextMeta['continuationOffset'] as int?,
      guidanceText: guidanceTextFromMeta(nextMeta),
      guidanceType: guidanceTypeFromMeta(nextMeta),
      time: active.time,
      studioOutputs: active.studioOutputs,
      isError: nextIsError,
      triggeredLorebooks: triggeredFromMeta(nextMeta, 'triggeredLorebooks'),
      triggeredMemories: triggeredFromMeta(nextMeta, 'triggeredMemories'),
    );
  }

  /// Pure removal plan, also used for pre-queue action eligibility.
  static ChatMessage? removeActiveAgentSwipe(ChatMessage message) {
    if (variationIsError(message, message.swipeId) ||
        message.agentSwipes.length <= 1 ||
        message.agentSwipeId < 0 ||
        message.agentSwipeId >= message.agentSwipes.length) {
      return null;
    }
    final removed = message.agentSwipeId;
    final removedSwipe = message.agentSwipes[removed];
    final swipes = List<AgentSwipe>.from(message.agentSwipes)
      ..removeAt(removed);
    final fallbackParent = swipes.indexWhere((swipe) => swipe.kind == 'final');
    for (var i = 0; i < swipes.length; i++) {
      final swipe = swipes[i];
      var parent = swipe.parentSwipeId;
      if (parent != null) {
        if (parent > removed) {
          parent--;
        } else if (parent == removed) {
          parent = fallbackParent >= 0 ? fallbackParent : null;
        }
      }
      swipes[i] = AgentSwipe(
        content: swipe.content,
        kind: swipe.kind,
        reasoning: swipe.reasoning,
        genTime: swipe.genTime,
        tokens: swipe.tokens,
        time: swipe.time,
        studioOutputs: swipe.studioOutputs,
        parentSwipeId: parent,
      );
    }
    final nextAgentSwipeId = removed.clamp(0, swipes.length - 1);
    final active = swipes[nextAgentSwipeId];
    final greenSwipes = List<String>.from(message.swipes);
    if (removedSwipe.kind == 'final' &&
        message.swipeId >= 0 &&
        message.swipeId < greenSwipes.length) {
      final replacement = swipes.firstWhere(
        (swipe) => swipe.kind == 'final',
        orElse: () => active,
      );
      greenSwipes[message.swipeId] = replacement.content;
    }
    final meta = syncAgentSwipesToMeta(
      message.swipesMeta,
      message.swipeId,
      swipes,
      nextAgentSwipeId,
    );
    return message.copyWith(
      content: active.content,
      reasoning: active.reasoning,
      isAllReasoning:
          active.content.isEmpty && (active.reasoning?.isNotEmpty ?? false),
      genTime: active.genTime,
      tokens: active.tokens,
      time: active.time,
      studioOutputs: active.studioOutputs,
      swipes: greenSwipes,
      swipesMeta: meta,
      agentSwipes: swipes,
      agentSwipeId: nextAgentSwipeId,
    );
  }

  /// Sync agentSwipes + agentSwipeId into swipesMeta[swipeId].
  static List<Map<String, dynamic>> syncAgentSwipesToMeta(
    List<Map<String, dynamic>> swipesMeta,
    int swipeId,
    List<AgentSwipe> agentSwipes,
    int agentSwipeId,
  ) {
    if (swipeId < 0 || agentSwipes.isEmpty) return swipesMeta;
    final meta = List<Map<String, dynamic>>.from(swipesMeta);
    while (meta.length <= swipeId) {
      meta.add(<String, dynamic>{});
    }
    meta[swipeId] = {
      ...meta[swipeId],
      'agentSwipes': agentSwipes.map((e) => e.toJson()).toList(),
      'agentSwipeId': agentSwipeId,
    };
    return meta;
  }

  static List<AgentSwipe> withActiveTime(ChatMessage message) {
    final swipes = List<AgentSwipe>.from(message.agentSwipes);
    if (message.time == null ||
        message.agentSwipeId < 0 ||
        message.agentSwipeId >= swipes.length ||
        swipes[message.agentSwipeId].time != null) {
      return swipes;
    }
    swipes[message.agentSwipeId] = swipes[message.agentSwipeId].copyWith(
      time: message.time,
    );
    return swipes;
  }

  /// The guided-swipe instruction a variation was generated with, if any.
  /// Only a guided swipe leaves one: a reply steered from the composer is
  /// described by the user message that carries the instruction.
  static String? guidanceTextFromMeta(Map<String, dynamic>? meta) {
    final text = meta?['guidanceText'];
    if (text is! String || text.isEmpty) return null;
    return meta?['guidanceType'] == 'SWIPE' ? text : null;
  }

  static String guidanceTypeFromMeta(Map<String, dynamic>? meta) {
    final type = meta?['guidanceType'];
    return type is String && type.isNotEmpty ? type : 'GENERATION';
  }

  /// Parse the per-swipe triggered entries stored in `swipesMeta`. Each
  /// variation persists its own lorebook/memory activations so the chat UI
  /// (native sheet + webview) shows them per swipe instead of leaking the
  /// last-generated swipe's entries onto every variation.
  static List<TriggeredEntry> triggeredFromMeta(
    Map<String, dynamic>? meta,
    String key,
  ) {
    final raw = meta?[key];
    if (raw is! List) return const [];
    return raw
        .whereType<Map<dynamic, dynamic>>()
        .map((m) => TriggeredEntry.fromJson(Map<String, dynamic>.from(m)))
        .toList();
  }

  static List<Map<String, dynamic>> studioOutputsFromMeta(
    Map<String, dynamic>? meta,
  ) {
    final raw = meta?['studioOutputs'];
    if (raw is! List) return const [];
    return raw
        .whereType<Map<dynamic, dynamic>>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();
  }

  /// Parse agentSwipes stored in `swipesMeta` meta. Returns null if absent.
  static List<AgentSwipe>? agentSwipesFromMeta(Map<String, dynamic>? meta) {
    final raw = meta?['agentSwipes'];
    if (raw is! List) return null;
    final swipes = raw
        .whereType<Map<dynamic, dynamic>>()
        .map((m) => AgentSwipe.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    // Lazy migration: older 'cleaned' swipes were saved with empty
    // studioOutputs (before appendAgentSwipe started inheriting them from
    // the parent 'final'). Backfill so that switching to a cleaned blue
    // swipe keeps the Studio regen button visible.
    for (var i = 0; i < swipes.length; i++) {
      if (swipes[i].kind == 'cleaned' &&
          swipes[i].studioOutputs.isEmpty &&
          swipes[i].parentSwipeId != null &&
          swipes[i].parentSwipeId! < swipes.length) {
        final parent = swipes[swipes[i].parentSwipeId!];
        if (parent.studioOutputs.isNotEmpty) {
          swipes[i] = swipes[i].copyWith(studioOutputs: parent.studioOutputs);
        }
      }
    }
    return swipes;
  }
}
