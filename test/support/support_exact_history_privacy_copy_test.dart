import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

// Source assets only: no rootBundle, EasyLocalization, App or provider startup.
void main() {
  for (final language in ['en', 'ru']) {
    test(
      '$language privacy copy describes inspection, Send, and approval boundaries',
      () async {
        final m =
            jsonDecode(
                  await File(
                    'assets/translations/$language.json',
                  ).readAsString(),
                )
                as Map<String, dynamic>;
        final local = m['support_privacy_section_local_notice'] as String;
        final model = m['support_privacy_section_model_notice'] as String;
        final metadata = m['support_privacy_metadata_only'] as String;
        final russian = language == 'ru';
        for (final phrase
            in russian
                ? [
                    'может проверять выбранные данные локально',
                    'модель, она получает результат инструмента',
                    'Это не нулевая передача данных',
                    'требуют отдельного права передачи модели',
                    'Переключатель сам ничего не читает и не отправляет',
                  ]
                : [
                    'can inspect selected data locally',
                    'the model calls an inspection tool, it receives the tool result',
                    'This is not zero data sharing',
                    'require a separate model-sharing right',
                    'A toggle itself reads and sends nothing',
                  ]) {
          expect(local, contains(phrase));
        }
        for (final phrase
            in russian
                ? [
                    'Send передаёт текущий чат выбранной модели без дополнительного подтверждения каждого промпта',
                    'отдельно управляют включением выбранной игровой истории и других источников',
                    'Ключи не входят в промпт или результаты инструментов',
                    'недоступные загрузчики отдельных категорий не включаются разрешением',
                  ]
                : [
                    'Send shares the current chat with the selected model without an extra approval for each prompt',
                    'separately control including selected game history and other sources',
                    'Keys do not enter prompts or tool results',
                    'permissions cannot enable unavailable category loaders',
                  ]) {
          expect(model, contains(phrase));
        }
        expect(
          model,
          isNot(
            contains(
              russian
                  ? 'Запуск LLM и загрузка содержимого пока недоступны'
                  : 'LLM execution and content loading are unavailable',
            ),
          ),
        );
        expect(
          metadata,
          contains(
            russian
                ? 'В этом окне выбора только метаданные'
                : 'This picker contains metadata only',
          ),
        );
        expect(
          metadata,
          contains(
            russian
                ? 'это окно не загружает и не показывает содержимое'
                : 'this picker does not load or preview content',
          ),
        );
        expect(
          metadata,
          contains(
            russian
                ? 'не даёт права чтения или передачи'
                : 'grants no reading or sharing rights',
          ),
        );
        expect(
          m['support_privacy_right_modelGameHistory'],
          russian
              ? 'Передать историю игровой сессии'
              : 'Share game-session history',
        );
        expect(
          m['support_privacy_right_modelSupportHistory'],
          russian
              ? 'Передать историю чата Астории'
              : 'Share Astoria chat history',
        );
        expect(
          m['support_privacy_right_reportGameHistory'],
          russian
              ? 'Включить выбранную игровую историю в отчёт'
              : 'Include selected game history in a report',
        );
        expect(
          m['support_privacy_right_reportSupportHistory'],
          russian
              ? 'Включить выбранную историю Астории в отчёт'
              : 'Include selected Astoria history in a report',
        );
        expect(
          m['support_privacy_right_reportPersonalDataAttachments'],
          russian
              ? 'Включить выбранные личные данные и вложения в отчёт'
              : 'Include selected personal data and attachments in a report',
        );
        expect(
          m['support_privacy_section_report_notice'],
          russian
              ? 'Отчёт не создаётся и не отправляется переключателем. Экспорт и точный предварительный просмотр пока недоступны; согласие модели не является согласием на отчёт.'
              : 'Toggles neither create nor send reports. Export and exact preview are unavailable; model consent is not report consent.',
        );
        expect(
          m['support_privacy_section_changes_notice'],
          contains(
            russian
                ? 'удаление, восстановление и другие разрушительные операции сохраняют отдельное точное подтверждение'
                : 'deletion, restoration and other destructive operations retain separate exact approval',
          ),
        );
        expect(
          m['support_privacy_section_changes_notice'],
          contains(
            russian
                ? 'Это общее предварительное право, а не сохранённое подтверждение любого действия'
                : 'This is a shared prerequisite, not saved approval for every action',
          ),
        );
        expect(
          m['support_privacy_section_changes_notice'],
          contains(
            russian
                ? 'Перегенерация ответа меняет только текст и не повторяет выполненные действия'
                : 'Regeneration changes answer text only and does not replay completed actions',
          ),
        );
        expect(
          m['support_privacy_section_network_notice'],
          contains(
            russian
                ? 'Исполнитель проверок пока недоступен'
                : 'The test executor is unavailable',
          ),
        );
      },
    );
  }
}
