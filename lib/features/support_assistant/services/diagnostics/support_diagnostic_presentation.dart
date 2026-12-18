import '../../../../core/credentials/secret_redactor.dart';
import '../../../../core/llm/transport/native_tool_types.dart';
import '../../models/support_app_action.dart' show SupportAppActionCode;
import 'support_diagnostic_metadata_finding.dart';
import 'support_diagnostic_causal_source.dart';

/// Passive run-local presentation, not an executor, parser or provenance store.
/// Record ONLY after the original ROOT and call/result correlation check, before
/// DCP/annotations. Retain finite facts, never result objects or private bodies.
/// Render at the original reply's FIFO settlement with its CURRENT redactor.
final class SupportDiagnosticPresentation {
  static const retainedReceipts = 8;
  static const footerCharacters = 8192;
  static const answerCharacters = NativeToolLimits.textCharacters;
  final _receipts = <_DiagnosticReceipt>[];
  final _causal = <SupportDiagnosticCausalObservation>[];
  var _received = 0, _evicted = 0;
  var _causalOmitted = 0;
  var _persisted = 0, _uncertain = 0, _navigation = 0, _unknownEffect = 0;
  bool _started = false, _failed = false;

  void start() => _started = true; // Attempted loop, never proof of a check.

  void record(NativeToolCall call, NativeToolResult result) {
    if (call.id != result.callId || call.name != result.name) return;
    _received++;
    final nativeOk = result.content['ok'];
    final ok = nativeOk == true;
    final reportedOk = switch (nativeOk) {
      true => 'true',
      false => 'false',
      _ => 'unknown',
    };
    _failed = _failed || !ok;
    final effect = switch (result.content['effect']) {
      'none' => 'none',
      'persisted' => 'persisted',
      'uncertain' => 'uncertain',
      'navigation' => 'navigation',
      _ => 'unknown',
    };
    switch (effect) {
      case 'persisted':
        _persisted++;
        break;
      case 'uncertain':
        _uncertain++;
        break;
      case 'navigation':
        _navigation++;
        break;
      case 'unknown':
        _unknownEffect++;
        break;
    }
    if (_receipts.length == retainedReceipts) {
      _evicted++;
      return; // Effect/failure accounting above is NEVER evicted.
    }
    final data = result.content['data'];
    final nativeCode = result.content['code'];
    final code = SupportAppActionCode.values.any((c) => c.name == nativeCode)
        ? nativeCode as String
        : 'unknown';
    final finding = ok && effect == 'none' && data is Map<String, Object?>
        ? SupportDiagnosticMetadataFinding.observe(
            call.name,
            call.arguments,
            data,
          )
        : null;
    if (ok && effect == 'none' && data is Map<String, Object?>) {
      for (final observation in SupportDiagnosticCausalSource.observe(
        call,
        data,
      )) {
        if (_causal.any(
          (event) => event.eventReference == observation.eventReference,
        )) {
          continue;
        }
        if (_causal.length == retainedReceipts) {
          _causalOmitted++;
          continue;
        }
        _causal.add(observation);
      }
    }
    _receipts.add(
      _DiagnosticReceipt(call.id, call.name, reportedOk, code, effect, finding),
    );
  }

  String present(
    String originalText, {
    required String settlementStatus,
    required SecretRedactor redactor,
  }) {
    final status = switch (settlementStatus) {
      'complete' => 'complete',
      'stopped' => 'stopped',
      'error' => 'error',
      'limited' => 'limited',
      _ => 'unknown',
    };
    // ToolOutcome replaces model prose with native factual text on these
    // branches. A Source-only/plain transport partial is STILL model narrative.
    final providerNarrative =
        !(_received > 0 &&
            (status != 'complete' ||
                _failed ||
                _persisted + _uncertain + _navigation + _unknownEffect > 0));
    var hidden = _evicted;
    final observations = <String>[];
    for (final receipt in _receipts) {
      final line = receipt.line;
      // Never replace an unsafe call ID with a different purported reference or
      // slice a secret literal. Omit the whole observation and report the gap.
      if (redactor.redactText(line) != line) {
        hidden++;
      } else {
        observations.add(line);
      }
    }
    final causalLines = <String>[];
    final visibleEvidence = <SupportDiagnosticCausalObservation>[];
    for (final observation in _causal) {
      final value = observation.assessment.toJson(
        evidenceId: observation.evidenceId,
      );
      final explanation =
          observation.assessment.observedFactCode ==
              'recorded_studio_controller_batch_retry_decision'
          ? ' Studio решил повторить весь пакет: в этой попытке отсутствовал '
                'или был непригоден результат обязательного трекера. '
                'Запись не объясняет, почему результат оказался непригоден или отсутствовал.'
          : '';
      final line =
          '- Evidence `${observation.evidenceId}`; '
          'observedFactCode=${value['observedFactCode']}; '
          'factConfidence=confirmed_by_check; '
          'causalDiagnosis=${value['causalDiagnosis']}; '
          'causalStatementCode=${value['causalStatementCode']}; '
          'alternatives=${(value['alternatives'] as List).join(', ')}; '
          'missingEvidence=${(value['missingEvidence'] as List).join(', ')}; '
          'nextSafeStep=${value['nextSafeStep']}.$explanation';
      if (redactor.redactText(line) != line) {
        hidden++;
      } else {
        causalLines.add(line);
        visibleEvidence.add(observation);
      }
    }
    final studioLinks = [
      ..._studioRuns(visibleEvidence),
      ..._studioLinks(visibleEvidence),
    ].where((line) => redactor.redactText(line) == line);
    final heading = providerNarrative
        ? '### Ответ модели — гипотезы и предложения (UNCONFIRMED)'
        : '### Нативное фактическое завершение запроса';
    var omittedNarrative = false;
    String footer({required bool showLinks}) => [
      '---',
      '### Нативные наблюдения — не вывод модели',
      'Статус ответа: $status. '
          '${_started ? 'Диагностический цикл начат; это не доказательство выполненной проверки.' : 'executor_not_started: нативный диагностический цикл не запускался.'}',
      'Получено коррелированных квитанций: $_received. '
          'Область каждого наблюдения: this_tool_observation_only.',
      if (observations.isEmpty)
        '- Доступных наблюдений нет; проверка и её результат не подтверждены.'
      else
        ...observations,
      '### Гипотезы и недостающие доказательства',
      if (causalLines.isEmpty)
        '- causalDiagnosis: insufficient_data. Метаданные не доказывают полную первопричину.'
      else ...[
        ...causalLines,
        if (showLinks) ...studioLinks,
        '- probable_cause относится только к связанному записанному симптому; '
            'это не доказательство полной первопричины и не результат воспроизведения.',
      ],
      '- Полнота истории unknown; отсутствующие, усечённые (truncated) или '
          'вытесненные (evicted) данные не являются доказательством исправности.',
      '- Произвольные Source4 payloads не интерпретируются: допускается только '
          'строгая конечная проекция записанного runtime; текст источников не копируется.',
      if (hidden > 0)
        '- Не показано квитанций: $hidden (лимит или текущая редакция секретов); '
            'их ссылки и подробности unavailable.',
      if (_causalOmitted > 0)
        '- Наблюдений runtime сверх лимита: $_causalOmitted.',
      if (omittedNarrative)
        '- Ответ модели целиком опущен из-за лимита размера; частичные строки не публикуются.',
      '### Предложенные и применённые исправления',
      '- Предложения модели: UNCONFIRMED; этот диагностический путь разрешает только чтение.',
      '- Фактические квитанции эффектов: persisted=$_persisted; uncertain=$_uncertain; '
          'navigation=$_navigation; unknown=$_unknownEffect. '
          '${_received == 0 ? 'Квитанций нет; отсутствие изменений не доказано.' : 'Остальные квитанции: effect=none; это не доказательство для непроверенных действий.'}',
      '- Следующий безопасный шаг: получить недостающие доказательства; '
          'исправление — отдельным обычным запросом с требуемым нативным подтверждением.',
    ].join('\n\n');
    String boundedFooter() {
      final withLinks = footer(showLinks: true);
      return withLinks.length <= footerCharacters
          ? withLinks
          : footer(showLinks: false);
    }

    var summary = boundedFooter();
    final prefix = '$heading\n\n';
    if (prefix.length + originalText.length + summary.length + 2 >
        answerCharacters) {
      // Existing factual settlement (including unexpected/uncertain effects)
      // wins over presentation. NEVER replace or conceal it for a footer.
      if (!providerNarrative) return originalText;
      omittedNarrative = true;
      summary = boundedFooter();
    }
    final generated = '$prefix$summary';
    if (summary.length > footerCharacters ||
        redactor.redactText(generated) != generated) {
      return originalText; // Presentation cannot defeat the current secret policy.
    }
    return '$prefix${omittedNarrative ? '' : '$originalText\n\n'}$summary';
  }

  // Source4 positions belong to the one navigation repo for this Send. Use
  // native identity links only, never neighboring positions or attempt alone.
  static Iterable<String> _studioRuns(
    List<SupportDiagnosticCausalObservation> evidence,
  ) sync* {
    final runs = <String, Map<int, SupportDiagnosticCausalObservation>>{};
    for (final event in evidence) {
      final reference = event.studioRunReference;
      if (reference == null || event.studioEvidence == null) continue;
      (runs[reference] ??= {}).putIfAbsent(event.eventReference, () => event);
    }
    for (final run
        in runs.values
            .where((run) {
              // Some events independently attest a stage outcome or identify
              // a useful next check even without other reads from the run.
              return run.length >= 2 ||
                  switch (run.values.single.studioEvidence) {
                    SupportStudioEvidence.stopAppended ||
                    SupportStudioEvidence.stopRejected ||
                    SupportStudioEvidence.stopEmpty ||
                    SupportStudioEvidence.stopFailed ||
                    SupportStudioEvidence.writerCompleted ||
                    SupportStudioEvidence.auditLaterClose ||
                    SupportStudioEvidence.auditUnclosed ||
                    SupportStudioEvidence.auditNoVisibleText ||
                    SupportStudioEvidence.saveRejected ||
                    SupportStudioEvidence.appendRejected ||
                    SupportStudioEvidence.postProcessingReplaced ||
                    SupportStudioEvidence.postProcessingKept ||
                    SupportStudioEvidence.postProcessingBlocked => true,
                    _ => false,
                  };
            })
            .take(2)) {
      final stages = <String, List<String>>{};
      for (final event in run.values) {
        final (stage, description) = switch (event.studioEvidence!) {
          SupportStudioEvidence.phaseCompleted => (
            'Предгенерация',
            'завершена',
          ),
          SupportStudioEvidence.phaseBlocked => (
            'Предгенерация',
            'заблокирована обязательным трекером',
          ),
          SupportStudioEvidence.phaseFailed => (
            'Предгенерация',
            'записан сбой',
          ),
          SupportStudioEvidence.phaseSkipped => (
            'Предгенерация',
            'записан пропуск',
          ),
          SupportStudioEvidence.retry => (
            'Повтор контроллеров',
            'назначен повтор всего пакета',
          ),
          SupportStudioEvidence.writerCompleted => (
            'Writer',
            'вызов завершился',
          ),
          SupportStudioEvidence.writerFailed => (
            'Writer',
            'записан сбой вызова',
          ),
          SupportStudioEvidence.writerPartial => (
            'Writer',
            'получен частичный текст',
          ),
          SupportStudioEvidence.writerCancelled => ('Writer', 'вызов отменён'),
          SupportStudioEvidence.auditLaterClose => (
            'Разбор аудита',
            'найдено несколько закрывающих тегов; использован последний',
          ),
          SupportStudioEvidence.auditUnclosed => (
            'Разбор аудита',
            'парсер не нашёл закрывающий тег',
          ),
          SupportStudioEvidence.auditNoVisibleText => (
            'Разбор аудита',
            'после закрывающего тега нет видимого текста',
          ),
          SupportStudioEvidence.postProcessingReplaced => (
            'Постобработка',
            'трекер заменил текст внутри пайплайна',
          ),
          SupportStudioEvidence.postProcessingKept => (
            'Постобработка',
            'трекер вернул пустой результат; сохранён предыдущий текст пайплайна',
          ),
          SupportStudioEvidence.postProcessingBlocked => (
            'Постобработка',
            'трекер исчерпал попытки и заблокировал выдачу ответа',
          ),
          SupportStudioEvidence.saved => (
            'Сохранение',
            'ответ записан в локальный чат',
          ),
          SupportStudioEvidence.saveRejected => (
            'Сохранение',
            'запись отклонена',
          ),
          SupportStudioEvidence.saveFailed => (
            'Сохранение',
            'записан сбой записи',
          ),
          SupportStudioEvidence.appended => (
            'Сохранение',
            'продолжение дописано локально',
          ),
          SupportStudioEvidence.appendRejected => (
            'Сохранение',
            'запись продолжения отклонена',
          ),
          SupportStudioEvidence.appendEmpty => (
            'Сохранение',
            'нет текста для дописывания',
          ),
          SupportStudioEvidence.appendFailed => (
            'Сохранение',
            'сбой записи продолжения',
          ),
          SupportStudioEvidence.stopAppended => (
            'Сохранение',
            'по Stop частичное продолжение дописано в исходное сообщение',
          ),
          SupportStudioEvidence.stopRejected => (
            'Сохранение',
            'по Stop запись частичного продолжения отклонена',
          ),
          SupportStudioEvidence.stopEmpty => (
            'Сохранение',
            'по Stop нет текста продолжения для записи',
          ),
          SupportStudioEvidence.stopFailed => (
            'Сохранение',
            'по Stop записан сбой сохранения частичного продолжения',
          ),
        };
        (stages[stage] ??= []).add('$description (`${event.evidenceId}`)');
      }
      final nextCheck = _studioNextCheck(run.values);
      yield '- Один записанный прогон Studio: '
          '${[
            for (final stage in const ['Предгенерация', 'Повтор контроллеров', 'Writer', 'Разбор аудита', 'Постобработка', 'Сохранение'])
              if (stage != 'Разбор аудита' || stages.containsKey(stage)) '$stage — ${stages[stage]?.join(', ') ?? 'нет подтверждения'}',
          ].join('; ')}. '
          'Связь по прогону не доказывает причинность, показ ответа или синхронизацию.'
          '${nextCheck == null ? '' : ' $nextCheck'}';
    }
  }

  static String? _studioNextCheck(
    Iterable<SupportDiagnosticCausalObservation> events,
  ) {
    final evidence =
        <SupportStudioEvidence, SupportDiagnosticCausalObservation>{};
    for (final event in events) {
      final outcome = event.studioEvidence;
      if (outcome != null) evidence.putIfAbsent(outcome, () => event);
    }
    String check(SupportStudioEvidence outcome, String instruction) =>
        'Следующая проверка (`${evidence[outcome]!.evidenceId}`): $instruction';

    if (evidence.containsKey(SupportStudioEvidence.postProcessingBlocked)) {
      return check(
        SupportStudioEvidence.postProcessingBlocked,
        'сопоставь результат постобработки с её собственными попытками запроса; '
        'завершение Writer не объясняет сбой трекера.',
      );
    }
    for (final outcome in const [
      SupportStudioEvidence.saveRejected,
      SupportStudioEvidence.appendRejected,
      SupportStudioEvidence.stopRejected,
    ]) {
      if (evidence.containsKey(outcome)) {
        return check(
          outcome,
          'проверь, какой вариант сообщения сейчас выбран и что в нём '
          'действительно записано; причина отклонения этой записью не установлена.',
        );
      }
    }
    for (final outcome in const [
      SupportStudioEvidence.auditUnclosed,
      SupportStudioEvidence.auditNoVisibleText,
    ]) {
      if (evidence.containsKey(outcome)) {
        return check(
          outcome,
          'сопоставь границу аудита и видимый текст в ответе Writer этого вызова, если его захват сохранился.',
        );
      }
    }
    if (evidence.containsKey(SupportStudioEvidence.writerCompleted) &&
        !evidence.keys.any(_isStudioSettlement)) {
      return check(
        SupportStudioEvidence.writerCompleted,
        'поищи в диагностике этого прогона результат локальной записи '
        '(сохранение, дописывание или Stop). Без него результат записи неизвестен.',
      );
    }
    return null;
  }

  static bool _isStudioSettlement(SupportStudioEvidence outcome) =>
      switch (outcome) {
        SupportStudioEvidence.saved ||
        SupportStudioEvidence.saveRejected ||
        SupportStudioEvidence.saveFailed ||
        SupportStudioEvidence.appended ||
        SupportStudioEvidence.appendRejected ||
        SupportStudioEvidence.appendEmpty ||
        SupportStudioEvidence.appendFailed ||
        SupportStudioEvidence.stopAppended ||
        SupportStudioEvidence.stopRejected ||
        SupportStudioEvidence.stopEmpty ||
        SupportStudioEvidence.stopFailed => true,
        _ => false,
      };

  static List<String> _studioLinks(
    List<SupportDiagnosticCausalObservation> evidence,
  ) {
    final unique = <int, SupportDiagnosticCausalObservation>{};
    for (final event in evidence) {
      unique.putIfAbsent(event.eventReference, () => event);
    }
    final lines = <String>[];
    for (final retry in unique.values) {
      if (retry.studioEvidence != SupportStudioEvidence.retry) continue;
      final phase = unique[retry.phaseReference];
      final phaseOutcome = switch (phase?.studioEvidence) {
        SupportStudioEvidence.phaseCompleted => 'завершилась',
        SupportStudioEvidence.phaseBlocked =>
          'заблокировалась из-за обязательного трекера',
        _ => null,
      };
      if (phase != null && phaseOutcome != null) {
        lines.add(
          '- Evidence `${retry.evidenceId}` + `${phase.evidenceId}`: '
          'решение о повторе записано в этой фазе предгенерации; фаза '
          '$phaseOutcome. Эта связь не определяет, какой пакет или попытка '
          'привели к итогу фазы.',
        );
      }
      if (lines.length >= 2) break;
    }
    return lines.take(2).toList(growable: false);
  }
}

final class _DiagnosticReceipt {
  const _DiagnosticReceipt(
    this.id,
    this.tool,
    this.ok,
    this.code,
    this.effect,
    this.finding,
  );
  final String id, tool, ok, code, effect;
  final SupportDiagnosticMetadataFinding? finding;

  String get line {
    final observed = finding;
    return '- Evidence: `$id` / `$tool`; ok=$ok; code=$code; effect=$effect. '
        '${observed == null ? 'metadata_finding: unknown (не проверено этим блоком).' : '${observed.code}; confidence=confirmed_by_check; missingEvidence: ${observed.missing.join(', ')}.'}';
  }
}
