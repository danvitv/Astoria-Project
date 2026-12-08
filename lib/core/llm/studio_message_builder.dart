import '../models/studio_config.dart';
import '../models/studio_regex.dart';
import '../models/studio_preset_block_groups.dart';
import 'history_assembler.dart';
import 'diagnostics/studio_recall_routing.dart';
import 'studio_brief_deduper.dart';
import 'studio_controller_ontology.dart';
import 'studio_prompt_text.dart';
import 'studio_stage_brief.dart';
import 'studio_regex_applicator.dart';
import 'studio/studio_brief_macro_renderer.dart';
import 'studio/studio_history_limiter.dart';
import 'studio/studio_runtime_block_expander.dart';
import 'studio/studio_context.dart';

/// Builds the per-agent, batch, and final-generator message lists for the
/// Studio chat-time pipeline. Extracted from `MemoryStudioService` (plan §2.7).
///
/// Thin orchestrator — delegates block expansion to [StudioRuntimeBlockExpander],
/// history trimming to [StudioHistoryLimiter], and brief-macro rendering to
/// [StudioBriefMacroRenderer].
class StudioMessageBuilder {
  final StudioPromptText _promptText;
  final StudioBriefDeduper _briefDeduper;
  late final StudioBriefMacroRenderer _briefMacroRenderer =
      StudioBriefMacroRenderer(_briefDeduper);
  late final StudioRuntimeBlockExpander _blockExpander =
      StudioRuntimeBlockExpander(_briefMacroRenderer);

  final List<StudioRegex> Function() _readStudioRegexes;

  StudioMessageBuilder(
    this._promptText,
    this._briefDeduper, {
    List<StudioRegex> Function()? readStudioRegexes,
  }) : _readStudioRegexes = readStudioRegexes ?? _emptyStudioRegexes;

  static List<StudioRegex> _emptyStudioRegexes() => const [];

  List<Map<String, dynamic>> buildAgentMessages({
    required StudioAgent agent,
    required StudioContext context,
    required StudioConfig config,
    required StudioPreset studioPreset,
    required List<StudioStageBrief> priorBriefs,
    required bool isFinalResponse,
    String mainResponse = '',
    int finalContextOverride = 0,
    // Trailing chat messages for an intermediate agent. 0 = the agent spec's
    // own size. Passed explicitly because an agent carries no context size of
    // its own (§4).
    int trackerContextOverride = 0,
    int reasoningHistoryCount = 0,
    bool excludeReasoningFromContextBudget = false,
    Set<String>? emittedLorebookClassifications,
    Map<String, dynamic>? responseJsonSchema,
    bool isThinkController = false,
    bool isThinkingPass = false,
    void Function(StudioHistorySelectionPlan plan)? onHistorySelection,
    void Function(StudioRecallRouting routing)? onRecallRouting,
  }) {
    final point = _blockExpander.injectionPointForRun(agent, isFinalResponse);
    final spec = StudioControllerOntology.specForAgent(agent);
    final specId = spec?.id;
    final isPostProc = agent.phase == 'post_processing';
    final routedBlocks =
        studioPreset.blocks
            .where((b) => !_blockExpander.isRuntimeComputedBlock(b))
            .where((b) {
              if (b.injectionPoint == 'specificAgent') {
                return !isFinalResponse &&
                    !isPostProc &&
                    b.targetAgentId == specId;
              }
              return b.injectionPoint == point;
            })
            .toList()
          ..sort((a, b) => a.order.compareTo(b.order));
    final resolvedBlocks = resolveEnabledStudioPresetBlocks(routedBlocks);
    // Depth-anchored instructions (insertionMode: 'depth') are not part of the
    // ordinary order-sequenced concatenation below — they are interleaved
    // INSIDE the chat-history array at a specific depth from the end, the
    // same way the classic (non-Studio) preset pipeline handles Author's Note
    // / `insertionMode: 'depth'` blocks (see `interleaveDepthWithHistory` in
    // `history_assembler.dart`). Pull them out here, after group-boundary
    // resolution (so folded group wrappers are already applied) and before
    // the main loop, so they aren't also emitted as ordinary messages.
    final depthBlocks = resolvedBlocks
        .where(
          (b) =>
              b.type == StudioBlockType.instruction &&
              b.insertionMode == 'depth',
        )
        .toList();
    final blocks = depthBlocks.isEmpty
        ? resolvedBlocks
        : resolvedBlocks.where((b) => !depthBlocks.contains(b)).toList();
    final depthMessages = depthBlocks.isEmpty
        ? const <PromptMessage>[]
        : _resolveDepthMessages(
            depthBlocks,
            context: context,
            priorBriefs: priorBriefs,
            studioPreset: studioPreset,
          );
    final hasExplicitBriefMacros =
        isFinalResponse &&
        blocks.any(
          (block) => _briefMacroRenderer.hasStudioBriefMacro(block.content),
        );
    final messages = <Map<String, dynamic>>[];
    final recallMessages = context.messagesFor(
      StudioContextSlot.recalledMessages,
    );
    final recallSource = recallMessages.length == 1
        ? recallMessages.single
        : null;
    final recallPositions = <int>[];
    void emitContext(Iterable<PromptMessage> source) {
      for (final message in source) {
        if (onRecallRouting != null && identical(message, recallSource)) {
          recallPositions.add(messages.length);
        }
        messages.add(message.toApiMap());
      }
    }

    StudioHistorySelectionPlan? historySelection;
    List<PromptMessage> selectedHistory() {
      final existing = historySelection;
      if (existing != null) return existing.messages;
      final plan = isFinalResponse
          ? StudioHistoryLimiter.planFinalHistory(
              context.history,
              studioPreset,
              pipelineOverride: finalContextOverride,
              reasoningHistoryCount: reasoningHistoryCount,
              excludeReasoningFromContextBudget:
                  excludeReasoningFromContextBudget,
              historyWindowStartMessageId: context
                  .sessionVars[StudioHistoryLimiter.historyWindowStartVar],
            )
          : StudioHistoryLimiter.planTrackerHistory(
              context.history,
              trackerContextOverride > 0
                  ? trackerContextOverride
                  : StudioControllerOntology.contextSizeOf(
                      StudioControllerOntology.specForAgent(agent),
                    ),
            );
      historySelection = plan;
      onHistorySelection?.call(plan);
      return plan.messages;
    }

    var emittedRuntimeDynamic = false;
    var emittedArcMacro = false;
    final arcContent = context.macroContext.arcContent?.trim() ?? '';
    final arcMacro = RegExp(r'\{\{\s*arc\s*\}\}', caseSensitive: false);
    void recordArcMacro(String template, String emitted) {
      if (arcContent.isNotEmpty &&
          arcMacro.hasMatch(template) &&
          emitted.contains(arcContent)) {
        emittedArcMacro = true;
      }
    }

    // Continue mode: the instruction belongs to the final writer only. The
    // controller agents analyse the scene; they never extend the reply, so
    // handing them "expand your latest message" would corrupt their briefs.
    final continueInstruction = isFinalResponse && !isThinkingPass
        ? context.continueInstruction
        : null;

    // Blocks flagged `appendToLastMessage` are merged into the last user-role
    // history message instead of being emitted on their own (mirrors the
    // classic non-Studio pipeline — see `applyAppendToLastMessage` in the
    // ordinary prompt builder). Their macros are expanded once here so the
    // merged copy is identical to what a plain instruction block would have
    // emitted.
    final appendableEntries = <({String name, String content})>[];
    final appendableArcContents = <String>[];
    for (final block in blocks) {
      if (block.type != StudioBlockType.instruction) continue;
      if (!block.appendToLastMessage) continue;
      final content = _blockExpander
          .expandStudioBlockContent(
            block.content,
            context: context,
            priorBriefs: priorBriefs,
            preset: studioPreset,
          )
          .trim();
      if (content.isEmpty) continue;
      _recordLorebookMacroClassifications(
        block.content,
        emittedLorebookClassifications,
      );
      appendableEntries.add((name: block.id, content: content));
      if (arcContent.isNotEmpty &&
          arcMacro.hasMatch(block.content) &&
          content.contains(arcContent)) {
        appendableArcContents.add(content);
      }
    }

    // Emits one chat-history block: depth-anchored blocks interleaved in, the
    // continue instruction (when set) pinned directly after the last chat
    // message, and per-message reasoning attached on the final writer's run.
    List<Map<String, dynamic>> emitHistory(List<PromptMessage> history) {
      final mergedHistory = _applyAppendToLastMessage(
        history,
        appendableEntries,
      );
      if (mergedHistory.any(
        (message) =>
            message.role == 'user' &&
            appendableArcContents.any(message.content.contains),
      )) {
        emittedArcMacro = true;
      }
      if (isFinalResponse &&
          !isThinkingPass &&
          (reasoningHistoryCount == -1 || reasoningHistoryCount > 0)) {
        return _historyWithReasoning(
          mergedHistory,
          reasoningHistoryCount,
          depthMessages: depthMessages,
          continueInstruction: continueInstruction,
        );
      }
      return insertContinueInstruction(
        interleaveDepthWithHistory(mergedHistory, depthMessages),
        continueInstruction,
      ).map((m) => m.toApiMap()).toList();
    }

    for (final block in blocks) {
      // appendToLastMessage blocks are already merged into the last user
      // history message (see appendableEntries above) — do not emit them again
      // as their own message.
      if (block.appendToLastMessage) continue;
      // Type-based resolution takes precedence over mode/id. The codec sets
      // `type` and `contextSlot` correctly for every preset, but block ids vary
      // (final_chat_history, loom_chat_history, etc.) so id matching alone is
      // unreliable. Checking type first fixes presets whose context blocks have
      // a non-empty mode (e.g. Loom Direct sets mode: 'direct' on history).
      if (block.type == StudioBlockType.history) {
        messages.addAll(emitHistory(selectedHistory()));
        continue;
      }
      if (block.type == StudioBlockType.context && block.contextSlot != null) {
        final slotMessages = context.messagesFor(block.contextSlot!);
        if (slotMessages.isNotEmpty) {
          if (block.contextSlot == StudioContextSlot.runtimeDynamic ||
              block.contextSlot == StudioContextSlot.dynamicContext) {
            emittedRuntimeDynamic = true;
          }
          _recordLorebookSlotClassifications(
            block.contextSlot!,
            emittedLorebookClassifications,
          );
          emitContext(slotMessages);
        }
        continue;
      }
      if (block.type == StudioBlockType.priorBriefs) {
        if (!isFinalResponse || hasExplicitBriefMacros) continue;
        final sanitized = priorBriefs
            .where((brief) => brief.brief.trim().isNotEmpty)
            .map(
              (brief) =>
                  _briefDeduper.sanitizePriorBriefForFinal(brief, studioPreset),
            )
            .toList();
        final deduped = _briefDeduper.dedupePriorBriefs(sanitized);
        messages.addAll(
          deduped
              .where((brief) => brief.brief.trim().isNotEmpty)
              .map(
                (brief) => {
                  'role': _blockExpander.normalizeInstructionRole(block.role),
                  'content':
                      'Studio agent brief: ${brief.agentName}\n${brief.brief}',
                },
              ),
        );
        continue;
      }
      // Instruction blocks: resolve by mode, with a legacy id-based fallback
      // for context slots that still have an empty mode.
      if (block.mode.isEmpty) {
        final blockId = block.id;
        if (blockId == 'static_context') {
          messages.addAll(context.staticContext.map((m) => m.toApiMap()));
        } else if (blockId == 'chat_history') {
          messages.addAll(emitHistory(selectedHistory()));
        } else if (blockId == 'dynamic_context') {
          _recordLorebookSlotClassifications(
            StudioContextSlot.dynamicContext,
            emittedLorebookClassifications,
          );
          emitContext(context.dynamicContext);
          emittedRuntimeDynamic = true;
        } else {
          final slot = _slotForBlockId(blockId);
          if (slot != null) {
            final slotMessages = context.messagesFor(slot);
            if (slotMessages.isNotEmpty) {
              _recordLorebookSlotClassifications(
                slot,
                emittedLorebookClassifications,
              );
              emitContext(slotMessages);
            }
          } else {
            final content = _blockExpander
                .expandStudioBlockContent(
                  block.content,
                  context: context,
                  priorBriefs: priorBriefs,
                  preset: studioPreset,
                )
                .trim();
            if (content.isNotEmpty) {
              _recordLorebookMacroClassifications(
                block.content,
                emittedLorebookClassifications,
              );
              _addInstructionMessage(messages, block.role, content);
              recordArcMacro(block.content, content);
            }
          }
        }
        continue;
      }
      switch (block.mode) {
        case 'direct':
          _recordLorebookMacroClassifications(
            block.content,
            emittedLorebookClassifications,
          );
          final control = StringBuffer()
            ..writeln(
              _blockExpander
                  .expandStudioBlockContent(
                    block.content,
                    context: context,
                    priorBriefs: priorBriefs,
                    preset: studioPreset,
                  )
                  .trim(),
            );
          if (!isFinalResponse && !isThinkController) {
            if (spec != null) {
              control
                ..writeln()
                ..writeln(_promptText.intermediateRuntimeEnvelope(spec, agent));
            }
          }
          if (isFinalResponse &&
              !isThinkingPass &&
              (hasExplicitBriefMacros || priorBriefs.isNotEmpty)) {
            control
              ..writeln()
              ..writeln(_promptText.finalBriefUsageNote());
          }
          if (isFinalResponse && !isThinkingPass) {
            final styleContract = _promptText.finalHardStyleContract(
              studioPreset,
            );
            if (styleContract.isNotEmpty) {
              control
                ..writeln()
                ..writeln(styleContract);
            }
          }
          _addInstructionMessage(messages, block.role, control.toString());
          recordArcMacro(block.content, control.toString());
          break;
        case 'pregenBrief':
          if (!isFinalResponse || hasExplicitBriefMacros) break;
          final sanitized = priorBriefs
              .where((brief) => brief.brief.trim().isNotEmpty)
              .map(
                (brief) => _briefDeduper.sanitizePriorBriefForFinal(
                  brief,
                  studioPreset,
                ),
              )
              .toList();
          final deduped = _briefDeduper.dedupePriorBriefs(sanitized);
          messages.addAll(
            deduped
                .where((brief) => brief.brief.trim().isNotEmpty)
                .map(
                  (brief) => {
                    'role': _blockExpander.normalizeInstructionRole(block.role),
                    'content':
                        'Studio agent brief: ${brief.agentName}\n${brief.brief}',
                  },
                ),
          );
          break;
        case 'functionPrefill':
          // Output-shaping scaffolding belongs to the final answer, not the
          // controller's analysis request. In particular, synthetic tool
          // history can be rejected by Gemini without a thought signature.
          if (isThinkingPass) break;
          _recordLorebookMacroClassifications(
            block.content,
            emittedLorebookClassifications,
          );
          final prefill = _blockExpander
              .expandStudioBlockContent(
                block.content,
                context: context,
                priorBriefs: priorBriefs,
                preset: studioPreset,
              )
              .trim();
          if (prefill.isNotEmpty) {
            if (block.prefillStyle == 'structured') {
              _setStructuredPrefillSchema(
                block.id,
                prefill,
                responseJsonSchema,
              );
            } else {
              _addFunctionPrefillTail(messages, block.id, prefill);
              recordArcMacro(block.content, prefill);
            }
          }
          break;
        case 'agentResponse':
          break;
      }
    }

    // The authoritative clock cannot depend on a user preset opting into the
    // runtimeDynamic slot. Without this fallback, a valid custom preset can
    // leave the final writer unaware of the current scene time.
    if (isFinalResponse && !emittedRuntimeDynamic) {
      messages.addAll(
        context
            .messagesFor(StudioContextSlot.runtimeDynamic)
            // A successfully emitted authored {{arc}} block already carries
            // this exact state. Keep clock/guidance and fallback for missing,
            // disabled or non-emitting macro blocks; never dedupe history.
            .where(
              (message) =>
                  !emittedArcMacro || message.content.trim() != arcContent,
            )
            .map((message) => message.toApiMap()),
      );
    }

    if (mainResponse.trim().isNotEmpty) {
      messages.add({
        'role': 'user',
        'content':
            '<assistant_response>\n${mainResponse.trim()}\n</assistant_response>\n\n'
            'The text above inside <assistant_response> is the generator\'s '
            'current reply. Edit, rewrite, or fix it according to your '
            'instructions. Output ONLY the final rewritten reply (no '
            'explanations, no <assistant_response> wrapper, no markdown '
            'fences). If no edit is needed, output the text verbatim.',
      });
    }
    final stages = <String>{point};
    if (!isFinalResponse && !isPostProc) stages.add('specificAgent');
    if (recallMessages.length <= 1) {
      onRecallRouting?.call(
        StudioRecallRouting(
          context.diagnostics.memoryCoverage,
          recallSource?.content,
          List.unmodifiable(recallPositions),
        ),
      );
    }
    return applyStudioRegexes(
      messages: messages,
      stages: stages,
      entries: _readStudioRegexes(),
      macroContext: context.macroContext,
    );
  }

  /// The Think controller audits the same active preset, context slots and
  /// history window as the final writer. Its own addressed instructions come
  /// last, so they can request an `<audit>` block rather than visible prose.
  List<Map<String, dynamic>> buildThinkControllerMessages({
    required StudioAgent agent,
    required StudioAgent finalAgent,
    required StudioContext context,
    required StudioConfig config,
    required StudioPreset studioPreset,
    required int finalContextOverride,
    required int reasoningHistoryCount,
    required bool excludeReasoningFromContextBudget,
    void Function(StudioHistorySelectionPlan plan)? onHistorySelection,
    void Function(StudioRecallRouting routing)? onRecallRouting,
  }) {
    StudioRecallRouting? baseRouting, thinkRouting;
    final messages = buildAgentMessages(
      agent: finalAgent,
      context: context,
      config: config,
      studioPreset: studioPreset,
      priorBriefs: const [],
      isFinalResponse: true,
      finalContextOverride: finalContextOverride,
      reasoningHistoryCount: reasoningHistoryCount,
      excludeReasoningFromContextBudget: excludeReasoningFromContextBudget,
      onHistorySelection: onHistorySelection,
      isThinkingPass: true,
      onRecallRouting: onRecallRouting == null
          ? null
          : (routing) => baseRouting = routing,
    );
    final thinkAgentId = StudioControllerOntology.specForAgent(agent)?.id;
    if (thinkAgentId == null) {
      throw StateError('Think controller has no Studio lane.');
    }
    final thinkBlocks = studioPreset.blocks
        .where(
          (block) =>
              block.injectionPoint == 'specificAgent' &&
              block.targetAgentId == thinkAgentId,
        )
        .map(
          (block) => block.type == StudioBlockType.instruction
              ? block.copyWith(
                  content: block.content.replaceAllMapped(
                    RegExp(
                      r'<(/?)thinking(?=[\s>/]|_rules\s*>)',
                      caseSensitive: false,
                    ),
                    (match) => '<${match.group(1)}audit',
                  ),
                )
              : block,
        );
    final thinkOffset = messages.length;
    messages.addAll(
      buildAgentMessages(
        agent: agent,
        context: context,
        config: config,
        studioPreset: studioPreset.copyWith(blocks: thinkBlocks.toList()),
        priorBriefs: const [],
        isFinalResponse: false,
        isThinkController: true,
        onRecallRouting: onRecallRouting == null
            ? null
            : (routing) => thinkRouting = routing,
      ),
    );
    if (baseRouting case final base?) {
      if (thinkRouting case final think?) {
        onRecallRouting?.call(
          StudioRecallRouting(base.coverage, base.source, [
            ...base.positions,
            for (final position in think.positions) thinkOffset + position,
          ]),
        );
      }
    }
    messages.add({
      'role': 'user',
      'content':
          'Audit the scene using the complete preset and context above. '
          'Return only the completed <audit>...</audit> block. '
          'Do not write the final roleplay response.',
    });
    return messages;
  }

  void _recordLorebookSlotClassifications(
    StudioContextSlot slot,
    Set<String>? emitted,
  ) {
    if (emitted == null) return;
    switch (slot) {
      case StudioContextSlot.staticContext:
        emitted.addAll(const {
          'charDescription',
          'charPersonality',
          'charScenario',
        });
        break;
      case StudioContextSlot.dynamicContext:
        emitted.addAll(const {
          'worldInfoBefore',
          'worldInfoAfter',
          'lorebooksMacro',
        });
        break;
      case StudioContextSlot.loreBefore:
        emitted.add('worldInfoBefore');
        break;
      case StudioContextSlot.loreAfter:
        emitted.add('worldInfoAfter');
        break;
      case StudioContextSlot.loreMacro:
        emitted.add('lorebooksMacro');
        break;
      case StudioContextSlot.characterCard:
        emitted.add('charDescription');
        break;
      case StudioContextSlot.characterPersonality:
        emitted.add('charPersonality');
        break;
      case StudioContextSlot.scenario:
        emitted.add('charScenario');
        break;
      default:
        break;
    }
  }

  void _recordLorebookMacroClassifications(
    String authoredContent,
    Set<String>? emitted,
  ) {
    if (emitted == null) return;
    final lower = authoredContent.toLowerCase();
    if (lower.contains('{{lorebooks}}')) emitted.add('lorebooksMacro');
    if (lower.contains('{{description}}')) emitted.add('charDescription');
    if (lower.contains('{{personality}}')) emitted.add('charPersonality');
    if (lower.contains('{{scenario}}')) emitted.add('charScenario');
  }

  void _addInstructionMessage(
    List<Map<String, dynamic>> messages,
    String role,
    String content,
  ) {
    final resolved = content.trim();
    if (resolved.isEmpty) return;
    // Group boundaries are folded into authored block content before macro
    // expansion. If the last macro expands empty, only the closing tag remains.
    // Keep the physical wrapper attached to the preceding system message rather
    // than emitting a tag-only API message.
    final closing = _standaloneClosingTag.firstMatch(resolved);
    final tagName = closing?.group(1);
    if (tagName != null &&
        messages.isNotEmpty &&
        _hasUnclosedOpeningTag(messages, tagName)) {
      final previous = messages.last;
      if (previous['role'] == 'system' && previous['content'] is String) {
        previous['content'] =
            '${previous['content'].toString().trimRight()}\n$resolved';
        return;
      }
    }
    messages.add({
      'role': _blockExpander.normalizeInstructionRole(role),
      'content': resolved,
    });
  }

  /// Emits a synthetic function-call tail: an `assistant` turn whose content is
  /// empty and which carries a single `tool_call`, followed by a `tool` result
  /// carrying [prefill]. This is the Glaze equivalent of wrapping an assistant
  /// prefill in a function response (see the SillyTavern "Silly Prefill"
  /// extension): the model continues writing from the already-emitted [prefill]
  /// instead of treating it as an unanswered/refused prompt. The `tool_call`
  /// id is derived from the block id so the pair is self-consistent within the
  /// request; `name`/`arguments` are fixed — the model only reads the prefill.
  void _addFunctionPrefillTail(
    List<Map<String, dynamic>> messages,
    String blockId,
    String prefill,
  ) {
    final callId = 'call_$blockId';
    messages.add({
      'role': 'assistant',
      'content': '',
      'tool_calls': [
        {
          'id': callId,
          'type': 'function',
          'function': {
            'name': 'glaze_prefill',
            'arguments': '{"mode":"assistant_prefill"}',
          },
        },
      ],
    });
    messages.add({'role': 'tool', 'tool_call_id': callId, 'content': prefill});
  }

  /// Sets [responseJsonSchema] (mutating the caller's map) to a strict JSON
  /// schema that forces the model to begin its reply with [prefill] and then
  /// continue in `content`. Used by `prefillStyle: 'structured'` blocks, which
  /// avoid the synthetic tool-call entirely — Gemini 3.8 rejects the function
  /// call for a missing `thought_signature`, while structured output carries
  /// no such requirement. The transport unwraps the returned object back into
  /// `prefix + content`.
  void _setStructuredPrefillSchema(
    String blockId,
    String prefill,
    Map<String, dynamic>? responseJsonSchema,
  ) {
    if (responseJsonSchema == null) return;
    responseJsonSchema
      ..clear()
      ..addAll({
        'type': 'object',
        'properties': {
          'prefix': {
            'type': 'string',
            'enum': [prefill],
          },
          'content': {'type': 'string'},
        },
        'required': ['prefix', 'content'],
        'additionalProperties': false,
      });
  }

  static final _standaloneClosingTag = RegExp(r'^</([A-Za-z][\w-]*)>$');

  bool _hasUnclosedOpeningTag(
    List<Map<String, dynamic>> messages,
    String tagName,
  ) {
    final escaped = RegExp.escape(tagName);
    final opening = RegExp('<$escaped(?:\\s[^>]*)?>');
    final closing = RegExp('</$escaped>');
    var balance = 0;
    for (final message in messages) {
      if (message['role'] != 'system' || message['content'] is! String) {
        continue;
      }
      final content = message['content'] as String;
      balance += opening.allMatches(content).length;
      balance -= closing.allMatches(content).length;
    }
    return balance > 0;
  }

  StudioContextSlot? _slotForBlockId(String blockId) => switch (blockId) {
    'char_card' => StudioContextSlot.characterCard,
    'char_personality' => StudioContextSlot.characterPersonality,
    'user_persona' => StudioContextSlot.userPersona,
    'scenario' => StudioContextSlot.scenario,
    'example_dialogue' => StudioContextSlot.exampleDialogue,
    'authors_note' => StudioContextSlot.authorsNote,
    'memory' => StudioContextSlot.memory,
    'summary' => StudioContextSlot.summary,
    'lore_before' => StudioContextSlot.loreBefore,
    'lore_after' => StudioContextSlot.loreAfter,
    'lore_macro' => StudioContextSlot.loreMacro,
    'recalled_messages' => StudioContextSlot.recalledMessages,
    'character_knowledge' => StudioContextSlot.characterKnowledge,
    'studio_session_state' => StudioContextSlot.studioSessionState,
    'runtime_dynamic' => StudioContextSlot.runtimeDynamic,
    _ => null,
  };

  /// Appends the expanded contents of preset blocks flagged
  /// `appendToLastMessage` to the last user-role history message, mirroring the
  /// classic `applyAppendToLastMessage` in the ordinary prompt builder. Studio
  /// history messages are not flagged `isHistory`, so the last user turn is
  /// located by `role` alone. No-op when there are no appendable entries or no
  /// user turn.
  List<PromptMessage> _applyAppendToLastMessage(
    List<PromptMessage> history,
    List<({String name, String content})> appendableEntries,
  ) {
    if (appendableEntries.isEmpty || history.isEmpty) return history;

    final lastUserIdx = history.lastIndexWhere((m) => m.role == 'user');
    if (lastUserIdx < 0) return history;

    final joined = appendableEntries
        .map((b) => b.content.trim())
        .where((s) => s.isNotEmpty)
        .join('\n\n');
    if (joined.isEmpty) return history;

    final blockNames = appendableEntries
        .map((b) => b.name.isNotEmpty ? b.name : 'block')
        .join(', ');
    final original = history[lastUserIdx];
    final updated = <PromptMessage>[...history];
    updated[lastUserIdx] = PromptMessage(
      role: original.role,
      content: '${original.content}\n\n$joined',
      isHistory: original.isHistory,
      blockName: '${original.blockName ?? 'Last user'} + $blockNames',
      sourceMessageId: original.sourceMessageId,
      reasoningContent: original.reasoningContent,
      imagePaths: original.imagePaths,
    );
    return updated;
  }

  List<Map<String, dynamic>> _historyWithReasoning(
    List<PromptMessage> history,
    int reasoningHistoryCount, {
    List<PromptMessage> depthMessages = const [],
    String? continueInstruction,
  }) {
    // Reasoning selection must run on the raw (unshifted) history so "last N
    // assistant turns" still means the same thing once depth-anchored blocks
    // get interleaved in below — depth insertion changes each message's
    // resulting list index, but not which of the ORIGINAL history messages
    // are the most recent assistant turns.
    final reasoningByMessage = <PromptMessage, String>{};
    final includeAll = reasoningHistoryCount == -1;
    var remaining = reasoningHistoryCount;
    for (
      var i = history.length - 1;
      i >= 0 && (includeAll || remaining > 0);
      i--
    ) {
      final message = history[i];
      if (message.role != 'assistant') continue;
      final reasoning = message.reasoningContent?.trim();
      if (reasoning?.isNotEmpty == true) {
        reasoningByMessage[message] = reasoning!;
        if (!includeAll) remaining--;
      }
    }
    final interleaved = insertContinueInstruction(
      interleaveDepthWithHistory(history, depthMessages),
      continueInstruction,
    );
    return interleaved.map<Map<String, dynamic>>((message) {
      final apiMap = message.toApiMap();
      final reasoning = reasoningByMessage[message];
      if (reasoning != null) apiMap['reasoning_content'] = reasoning;
      return apiMap;
    }).toList();
  }

  /// Resolves depth-anchored instruction blocks the same way an ordinary
  /// `direct`-mode instruction is resolved (macro expansion + role
  /// normalization), turning each into a [PromptMessage] ready for
  /// [interleaveDepthWithHistory].
  List<PromptMessage> _resolveDepthMessages(
    List<StudioPresetBlock> depthBlocks, {
    required StudioContext context,
    required List<StudioStageBrief> priorBriefs,
    required StudioPreset studioPreset,
  }) {
    final result = <PromptMessage>[];
    for (final block in depthBlocks) {
      final content = _blockExpander
          .expandStudioBlockContent(
            block.content,
            context: context,
            priorBriefs: priorBriefs,
            preset: studioPreset,
          )
          .trim();
      if (content.isEmpty) continue;
      result.add(
        PromptMessage(
          role: _blockExpander.normalizeInstructionRole(block.role),
          content: content,
          blockId: block.id,
          depth: block.depth ?? 0,
          isDepth: true,
        ),
      );
    }
    return result;
  }

  /// Shared messages for a batch: `static_context` + `dynamic_context` +
  /// `chat_history` (trimmed to [batchContextSize]).
  List<Map<String, dynamic>> buildSharedBatchMessages({
    required StudioContext context,
    required int batchContextSize,
    void Function(StudioHistorySelectionPlan plan)? onHistorySelection,
    void Function(int blockCount)? onRecallBlocks,
  }) {
    final dynamicContext = context.dynamicContext;
    if (onRecallBlocks != null) {
      final recall = Set<PromptMessage>.identity()
        ..addAll(context.messagesFor(StudioContextSlot.recalledMessages));
      // The batch protocol serializes only nonempty shared messages.
      onRecallBlocks(
        dynamicContext
            .where(
              (message) =>
                  recall.contains(message) && message.content.isNotEmpty,
            )
            .length,
      );
    }
    final messages = <Map<String, dynamic>>[
      ...context.staticContext.map((message) => message.toApiMap()),
      ...dynamicContext.map((message) => message.toApiMap()),
    ];
    final plan = StudioHistoryLimiter.planTrackerHistory(
      context.history,
      batchContextSize,
      selectionPolicy: 'batch_tail_window',
    );
    onHistorySelection?.call(plan);
    messages.addAll(plan.messages.map((message) => message.toApiMap()));
    return messages;
  }

  /// Per-agent task text for a batch run: only the blocks addressed to THIS
  /// agent, plus its runtime envelope.
  ///
  /// Shared pre-gen instructions are deliberately absent — they are emitted
  /// once into the batch's `<role>` element (see [batchRoleText]). Repeating
  /// them here put every shared block into the prompt once per agent on top of
  /// the `<role>` copy — seven times over for a six-controller group — and all
  /// of those copies sat in `<agents>`, the volatile tail that the provider's
  /// prompt cache never covers. It also made the six `<agent_task>` bodies
  /// mostly identical, burying the part that actually differs between them.
  String buildPerAgentTaskText({
    required StudioAgent agent,
    required StudioConfig config,
    required StudioPreset studioPreset,
    required StudioContext context,
  }) {
    final specId = StudioControllerOntology.specForAgent(agent)?.id;
    final routedBlocks =
        studioPreset.blocks
            .where(
              (b) =>
                  b.injectionPoint == 'specificAgent' &&
                  b.targetAgentId == specId,
            )
            .where((b) => !_blockExpander.isRuntimeComputedBlock(b))
            .toList()
          ..sort((a, b) => a.order.compareTo(b.order));
    final blocks = resolveEnabledStudioPresetBlocks(routedBlocks);
    final buffer = StringBuffer();
    for (final block in blocks) {
      final content = _blockExpander
          .expandStudioBlockContent(
            block.content,
            context: context,
            preset: studioPreset,
          )
          .trim();
      if (content.isEmpty) continue;
      buffer
        ..writeln(content)
        ..writeln();
    }
    final spec = StudioControllerOntology.specForAgent(agent);
    if (spec != null) {
      buffer.writeln(_promptText.intermediateRuntimeEnvelope(spec, agent));
    }
    return buffer.toString().trim();
  }

  /// Role text for the `<role>` element: the shared pre-gen instruction text
  /// broadcast to every controller (specific-agent and context blocks excluded).
  String batchRoleText(
    StudioConfig config,
    StudioPreset studioPreset,
    StudioContext context,
  ) {
    final routedBlocks =
        studioPreset.blocks
            .where((b) => b.injectionPoint == 'pregen')
            .where((b) => b.mode == 'direct')
            .where((b) => !_blockExpander.isRuntimeComputedBlock(b))
            .toList()
          ..sort((a, b) => a.order.compareTo(b.order));
    final blocks = resolveEnabledStudioPresetBlocks(routedBlocks);
    final buffer = StringBuffer();
    for (final block in blocks) {
      final content = _blockExpander
          .expandStudioBlockContent(
            block.content,
            context: context,
            preset: studioPreset,
          )
          .trim();
      if (content.isNotEmpty) buffer.writeln(content);
    }
    return buffer.toString().trim();
  }

  List<Map<String, dynamic>> applyRegexesForStages({
    required List<Map<String, dynamic>> messages,
    required Set<String> stages,
    required StudioContext context,
  }) {
    return applyStudioRegexes(
      messages: messages,
      stages: stages,
      entries: _readStudioRegexes(),
      macroContext: context.macroContext,
    );
  }
}
