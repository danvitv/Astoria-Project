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
  const BoundedPromptHistory._(
    this.messages,
    this.omitted,
    this.lastUserId, {
    this.windowUnproven = false,
  });

  /// True when assembly ended before any cut, so the retained suffix may be
  /// only the supplied rows rather than the window the full history keeps.
  final bool windowUnproven;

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
      windowUnproven: !trim.isComplete,
    );
  }

  /// Compiles [RawCursorHistory] with the compiler's own history macro
  /// context. Returns null when this read cannot prove the same window and
  /// diagnostics as the full history: volatile macros, a mutable deferred
  /// memory marker, or a window that may reach beyond the supplied rows.
  static BoundedPromptHistory? fromRawTail({
    required RawCursorHistory raw,
    required MacroContext macroContext,
    required ContextCalculator calculator,
    required String? mutableMarker,
  }) {
    final assembler = HistoryAssembler(
      macroContext,
      allowVolatileMacros: false,
    );
    var prefixCodeUnits = 0;
    try {
      for (final content in raw.omittedContents) {
        if (mutableMarker != null && content.contains(mutableMarker)) {
          return null;
        }
        prefixCodeUnits += assembler.assembleContent(content).length;
      }
    } on VolatileMacroExpansion {
      return null;
    }
    final window = tryBuild(
      history: raw.tail,
      macroContext: macroContext,
      calculator: calculator,
      mutableMarker: mutableMarker,
    );
    if (window == null || (window.windowUnproven && !raw.tailIsWholeSource)) {
      return null;
    }
    return BoundedPromptHistory._(
      window.messages,
      OmittedHistoryPrefix(
        count: window.omitted.count + raw.omittedContents.length,
        textCodeUnits: window.omitted.textCodeUnits + prefixCodeUnits,
        anchor: omittedMarker,
      ),
      window.lastUserId,
    );
  }
}

/// A raw history window read from row storage for one ordinary Send. Nothing
/// was transformed on the main isolate: the prompt worker compiles [tail]
/// with its exact macro context. [tail] carries only the fields
/// [BoundedPromptHistory.tryBuild] reads. [omittedContents] are the raw texts
/// of visible source rows older than the tail, used only for exact omitted
/// prefix diagnostics. [tailIsWholeSource] is true when the tail reaches the
/// first source row.
final class RawCursorHistory {
  const RawCursorHistory({
    required this.tail,
    required this.omittedContents,
    required this.tailIsWholeSource,
  });

  final List<ChatMessage> tail;
  final List<String> omittedContents;
  final bool tailIsWholeSource;
}

/// The worker could not prove a cursor read; the caller builds from the full
/// history instead.
class PromptCursorUnavailable implements Exception {
  const PromptCursorUnavailable();
}
