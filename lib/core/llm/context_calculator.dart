import 'history_trim.dart';
import 'tokenizer.dart';
import 'history_assembler.dart';

class StaticBlock {
  final String id;

  /// Expanded request text, counted toward the total and the history budget.
  final String content;

  /// Preset-authored text with external injections blanked (INV-PS5).
  /// This is attribution only: it must not replace the request's budget cost.
  final String? presetContent;

  const StaticBlock({
    required this.id,
    required this.content,
    this.presetContent,
  });

  Map<String, dynamic> toJson() => {
    'id': id,
    'content': content,
    if (presetContent != null) 'presetContent': presetContent,
  };

  factory StaticBlock.fromJson(Map<String, dynamic> json) => StaticBlock(
    id: json['id'] as String,
    content: json['content'] as String,
    presetContent: json['presetContent'] as String?,
  );
}

/// Exact accounting of a compiled prefix proven too old for every trim in
/// this build. Its anchor is structural only: it locates continuity injections.
final class OmittedHistoryPrefix {
  const OmittedHistoryPrefix({
    this.count = 0,
    this.textCodeUnits = 0,
    this.anchor,
  });

  final int count;
  final int textCodeUnits;
  final PromptMessage? anchor;
}

class ContextCalculator {
  final int contextSize;
  final int maxTokens;
  final int reasoningHistoryCount;
  final bool excludeReasoningFromContextBudget;

  /// [HistoryTrimMode.sliding] or [HistoryTrimMode.stepped].
  final String historyTrimMode;

  /// Oldest message the last stepped trim anchored on, when there is one. It is
  /// honoured only while the window it opens still fits the budget — that check
  /// is what makes a smaller window (a raised `maxTokens`, a grown lorebook)
  /// move the anchor instead of silently overflowing.
  final String? historyAnchorId;

  /// Stepped mode: how full the held window may get before the anchor moves,
  /// and how much of the budget the move gives back. Percentages of the history
  /// budget, clamped to sane ranges by the trim itself.
  final int historyTrimTriggerPercent;
  final int historyTrimStepPercent;
  final OmittedHistoryPrefix omittedHistory;

  ContextCalculator({
    required this.contextSize,
    required this.maxTokens,
    this.reasoningHistoryCount = 0,
    this.excludeReasoningFromContextBudget = false,
    String historyTrimMode = HistoryTrimMode.sliding,
    this.historyAnchorId,
    this.historyTrimTriggerPercent = kDefaultHistoryTrimTriggerPercent,
    this.historyTrimStepPercent = kDefaultHistoryTrimStepPercent,
    this.omittedHistory = const OmittedHistoryPrefix(),
  }) : historyTrimMode = HistoryTrimMode.normalize(historyTrimMode);

  List<PromptMessage> historyOnly(Iterable<PromptMessage> messages) => messages
      .where((m) => m.isHistory && !identical(m, omittedHistory.anchor))
      .toList(growable: false);

  /// Context window available for the *prompt*, i.e. everything we send.
  ///
  /// The provider enforces `prompt_tokens + max_tokens <= contextSize`, where
  /// `max_tokens` is the completion budget the transport layer sends with every
  /// request (see *_chat_transport.dart). If we let the prompt grow up to the
  /// full [contextSize] the model has no room left to answer and returns an
  /// empty completion. Reserving [maxTokens] up front mirrors the fallback
  /// builder and keeps a guaranteed completion budget. Clamped to >= 0 so a
  /// misconfigured `maxTokens >= contextSize` never yields a negative window.
  int get safeContext {
    final reserved = contextSize - maxTokens;
    return reserved > 0 ? reserved : 0;
  }

  TokenBreakdown calculate({
    required List<StaticBlock> staticBlocks,
    required List<PromptMessage> historyMessages,
    int lorebookReserveTokens = 0,
    int memoryTokens = 0,
    int vectorLoreTokens = 0,
    Map<String, int> macroTokens = const {},
  }) {
    final sourceTokens = <String, int>{};
    var staticTotal = 0;

    void attribute(String source, int tokens) {
      sourceTokens[source] = (sourceTokens[source] ?? 0) + tokens;
    }

    for (final block in staticBlocks) {
      final tokens = estimateTokens(block.content);
      final source = _sourceForBlock(block.id);
      staticTotal += tokens;
      final presetContent = block.presetContent;
      if (presetContent == null) {
        attribute(source, tokens);
        continue;
      }
      // Definitions can appear on the preset row without reaching the request.
      // Generic blocks expose injections through macroTokens instead.
      final chrome = estimateTokens(presetContent);
      attribute('preset', chrome);
      if (source != 'preset' && tokens > chrome) {
        attribute(source, tokens - chrome);
      }
    }

    final actualLorebook =
        (sourceTokens['lorebook'] ?? 0) + (macroTokens['lorebooks'] ?? 0);
    final effectiveReserve = lorebookReserveTokens > actualLorebook
        ? lorebookReserveTokens - actualLorebook
        : 0;

    final historyBudget =
        safeContext - staticTotal - effectiveReserve - memoryTokens;

    final (trimmedHistory, cutoffIndex) = _trimHistory(
      historyMessages,
      historyBudget > 0 ? historyBudget : 0,
    );

    // The anchor a stepped trim settled on, for the caller to persist. Null in
    // sliding mode, so switching back to stepped re-anchors from scratch
    // instead of resurrecting a stale cutoff.
    final resolvedAnchor = historyTrimMode == HistoryTrimMode.stepped
        ? trimmedHistory.firstOrNull?.sourceMessageId
        : null;

    final historyTokens = _historyTokens(trimmedHistory);
    sourceTokens['history'] = historyTokens;

    if (vectorLoreTokens > 0) {
      sourceTokens['vectorLore'] = vectorLoreTokens;
    }

    final fixedTotal =
        staticTotal + effectiveReserve + memoryTokens + vectorLoreTokens;
    final remaining = safeContext - fixedTotal - historyTokens;

    // sentTokens = tokens actually sent in the request (no unspent reserve).
    // fixedTotal includes effectiveReserve which shrinks the history budget but
    // is never literally in the payload; exclude it so HeroCard matches
    // the provider's prompt_tokens as closely as possible.
    final sentTokens =
        staticTotal + memoryTokens + vectorLoreTokens + historyTokens;

    return TokenBreakdown(
      sourceTokens: sourceTokens,
      macroTokens: macroTokens,
      staticTotal: staticTotal,
      historyBudget: historyBudget,
      historyTokens: historyTokens,
      totalTokens: sentTokens,
      cutoffIndex: cutoffIndex + omittedHistory.count,
      trimmedHistory: trimmedHistory,
      historyAnchorId: resolvedAnchor,
      lorebookReserveTokens: lorebookReserveTokens,
      memoryTokens: memoryTokens,
      vectorLoreTokens: vectorLoreTokens,
      fixedTotal: fixedTotal,
      remaining: remaining,
      visibleMessageIds: trimmedHistory
          .map((m) => m.sourceMessageId)
          .whereType<String>()
          .where((id) => id.isNotEmpty)
          .toSet(),
      tokenEstimatorMode: o200kBaseLoaded
          ? 'o200k_with_item_fallback'
          : 'heuristic_4_code_units',
      historyInputMessageCount: historyMessages.length + omittedHistory.count,
      historyInputTextCodeUnits: historyMessages.fold(
        omittedHistory.textCodeUnits,
        (total, message) => total + message.content.length,
      ),
      historyKeptTextCodeUnits: trimmedHistory.fold(
        0,
        (total, message) => total + message.content.length,
      ),
    );
  }

  String _sourceForBlock(String blockId) {
    return switch (blockId) {
      'char_card' => 'description',
      'char_personality' => 'personality',
      'scenario' => 'scenario',
      'example_dialogue' => 'mesExamples',
      'char_depth_prompt' => 'depthPrompt',
      'user_persona' => 'persona',
      'summary' => 'summary',
      'authors_note' => 'authorsNote',
      'chat_history' => 'history',
      'worldInfoBefore' || 'worldInfoAfter' => 'lorebook',
      'memory' => 'memory',
      _ => 'preset',
    };
  }

  (List<PromptMessage>, int) _trimHistory(
    List<PromptMessage> messages,
    int budget,
  ) {
    if (budget <= 0) return (<PromptMessage>[], messages.length);
    return historyTrimMode == HistoryTrimMode.stepped
        ? _trimStepped(messages, budget)
        : _trimSliding(messages, budget);
  }

  /// Keeps the start of the history still for as long as it fits, then jumps it
  /// forward by a block instead of a message.
  ///
  /// Between jumps every request begins with the same bytes, which is what lets
  /// a provider's prefix cache hit; a sliding cut moves the start almost every
  /// turn and misses every time. See [HistoryTrimMode.stepped].
  (List<PromptMessage>, int) _trimStepped(
    List<PromptMessage> messages,
    int budget,
  ) {
    final anchorId = historyAnchorId;
    if (anchorId != null && anchorId.isNotEmpty) {
      final index = messages.indexWhere((m) => m.sourceMessageId == anchorId);
      // A missing anchor means the message was deleted or this is a branch —
      // step afresh rather than silently falling back to the whole history.
      if (index >= 0) {
        final kept = messages.sublist(index);
        // Trigger below 100 %: stepping only once the window is already over
        // budget leaves no room for the turn that pushed it there, and the
        // anchor would have to move again immediately.
        final trigger = historyTrimTriggerPercent.clamp(1, 100) / 100;
        if (_historyTokens(kept) <= budget * trigger) return (kept, index);
      }
    }

    // Re-anchor with headroom: the freed share is what the following turns
    // grow into, and how long the prefix — and the cache with it — holds still.
    final step = historyTrimStepPercent.clamp(1, 95) / 100;
    final target = (budget * (1 - step)).floor();
    if (target > 0) {
      final stepped = _trimSliding(messages, target);
      // Unless the newest message alone is bigger than the reduced target: a
      // stepped prompt must never carry less history than a sliding one would.
      if (stepped.$1.isNotEmpty) return stepped;
    }
    return _trimSliding(messages, budget);
  }

  (List<PromptMessage>, int) _trimSliding(
    List<PromptMessage> messages,
    int budget,
  ) {
    final trim = startSlidingHistoryTrim(budget);
    for (final message in messages.reversed) {
      if (!trim.addOlder(message)) break;
    }
    return (trim.keptHistory, messages.length - trim.keptCount);
  }

  /// Starts the sliding trim primitive used by the full compiler. Callers
  /// feeding pages must supply already-assembled messages, newest first, and
  /// the resolved history budget (after static blocks and reserves).
  SlidingHistoryTrim startSlidingHistoryTrim(int historyBudget) =>
      SlidingHistoryTrim._(
        historyBudget,
        reasoningHistoryCount,
        excludeReasoningFromContextBudget,
      );

  int _historyTokens(List<PromptMessage> messages) {
    var tokens = 0;
    final includeAllReasoning = reasoningHistoryCount == -1;
    var remainingReasoning = reasoningHistoryCount;
    for (var i = messages.length - 1; i >= 0; i--) {
      final message = messages[i];
      tokens += estimateTokens(message.content);
      final reasoning = message.reasoningContent?.trim();
      if ((includeAllReasoning || remainingReasoning > 0) &&
          message.role == 'assistant' &&
          reasoning?.isNotEmpty == true) {
        tokens += estimateTokens(reasoning!);
        if (!includeAllReasoning) remainingReasoning--;
      }
    }
    return tokens;
  }
}

/// A contiguous compiled suffix. Once an older message does not fit, no
/// earlier message may be kept, even when it would fit on its own.
final class SlidingHistoryTrim {
  SlidingHistoryTrim._(
    int budget,
    int reasoningHistoryCount,
    this._excludeReasoning,
  ) : _remainingBudget = budget,
      _remainingReasoning = reasoningHistoryCount,
      _includeAllReasoning = reasoningHistoryCount == -1,
      _isComplete = budget <= 0;

  final bool _excludeReasoning;
  final bool _includeAllReasoning;
  final _newestFirst = <PromptMessage>[];
  int _remainingBudget;
  int _remainingReasoning;
  bool _isComplete;

  bool get isComplete => _isComplete;
  int get keptCount => _newestFirst.length;
  List<PromptMessage> get keptHistory => _newestFirst.reversed.toList();

  bool addOlder(PromptMessage message) {
    if (_isComplete) return false;
    var tokens = estimateTokens(message.content);
    final reasoning = message.reasoningContent?.trim();
    final includesReasoning =
        (_includeAllReasoning || _remainingReasoning > 0) &&
        message.role == 'assistant' &&
        reasoning?.isNotEmpty == true;
    if (includesReasoning && !_excludeReasoning) {
      tokens += estimateTokens(reasoning!);
    }
    if (tokens > _remainingBudget) {
      _isComplete = true;
      return false;
    }
    _remainingBudget -= tokens;
    _newestFirst.add(message);
    if (includesReasoning && !_includeAllReasoning) _remainingReasoning--;
    return true;
  }
}

class TokenBreakdown {
  final Map<String, int> sourceTokens;
  final Map<String, int> macroTokens;
  final int staticTotal;
  final int historyBudget;
  final int historyTokens;
  final int totalTokens;
  final int cutoffIndex;
  final List<PromptMessage> trimmedHistory;

  /// Oldest kept message under [HistoryTrimMode.stepped] — the anchor the next
  /// turn should reuse. Null in sliding mode, where there is nothing to hold.
  final String? historyAnchorId;
  final int lorebookReserveTokens;
  final int memoryTokens;
  final int vectorLoreTokens;
  final int fixedTotal;
  final int remaining;
  final Set<String> visibleMessageIds;
  final String tokenEstimatorMode;
  final int historyInputMessageCount;
  final int historyInputTextCodeUnits;
  final int historyKeptTextCodeUnits;

  const TokenBreakdown({
    required this.sourceTokens,
    this.macroTokens = const {},
    required this.staticTotal,
    required this.historyBudget,
    required this.historyTokens,
    required this.totalTokens,
    required this.cutoffIndex,
    required this.trimmedHistory,
    this.historyAnchorId,
    this.lorebookReserveTokens = 0,
    this.memoryTokens = 0,
    this.vectorLoreTokens = 0,
    this.fixedTotal = 0,
    this.remaining = 0,
    this.visibleMessageIds = const {},
    this.tokenEstimatorMode = 'heuristic_4_code_units',
    this.historyInputMessageCount = 0,
    this.historyInputTextCodeUnits = 0,
    this.historyKeptTextCodeUnits = 0,
  });

  Map<String, dynamic> toJson() => {
    'sourceTokens': sourceTokens,
    'macroTokens': macroTokens,
    'staticTotal': staticTotal,
    'historyBudget': historyBudget,
    'historyTokens': historyTokens,
    'totalTokens': totalTokens,
    'cutoffIndex': cutoffIndex,
    'trimmedHistory': trimmedHistory.map((m) => m.toJson()).toList(),
    'historyAnchorId': historyAnchorId,
    'lorebookReserveTokens': lorebookReserveTokens,
    'memoryTokens': memoryTokens,
    'vectorLoreTokens': vectorLoreTokens,
    'fixedTotal': fixedTotal,
    'remaining': remaining,
    'visibleMessageIds': visibleMessageIds.toList(),
    'tokenEstimatorMode': tokenEstimatorMode,
    'historyInputMessageCount': historyInputMessageCount,
    'historyInputTextCodeUnits': historyInputTextCodeUnits,
    'historyKeptTextCodeUnits': historyKeptTextCodeUnits,
  };

  factory TokenBreakdown.fromJson(Map<String, dynamic> json) => TokenBreakdown(
    sourceTokens: Map<String, int>.from(json['sourceTokens'] as Map),
    macroTokens: Map<String, int>.from(json['macroTokens'] as Map? ?? {}),
    staticTotal: json['staticTotal'] as int,
    historyBudget: json['historyBudget'] as int,
    historyTokens: json['historyTokens'] as int,
    totalTokens: json['totalTokens'] as int,
    cutoffIndex: json['cutoffIndex'] as int,
    trimmedHistory: (json['trimmedHistory'] as List)
        .map((m) => PromptMessage.fromJson(m as Map<String, dynamic>))
        .toList(),
    historyAnchorId: json['historyAnchorId'] as String?,
    lorebookReserveTokens: json['lorebookReserveTokens'] as int? ?? 0,
    memoryTokens: json['memoryTokens'] as int? ?? 0,
    vectorLoreTokens: json['vectorLoreTokens'] as int? ?? 0,
    fixedTotal: json['fixedTotal'] as int? ?? 0,
    remaining: json['remaining'] as int? ?? 0,
    visibleMessageIds: (json['visibleMessageIds'] as List? ?? const [])
        .whereType<String>()
        .toSet(),
    tokenEstimatorMode:
        json['tokenEstimatorMode'] as String? ?? 'heuristic_4_code_units',
    historyInputMessageCount: json['historyInputMessageCount'] as int? ?? 0,
    historyInputTextCodeUnits: json['historyInputTextCodeUnits'] as int? ?? 0,
    historyKeptTextCodeUnits: json['historyKeptTextCodeUnits'] as int? ?? 0,
  );

  /// Oldest message the prompt still carries — where the history the model
  /// sees begins. Null when the trim kept nothing, or when the kept messages
  /// carry no source id (a Studio-built window, a synthetic block).
  ///
  /// Read from [trimmedHistory] rather than from [historyAnchorId]: the anchor
  /// exists only under [HistoryTrimMode.stepped], and the chat marks the same
  /// boundary whichever mode produced it.
  String? get windowStartMessageId {
    for (final message in trimmedHistory) {
      final id = message.sourceMessageId;
      if (id != null && id.isNotEmpty) return id;
    }
    return null;
  }

  int get lorebookTotal =>
      (sourceTokens['lorebook'] ?? 0) +
      (macroTokens['lorebooks'] ?? 0) +
      vectorLoreTokens;

  double get historyFillPercent => historyBudget > 0
      ? (historyTokens / historyBudget * 100).clamp(0, 100)
      : 0;

  /// Returns a copy with the visible message ids replaced. Used by
  /// [buildPrompt] to keep the recomputed breakdown consistent with
  /// the post-cutoff state after the deferred memory refilter.
  TokenBreakdown copyWithVisible(Set<String> visibleMessageIds) {
    return TokenBreakdown(
      sourceTokens: sourceTokens,
      macroTokens: macroTokens,
      staticTotal: staticTotal,
      historyBudget: historyBudget,
      historyTokens: historyTokens,
      totalTokens: totalTokens,
      cutoffIndex: cutoffIndex,
      trimmedHistory: trimmedHistory,
      historyAnchorId: historyAnchorId,
      lorebookReserveTokens: lorebookReserveTokens,
      memoryTokens: memoryTokens,
      vectorLoreTokens: vectorLoreTokens,
      fixedTotal: fixedTotal,
      remaining: remaining,
      visibleMessageIds: visibleMessageIds,
      tokenEstimatorMode: tokenEstimatorMode,
      historyInputMessageCount: historyInputMessageCount,
      historyInputTextCodeUnits: historyInputTextCodeUnits,
      historyKeptTextCodeUnits: historyKeptTextCodeUnits,
    );
  }

  /// Adds a last-generation vector count while preserving the history window.
  TokenBreakdown withVectorLore(int tokens) {
    if (tokens <= 0 || vectorLoreTokens > 0) return this;
    return TokenBreakdown(
      sourceTokens: {...sourceTokens, 'vectorLore': tokens},
      macroTokens: macroTokens,
      staticTotal: staticTotal,
      historyBudget: historyBudget,
      historyTokens: historyTokens,
      totalTokens: totalTokens + tokens,
      cutoffIndex: cutoffIndex,
      trimmedHistory: trimmedHistory,
      historyAnchorId: historyAnchorId,
      lorebookReserveTokens: lorebookReserveTokens,
      memoryTokens: memoryTokens,
      vectorLoreTokens: tokens,
      fixedTotal: fixedTotal + tokens,
      remaining: remaining - tokens,
      visibleMessageIds: visibleMessageIds,
      tokenEstimatorMode: tokenEstimatorMode,
      historyInputMessageCount: historyInputMessageCount,
      historyInputTextCodeUnits: historyInputTextCodeUnits,
      historyKeptTextCodeUnits: historyKeptTextCodeUnits,
    );
  }

  /// Preset row in the tokenizer. Same as [sourceTokens]['preset']: external
  /// injections are already blanked in `StaticBlock.presetContent` (INV-PS5).
  int get presetNetTokens => sourceTokens['preset'] ?? 0;
}
