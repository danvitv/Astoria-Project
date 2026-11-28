import 'prompt_builder.dart';
import 'prompt_inputs.dart';
import 'prompt_worker.dart';
import 'prompt/bounded_prompt_history.dart';

const boundedOrdinarySendPromptEnabled = bool.fromEnvironment(
  'ASTORIA_BOUNDED_ORDINARY_SEND_PROMPT',
  defaultValue: true,
);

const cursorOrdinarySendPromptEnabled = bool.fromEnvironment(
  'ASTORIA_CURSOR_ORDINARY_SEND_PROMPT',
  defaultValue: true,
);

/// Runs buildPrompt in a persistent background isolate.
///
/// The isolate maintains its own o200k_base tokenizer and a persistent
/// token cache, so repeated calls are fast (cached history tokens).
Future<PromptResult> buildPromptInIsolate(
  PromptPayload payload, {
  PromptWorkerPriority priority = PromptWorkerPriority.foreground,
  String? debugLabel,
  bool boundedOrdinaryHistory = false,
  ({BoundedPromptHistory history, bool useO200k})? cursorPlan,
  ({RawCursorHistory raw, bool useO200k})? rawCursorPlan,
}) async {
  final worker = await PromptWorker.ensureInitialized();
  return worker.buildPrompt(
    payload,
    priority: priority,
    debugLabel: debugLabel,
    boundedOrdinaryHistory: boundedOrdinaryHistory,
    cursorPlan: cursorPlan,
    rawCursorPlan: rawCursorPlan,
  );
}

/// Builds a complete prompt from raw inputs in the isolate.
/// This runs memory injection, lorebook scanning, prompt assembly,
/// and tokenization all off the main thread.
Future<PromptResult> buildFromInputsInIsolate(
  PromptInputs inputs, {
  PromptWorkerPriority priority = PromptWorkerPriority.background,
  String? debugLabel,
  bool boundedOrdinaryHistory = false,
}) async {
  final worker = await PromptWorker.ensureInitialized();
  return worker.buildFromInputs(
    inputs,
    priority: priority,
    debugLabel: debugLabel,
    boundedOrdinaryHistory: boundedOrdinaryHistory,
  );
}
