# Построчное хранение сообщений чата

**Статус:** срезы A–C реализованы; D–E остаются в плане. При открытии подходящей
legacy-сессии приложение пытается перенести её с блокирующим экраном прогресса;
наличие механизма не означает, что конкретная пользовательская сессия уже
перенесена. Общая архитектура и Memory Book/прочие DB агрегаты описаны в
[`UNIFIED_DATABASE_ACCESS_REFACTOR.md`](UNIFIED_DATABASE_ACCESS_REFACTOR.md).
**Дата:** 2026-11-19, обновлено 2026-11-24.  
**Исходная точка:** `c75db9e4` (`fix(chat): reduce long-session regeneration stalls`).  
**Реализация:** `b410661b` (A–B, схема v145), `a0aa475a` (C, схема v146),
`74a8d254` (репетиция на копии реальной базы).  
**Область:** `chat_sessions.messages_json`, `ChatRepo`, prompt assembly,
backup/restore, cloud sync, native history и служебные читатели истории.

## 1. Причина

Сейчас вся история сессии хранится одним JSON-массивом в
`chat_sessions.messages_json`. Любое изменение сообщения потенциально требует:

1. прочитать весь blob;
2. передать его из SQLite executor;
3. декодировать весь массив;
4. изменить один элемент;
5. заново сериализовать и записать весь массив.

Реальная проблемная сессия содержит 1029 сообщений и около 89 МБ в
`messages_json`. До исправления `c75db9e4` сценарий Delete → Regenerate не
показывал начало генерации более 30 секунд. После удаления лишних декодирований
и последовательных snapshot-запросов durable delete всё ещё занимает около
4,4 секунды на этой базе. Это предел blob-модели, а не повод убирать защищающий
целостность write barrier.

Построчное хранение нужно, чтобы стоимость append/edit/delete зависела от
изменяемых сообщений, а не от полного размера сессии. Само по себе оно не
устранит стоимость загрузки всей истории: для этого последующим срезом нужны
постраничный UI/read API и ограниченная token budget сборка prompt.

## 2. Цели и нецели

### Цели

- Одна строка SQLite на одно логическое сообщение.
- Append/edit/delete без чтения и перезаписи остальных сообщений.
- Сохранение точного порядка, всех swipe/agent-swipe вариантов, reasoning,
  attachments, lorebook/memory metadata и Studio outputs.
- Атомарность generation commit, canon/tracker rollback и acceptance writes.
- Безопасная, возобновляемая миграция существующих сессий без долгой работы в
  `onUpgrade` и без обязательной миграции всей базы при запуске.
- Сохранение внешних backup/import форматов на первом этапе.
- Возможность читать историю с конца диапазонами для prompt token budget.

### Нецели первого этапа

- Не раскладывать каждое поле `ChatMessage`, swipe, attachment или Studio output
  в отдельную таблицу.
- Не менять пользовательский формат backup только ради внутренней схемы.
- Не убирать session write queue, ownership fences, source-currentness checks
  или compare-and-swap guards.
- Не обещать ускорение полного открытия/рендера 89-МБ чата, пока `ChatState` и
  WebView всё ещё требуют полный `List<ChatMessage>`.
- Не выполнять сетевые/provider вызовы для проверки миграции.

## 3. Инварианты

1. Каноническим является ровно один storage backend для каждой сессии:
   legacy blob либо активное поколение message rows.
2. Незавершённые staging-строки никогда не видны обычным читателям.
3. Переключение legacy → rows происходит атомарно после проверки количества,
   порядка и содержимого.
4. `message_id` нельзя использовать как физический primary key: legacy-данные
   могут содержать пустые или неуникальные ID. Позиционное поведение должно
   сохраниться.
5. Swipe identity остаётся тройкой `messageId/swipeId/agentSwipeId`; выбор
   варианта и tracker/canon anchors не должны приблизительно сопоставляться.
6. Generation result не может примениться после изменения base revision,
   target message или выбранной вариации.
7. Session deletion каскадно удаляет активные и staging message rows.
8. Ошибка, отмена, disk-full или падение процесса до переключения оставляют
   legacy blob каноническим и пригодным для повторной попытки.
9. Порядок сообщений задаётся storage-полем, а не timestamp или message ID.
10. Экспорт и импорт должны давать логически тот же упорядоченный список
    `ChatMessage`, независимо от внутреннего backend.

## 4. Предлагаемая схема

Названия окончательно утвердить вместе с Drift-моделью. Базовый вариант:

```sql
CREATE TABLE chat_message_rows (
  row_id              INTEGER PRIMARY KEY AUTOINCREMENT,
  session_id          TEXT NOT NULL,
  storage_generation  INTEGER NOT NULL,
  position_key        INTEGER NOT NULL,
  message_id          TEXT NOT NULL,
  role                TEXT NOT NULL,
  message_timestamp   INTEGER,
  message_json        TEXT NOT NULL,
  updated_at          INTEGER NOT NULL DEFAULT 0,
  FOREIGN KEY(session_id) REFERENCES chat_sessions(session_id)
    ON DELETE CASCADE
);

CREATE UNIQUE INDEX idx_chat_message_rows_position
  ON chat_message_rows(session_id, storage_generation, position_key);

CREATE INDEX idx_chat_message_rows_message_id
  ON chat_message_rows(session_id, storage_generation, message_id);
```

Как реализовано: state хранится отдельно, в `chat_message_storage_rows`
(строка существует ⇔ сессия row-backed), поля `chat_sessions` не добавлялись:

```text
chat_message_storage_rows
  session_id          PK, FK → chat_sessions ON DELETE CASCADE
  active_generation   поколение, видимое читателям (> 0)
  revision            монотонная CAS-граница (> 0)
  message_count       дешёвая projection (>= 0)
```

`chat_message_rows` создана по схеме выше с двумя CHECK-ограничениями
(положительные `storage_generation`/`position_key`, непустые `role` и
`message_json`). `position_key` начинается с 1; неполное поколение миграции —
generation 1, читателям видно только поколение из state-строки.

Дополнительные cached metadata (`first timestamp`, `last preview`, origin)
добавлять только для уже существующих запросов, которые сейчас используют
SQLite JSON-функции над blob. Кэши обновляются в той же транзакции, что rows.

### Почему `message_json` остаётся

На первом этапе вся сериализованная форма одного `ChatMessage` остаётся в
одной строке. Это сохраняет Freezed/JSON codec и снижает риск потери редких
полей. `message_id`, `role` и timestamp — индексируемые проекции; helper записи
обязан получать их из того же объекта и проверять согласованность.

Swipes можно вынести отдельно позже, только если измерения покажут отдельные
многомегабайтные сообщения. Сейчас основная проблема — 89-МБ session blob.

### Порядок

`position_key` — 64-битный ключ порядка с промежутками. Append получает ключ
после последнего; delete не требует перенумерации. Если операция вставки между
двумя соседними ключами исчерпала промежуток, репозиторий перенумеровывает одну
сессию внутри её write queue. Нельзя использовать timestamp как порядок.

## 5. Repository API

Сначала ввести storage abstraction, чтобы feature-код не выбирал backend:

```text
loadSessionMetadata(sessionId)
loadAllMessages(sessionId)
loadMessageRange(sessionId, beforePosition, limit)
loadMessageByIdentity(sessionId, messageId, occurrence/position)
appendMessage(... expectedRevision ...)
mutateMessage(... expectedRevision/identity ...)
deleteMessages(... expectedRevision ...)
replaceOrderedMessages(...)       // только для branch/import/repair
streamMessagesForExport(sessionId)
```

`ChatSession` можно временно продолжать собирать с полным `messages`, но новые
mutation paths не должны проходить через `mutateSession`, если меняется одно
сообщение. Session metadata и message writes должны иметь раздельные методы.

Любая feature-операция, которой одновременно нужны rows и tracker/canon/
manifest/acceptance записи, выполняет их в одной Drift-транзакции. Возвращаемое
состояние строится из уже известных изменённых объектов, а не повторной полной
загрузки.

## 6. Миграция

### 6.1 Schema upgrade

Следующая версия схемы только создаёт таблицу, индексы и storage-state поля.
`onUpgrade` не декодирует `messages_json` и не мигрирует все сессии.

Новые установки и новые сессии после включения feature сразу используют rows.
Старые сессии остаются `message_storage_version = 0`, пока не мигрированы.

### 6.2 Lazy/resumable migration одной сессии

1. Прочитать legacy row и зафиксировать исходные `message_revision`, размер и
   hash `messages_json`.
2. Выделить новое `storage_generation`.
3. Один раз декодировать blob и писать staging rows ограниченными batch.
4. После каждого batch сохранять resumable progress; staging generation не
   виден обычным читателям.
5. Проверить count, порядок, обязательные проекции и rolling hash
   канонического JSON представления.
6. Под session write queue выполнить короткую транзакцию и CAS-проверку, что
   исходный blob/revision не изменился.
7. Атомарно выставить `message_storage_version = 1`, активное generation,
   count и увеличить revision.
8. Очистить legacy blob только в согласованной политикой точке. До решения о
   downgrade/rollback он может временно оставаться frozen fallback, но после
   переключения не должен синхронно перезаписываться при каждой mutation.
9. Удалить старые/stale staging generations после успешного переключения либо
   при следующем обслуживании.

Если CAS не прошёл, staging generation удаляется или переиспользуется только
после полной повторной валидации. Нельзя объединять строки со свежим blob.

### 6.3 Когда запускать

- Не при startup schema upgrade.
- **Реализовано:** автоматическая попытка переноса конкретной подходящей
  legacy-сессии при открытии чата, с блокирующим экраном прогресса, безопасной
  паузой/продолжением и явным выходом в legacy при ошибке. Дополнительно остаётся
  явное обслуживание одной выбранной сессии в истории чатов.
- Массовой фоновой миграции всех сессий нет.
- До переключения каноническим остаётся legacy источник. Наличие автомиграции не
  доказывает, что миграция прошла для каждой сессии: проверять backend/status и
  причину остановки отдельно, не объявлять успех по одному запуску приложения.

### 6.4 Место на диске и WAL

Во время миграции одновременно существуют blob, staging rows и WAL. Перед
стартом нужна консервативная оценка свободного места. Нехватка места оставляет
legacy backend активным. Нельзя очищать исходный blob до durable commit и
проверки rows.

### 6.4 Место на диске, WAL и downgrade

Во время миграции одновременно существуют blob, staging rows и WAL. Перед
стартом и каждым продолжением проверяется свободное место; нехватка места
оставляет legacy backend активным. Исходный blob очищается только после
durable commit и проверки rows.

Реализованная оценка: `свободно ≥ 64 МиБ + размер blob + 2 × неподтверждённый
остаток`. Подтверждённые по содержимому staged-строки при продолжении
засчитываются, поэтому пауза не требует места заново.

Downgrade: frozen blob не сохраняется — он воскресил бы удалённые сообщения на
старых клиентах и продолжал бы тянуть весь payload через чтение сессии.
Клиенты, знающие схему v145, читают rows; перед откатом на более старую версию
нужен backup.

### 6.5 Как реализована миграция (срез C, 2026-11-24)

- **Копирование.** Порции до 32 строк / 2 MiB JSON в неактивное поколение 1.
  При ручном переносе строка больше лимита копируется отдельной порцией.
  Читатели staging не видят, источник остаётся каноническим.
- **Пауза и продолжение.** Подтверждённый префикс сверяется с текущим
  источником по содержимому каждой строки; несовпадающий суффикс заменяется,
  активный blob не трогается. Работает после переоткрытия БД.
- **Отмена.** Незавершённая копия удаляется явно; источник остаётся.
- **Переключение.** Одна транзакция: повторная проверка revision источника,
  идентификаторов проверенных строк и лишних staged-строк → вставка
  state-строки → SQL-проверка целостности тем же контрактом, что у
  repair/support читателей → побайтовый CAS, очищающий blob. Любое
  расхождение откатывает публикацию целиком.
- **Гонки.** Изменение legacy blob стирает staging; staged-строки неизменяемы;
  отправка, начатая до переключения, повторно проверяет backend и не пишет
  сообщение обратно в blob; удаление сессии забирает активное и staged
  поколения.
- **Сторонние читатели.** Session Repair и снимок размера учитывают только
  активное поколение.
- **Непубликуемые источники.** Timestamp, не являющийся JSON integer/null
  (например `1700000000000.0`), блокируется до копирования: SQL-читатели
  отвергли бы такую историю после переключения.

Покрытие: `test/chat_message_migration_test.dart` (11 — пауза/продолжение,
переоткрытие БД, нехватка места через `max_page_count`, некорректный источник,
редактирование между порциями, откат публикации, v145→v146),
`test/chat_message_staging_lifecycle_race_test.dart` (7),
`test/db/session_repair/inactive_message_staging_test.dart`.
Прогон обоих наборов вместе с row-storage и session_repair тестами: 80 passed;
DB migration suite: 97 passed.

## 7. Потребители, которые надо перевести

По текущему коду прямые или косвенные зависимости включают:

- `ChatRepo` и все append/mutate/delete/generation commit paths;
- session metadata/history list projections, использующие JSON-функции;
- session branching, clone, rewrite и repair operations;
- prompt/history assembly и context budget preflight;
- tracker snapshots, canon rollback, lorebook manifests и acceptance events;
- chat embeddings и Memory/Links source readers;
- cloud sync adapters;
- backup exporter и Flutter/JS/ST/TavernAI importers;
- native history index/invalidation triggers;
- database health/JSON shape checks и restore engine;
- support navigation/report/text readers;
- card evolution и другие сервисы, которые сейчас напрямую декодируют
  `messages_json`.

До переключения первой production-сессии grep по `messages_json` и прямым SQL
`chat_sessions` должен быть классифицирован: legacy-only migration, abstraction
consumer либо намеренный metadata reader. Просто заменить `ChatRepo` недостаточно.

## 8. Поставки

### Срез A — схема и read abstraction

**Статус:** реализован, `b410661b` (схема v145).

- Добавить таблицу/state и migration без переноса payload.
- Ввести единый reader с legacy/rows backend.
- Добавить per-message codec/projection validation.
- Перевести metadata projection с JSON-функций на backend-neutral контракт.
- Добавить parity-тесты; production sessions всё ещё legacy.

**Выход:** обе формы дают идентичный упорядоченный `List<ChatMessage>`, schema
upgrade быстрый и не зависит от размера истории. **Sync-проверка:** export/hash
legacy и row-backed сессии совпадает по протоколу; pull каждой формы в пустую
копию восстанавливает тот же список и anchors.

### Срез B — row writes для новых сессий

**Статус:** реализован, `b410661b`; читатели и писатели истории переведены
на `ChatMessageStorageRepo` в том же коммите.

- Новые сессии пишутся только в rows.
- Реализовать атомарные append/edit/delete/swipe/generation commit paths.
- Перевести branch/import/export/backup и критические direct consumers.
- Перенести native history invalidation на session revision/row mutations.

**Выход:** полный пользовательский chat flow работает без `messages_json` у
новой сессии; mutation одного сообщения не декодирует и не пишет остальные.
**Sync-проверка:** push/pull новой row-backed сессии, повторный merge без drift,
Delete/Clear tombstone и повторный sync без восстановления удалённых сообщений.

### Срез C — lazy migration legacy-сессий

**Статус:** механизм миграции (`a0aa475a`) проверен на копиях через production
native executor на Windows и в Android x86_64 rehearsal. Автомиграция включена
по умолчанию и привязана к показу конкретной сессии.

- Staging generation, resumable batches, CAS switch, cleanup.
- Без меню и таймера на списке диалогов. После первого кадра legacy-чата
  показывается блокирующая полоса прогресса и счётчик строк; действия чата,
  клавиатурный ввод и навигация блокируются до публикации. При нехватке места
  или другой ошибке исходная история сохраняется, показывается уведомление об
  остановке и явный выход «Продолжить со старой историей». Одновременно
  выполняется не больше одного переноса на БД.
- Disk-space, crash-resume и race coverage.
- Автомиграцию можно отключить для сборки через
  `--dart-define=ASTORIA_CHAT_AUTOMIGRATION=false`; это не отменяет уже
  опубликованные переносы. Переносятся legacy-истории до 96 MiB и сообщения
  до 2 MiB. Место проверяется до чтения blob и после сверки staging.
- При смене/закрытии чата или уходе в фон перенос останавливается на безопасной
  границе. Уже начатый SQL-запрос или декодирование не прерываются. До атомарной
  публикации источником остаётся legacy; при повторном открытии проверенный
  префикс staging используется повторно. Репетиции — только на копиях.
- Видимость запуска привязана к выбранной загруженной сессии, не к
  `ModalRoute`/`TickerMode` внутри вложенной навигации. Если ревизия меняется
  между захватом источника и чтением blob, перенос повторно захватывает источник
  один раз вместо тихого завершения без staging.

**Выход:** копия реальной 89-МБ сессии мигрируется, повторно открывается и
проходит Delete → Regenerate без semantic drift. **Sync-проверка:** push migrated
row-backed payload, pull/merge в отдельную БД, сравнение сообщений и
tracker/canon/provenance; проверить, что прежний cloud hash/page set не оставляет
восстанавливаемый устаревший transcript. Отдельно подтвердить политику `.pages`
GC; сама миграция не должна удалять cloud pages.

### Срез D — bounded reads

- В репозитории готовы страницы от хвоста, точечное чтение по ID и чтение
  следующих соседей. Все три читают одно активное поколение под проверкой
  ревизии и возвращают признак устаревших данных даже при правке без изменения
  числа сообщений. Путь отправки и Raw Recall пока не переведены на эти методы.
- Prompt assembler читает назад до token budget и отдельно получает нужные
  summaries/memory/anchors.
- Raw Recall остаётся поиском по всей доступной истории, не только prompt tail:
  сначала ранжируются embedding candidates всей сессии, затем исходные сообщения
  читаются по точным ID (и по необходимости соседним continuity-репликам).
  Текущая реализация всё ещё получает полный `session.messages`, но передаёт
  в воркер проверки только сообщения, упомянутые в индексе, с их исходными
  позициями. D должен убрать полную материализацию source history, сохранив
  hash/source validation, visible-window
  exclusion, participant continuity и revision fences.
  Для обычной отправки из row-backed чата есть экспериментальный путь
  `ASTORIA_INDEXED_RECALL_DB_READS=true`: источники индекса читаются из SQLite
  по ID под ревизией зафиксированной отправки после семантического и
  лексического отбора по всему индексу. Сосед для continuity ищется по позиции
  только после проверки источника. Смена ревизии отменяет выдачу Recall.
  Порядок близких результатов может отличаться от старого пути: бонус
  за свежесть нормализуется по подтверждённым кандидатам, прошедшим отбор.
  Запрос Recall, временные метки и обычный промпт всё ещё используют снимок
  полной истории; ускорение не заявляется.
- Курсор обычного промпта повторяет токенный отсев sliding-режима и проверяет
  ревизию на каждой странице. Он ещё не подключён к отправке: сборка промпта
  и запись пользовательской реплики пока зависят от полной истории.
- Обычное окно prompt и Raw Recall — независимые read paths. Token budget окна не
  должен ограничивать исторический поиск; resolver продолжает применять свой
  отдельный top-K/token budget к уже найденным evidence chunks.
- При необходимости WebView/ChatState переходят на paged history, сохраняя
  корректность поиска, selection, delete и scroll anchors.
- Только после этого оценить удаление полного-list API из обычного chat flow.

**Выход:** preparation и пиковая память не обязаны масштабироваться со всем
89-МБ payload, когда модель использует только ограниченное окно.
**Sync-проверка:** bounded UI/prompt/Raw Recall не меняют sync contract; проверить
push → pull → prompt candidate/source parity для legacy и row-backed history,
включая удалённый кандидат, новый manifest и сохранение только достижимых
pages до безопасного GC.

### Срез E — завершение перехода

- Миграция всех поддерживаемых legacy shapes доказана.
- Определена downgrade policy.
- Удалены obsolete blob writers и совместимые только с ними triggers.
- Legacy column удалять лишь отдельной table-rebuild миграцией, если выигрыш
  оправдывает риск; оставить неиспользуемую колонку допустимо.
- **Sync-проверка:** обновление старого cloud payload и mixed-version
  upload/download; проверить tombstones для явных удалений и отдельный GC
  неиспользуемых page/blob объектов по подтверждённой reachability, не ручную
  очистку каталога.

## 9. Проверки и конечный evidence budget

### Семантическая эквивалентность

- Round-trip всех полей `ChatMessage`, включая пустые/повторные IDs, swipes,
  agent swipes, continuation, reasoning, attachments, lorebook/memory metadata
  и Studio outputs.
- Сохранение порядка после append, middle delete, bulk delete, branch и import.
- Один и тот же prompt/history input до и после миграции при одинаковом token
  budget.
- Точные tracker/canon/manifest identities и rollback bases.

### Атомарность и races

- Generation commit против delete/edit/swipe/session switch.
- Migration против draft save, send, regenerate, branch и session deletion.
- Падение/отмена/disk-full после каждого migration batch и до/после switch.
- Stale staging rows никогда не читаются как активные.
- Повторный запуск миграции идемпотентен.

### Интеграции

- Backup → restore и export → import для legacy и row-backed сессий.
- Cloud sync payload parity либо версионированное обновление протокола.
- Native history invalidation и source-currentness fences.
- Database health/repair на mixed-storage базе.

### Производительность

На одной и той же приватной копии 1029-message / 89-МБ базы, без сети:

- измерить open, append, edit, swipe, delete, Regenerate preparation и prompt
  assembly до/после;
- подтвердить по instrumentation, что single-message mutation не декодирует и
  не сериализует полный legacy payload;
- измерить main-isolate heartbeat, SQLite/WAL bytes, peak RSS и размер базы;
- отдельно измерить row storage до и после bounded prompt reads, не смешивая
  два эффекта.

**Репетиция среза C (2026-11-24).** `test/chat_message_migration_rehearsal_test.dart`
на двух копиях реальной базы (1029 сообщений, 89 МБ): миграция → переоткрытие
→ Delete → коммит ответа → коммит свайпа → Delete. Расхождений нет: сообщения
(модель и повторное чтение), tracker, canon, ledger, lorebook, memory и
таблицы персонажа совпадают на каждом шаге, revision растёт на 1 за операцию в
обоих backend. Замеры одного прогона, debug-сборка теста, настольная ОС, мс:

| операция | legacy | rows |
|---|---|---|
| миграция | — | 3849 (77 порций) |
| загрузка сессии | 692 | 576 |
| Delete | 5440 | 2253 |
| коммит ответа (append) | 6171 | 1909 |
| коммит свайпа | 1925 | 1269 |
| повторный Delete | 6687 | 2298 |

Между прогонами разброс большой (коммит ответа 1,8–6,3 с), поэтому это
ориентир, а не latency claim. Не проверено: вызов провайдера, production
native executor, устройство. Снимок всех таблиц между операциями занимает в
харнессе 35–48 с и учитывается отдельно: ранний вывод «коммит свайпа ~40 с»
был артефактом замера.

Debug emulator timing годится для сравнительного воспроизведения, но итоговые
latency/memory claims требуют profile/release проверки хотя бы на одном
физическом Android-устройстве.

### Условия остановки проверки

Поставка считается готовой, когда её собственный выходной критерий выполнен,
сфокусированные DB/race/backup тесты проходят и соответствующий реальный flow
проверен. Не требуется ждать paged UI, чтобы принять row-backed mutation path;
нельзя, однако, называть storage migration решением полной prompt latency до
среза D.

## 10. Риски и решения до реализации

1. **Downgrade:** решено для текущего этапа — blob очищается при публикации,
   откат ниже v145 требует backup (раздел 6.4).
2. **Canonical JSON hash:** реализовано без хеша всего массива — построчная
   сверка содержимого с источником плюс проверка количества и идентификаторов
   проверенных строк перед публикацией.
3. **Migration trigger:** автоматическая попытка при открытии подходящей
   конкретной legacy-сессии плюс явное обслуживание одной сессии из истории;
   массовой фоновой миграции нет (раздел 6.3). Факт запуска не равен факту
   успешной публикации backend.
4. **UI pagination:** сохранить поиск, scroll anchors, multi-select и bulk
   delete без скрытой полной загрузки.
5. **Cloud protocol:** собирать старый массив на границе или версионировать
   message-level sync. На первом этапе предпочтительнее сохранить протокол.
6. **Крупное одиночное сообщение:** установить наблюдаемый порог, после которого
   отдельно проектировать swipe/output rows; не усложнять v1 заранее.
7. **Revision ownership:** определить единственный источник revision bump, чтобы
   draft/session-metadata writes не инвалидировали generation без причины, а
   message mutations всегда инвалидировали stale commits.

## 11. Текущий следующий шаг

Срез C закончен, включая ограниченную автомиграцию; A–C не переоткрывать
без причины. Порядок работ:

1. **Agentic Ops: все вкладки с тяжёлыми чтениями** (см. §5 плана
   [Database Growth and Read Performance](DATABASE_GROWTH_AND_READ_PERFORMANCE.md)).
   Первые 10 снимков, затем страницы по запросу со счётчиком оставшихся.
   Для legacy один раз на ревизию готовится карта ID → позиции без повторного
   разбора чата на каждой странице. Rows используют метаданные активного
   поколения. Неоднозначный или отсутствующий якорь не получает точный диапазон
   ни в одном backend; baseline с пустым ID остаётся отдельно. Смена ревизии
   инвалидирует курсор. Реализовано для Snapshots: первая страница из 10,
   следующие по 20; счётчик показывает более старые снимки за текущим курсором.
   Новые снимки в начале списка пока видны после обновления вкладки. Отдельно
   остаются живое обновление списка и замер на большой копии.
   **Reconciler:** первые 10 коммитов и 10 попыток, затем догрузка; подробности
   по ID. На открытии проверяется вся цепочка коммитов порциями, но не читается
   история чата; сверка с историей и поиск точного Ledger-якоря — по запросу.
   **Collector:** первые 10 запусков и 10 наблюдений, затем догрузка;
   диагностика по ID, а проверка доступных пакетов запускается отдельно.
   Блокирующий сбой виден даже вне открытой страницы.
   **Card Rewriter:** предложения и прерванные цепочки читаются страницами;
   содержимое цепочки или сырой ответ читаются при раскрытии. Диагностика
   этапов ограничена схемой тремя записями; lorebook отображает только счётчик.
   Проверки на большой копии и на устройстве ещё не проводились.
2. **Проверка перед автомиграцией.** Прогон 2026-11-24 на двух копиях v145
   (1029 сообщений, ~89 МБ) через `AppDatabase.fixedNativeFile` на Windows
   прошёл: 77 порций / 6,22 с, переоткрытие → Delete → Regenerate (ответ и
   свайп) → Delete без расхождений с legacy по истории, tracker и canon.
   Это проверка записи ответа, не вызова провайдера. На Android x86_64
   контрольный legacy-прогон упал при привязке переписываемого JSON в SQLite
   во время второго Delete. Отдельный прогон миграции истёк по тайм-ауту без
   результата; эмулятор после прогона был недоступен. Не считать это ни
   успешным переносом, ни подтверждённым сбоем миграции. Повторный поэтапный
   прогон на Android x86_64 подтвердил публикацию (77 порций / 9,6 с) и совпадение
   хеша всех 1029 сообщений после переоткрытия. Повтор с отдельным процессом
   для операций тоже прошёл: перенос 9,7 с / 77 порций; Delete 6,1 с, запись
   ответа 4,3 с, запись свайпа 3,0 с, повторный Delete 7,2 с. На каждом шаге
   перечитанная история совпала с результатом операции; после двух удалений
   совпали хеши tracker rows, tracker snapshots и canon checkpoints. Это
   x86_64 debug-эмулятор и тестовый запуск без вызова провайдера, не проверка
   ARM64 или пользовательского UI. Сравнение с legacy-контролем прошло на
    Windows, не на Android. Для проверки автоматического пути на копиях тот
    же тест поддерживает `ASTORIA_CHAT_MIGRATION_REHEARSAL_AUTO=1` и передаёт
    точный ID открываемой сессии. Предыдущий прогон автоматического переноса
    на Windows через `AppDatabase.fixedNativeFile` прошёл:
    1029 сообщений / ~89 МБ за 6,93 с, без расхождений с legacy-контролем
    после переоткрытия, Delete, записи ответа и свайпа, повторного Delete.
    Автозапуск в установленной Android-сборке не проверялся; вызова провайдера
    в прогоне нет.
    После перехода на запуск при открытии чата прошли 32 целевых теста:
    показ выбранного чата до переноса, остановка при смене сессии/уходе в фон,
    продолжение staging, нехватка места и гонки записи с публикацией.
3. **Общая DB архитектура и срез D.** Следовать
   [`UNIFIED_DATABASE_ACCESS_REFACTOR.md`](UNIFIED_DATABASE_ACCESS_REFACTOR.md):
   bounded repository reads, короткие DB-only write transactions и отдельная
   Raw Recall выборка по всему историческому embedding index с точным fetch
   найденных source rows. До paged `ChatState`/WebView построчное хранение не
   ускоряет полное открытие 89-МБ чата.
4. **Memory Book и остальные агрегаты** — отдельные последующие поставки только
   после baseline из общего плана. Не включать их в D и не переписывать
   транзакционные/provenance инварианты чата ради общего рефактора.

Срез E не начинать: удаление blob writers и legacy-колонки имеет смысл только
после того, как миграция доказана на всех поддерживаемых legacy shapes.
