import '../../models/chat_message.dart';
import '../context_calculator.dart';
import '../history_assembler.dart';
import '../macro_engine.dart';

/// Retains the largest suffix that could survive any of the ordinary prompt's
/// sliding trims. Every trim has at most the raw context minus output reserve:
/// even if deferred memory gets smaller or disappears, it cannot exceed that
/// ceiling. This consumes the already-owned prompt snapshot, not the database
/// or the historical recall source.
final class BoundedPromptHistory {
  const BoundedPromptHistory._(this.messages, this.omitted, this.lastUserId);

  static const omittedMarker = PromptMessage(
    role: '',
    content: '',
    isHistory: true,
  );

  final List<PromptMessage> messages;
  final OmittedHistoryPrefix omitted;
  final String? lastUserId;

  /// The row cursor accepts only text whose history assembly is an identity
  /// transform. Its exact prefix accounting travels separately from the tail.
  factory BoundedPromptHistory.fromPlainTail({
    required List<PromptMessage> messages,
    required int omittedCount,
    required int omittedTextCodeUnits,
  }) => BoundedPromptHistory._(
    messages,
    OmittedHistoryPrefix(
      count: omittedCount,
      textCodeUnits: omittedTextCodeUnits,
      anchor: omittedMarker,
    ),
    null,
  );

  static BoundedPromptHistory? tryBuild({
    required List<ChatMessage> history,
    required MacroContext macroContext,
    required ContextCalculator calculator,
    required String? mutableMarker,
    PromptMessage Function(PromptMessage message)? appendToLastUser,
  }) {
    final assembler = HistoryAssembler(
      macroContext,
      allowVolatileMacros: false,
    );
    final trim = calculator.startSlidingHistoryTrim(calculator.safeContext);
    var omittedCount = 0;
    var omittedCodeUnits = 0;
    String? lastUserId;
    try {
      for (final row in history.reversed) {
        if (row.isHidden || row.isTyping) continue;
        final append = row.role == 'user' && lastUserId == null;
        if (append) lastUserId = row.id;
        // Exact full-input diagnostics still require a pass over the omitted
        // prefix. Don't construct prompt messages or count tokens there.
        if (trim.isComplete && !(append && appendToLastUser != null)) {
          final content = assembler.assembleContent(row.content);
          if (mutableMarker != null && content.contains(mutableMarker)) {
            return null;
          }
          omittedCount++;
          omittedCodeUnits += content.length;
          continue;
        }
        var message = assembler.assembleMessage(row)!;
        if (append && appendToLastUser != null) {
          message = appendToLastUser(message);
        }
        // Replacing this literal after the first cut could widen history,
        // and its presence can determine whether a hard block is injected.
        if (mutableMarker != null && message.content.contains(mutableMarker)) {
          return null;
        }
        if (trim.addOlder(message)) continue;
        omittedCount++;
        omittedCodeUnits += message.content.length;
      }
    } on VolatileMacroExpansion {
      // Keep actual random/time expansion in the original chronological pass.
      return null;
    }
    return BoundedPromptHistory._(
      trim.keptHistory,
      OmittedHistoryPrefix(
        count: omittedCount,
        textCodeUnits: omittedCodeUnits,
        anchor: omittedMarker,
      ),
      lastUserId,
    );
  }
}
