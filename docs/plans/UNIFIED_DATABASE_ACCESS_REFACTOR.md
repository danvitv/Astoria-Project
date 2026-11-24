# Единый рефактор доступа к БД

**Статус:** архитектурный план; реализация по измеренным срезам, не одной
миграцией. Это общий план для `CHAT_MESSAGE_ROW_STORAGE.md` и
`DATABASE_GROWTH_AND_READ_PERFORMANCE.md`.
**Цель:** убрать системные паузы от неограниченной материализации и длинных
SQLite-транзакций, сохранив атомарность, provenance, backup/restore и sync.
**Не цель:** заменить SQLite, разнести домены по файлам или нормализовать каждый
JSON ради нормализации.

## 1. Проблема и рабочая гипотеза

SQLite сериализует записи. Большая транзакция сама по себе не означает
повреждение БД, но пока она держит write lock, конкурирующие записи ждут; если
внутри неё ещё декодируются мегабайтные JSON, пересчитываются хеши или выполняется
много последовательных запросов, задержка ощущается как «система легла».
Отдельные источники затрат надо измерять раздельно: чтение/запись SQLite,
JSON encode/decode, передача между isolate, reactive invalidation, Dart rebuild,
WebView и WAL/checkpoint.

Уже известные агрегаты:

- `chat_sessions.messages_json`: вся история одной сессии; один delete может
  менять только одно сообщение, но legacy backend переписывает всю историю.
- `memory_book_rows.entries_json` и `pending_drafts_json`: весь список записей
  и черновиков одной сессии; обычное изменение одного draft/entry может
  сериализовать весь соответствующий список. У Memory Book уже есть отдельные
  derived tables (catalog, entities, salience, embeddings), но source of truth
  всё ещё агрегат.
- `lorebooks.entries_json`: весь список записей книги; независимая таблица на
  entry позволит точечно редактировать/искать без перезаписи всей книги.
- `tracker_snapshots.trackers_json`, manifest/evidence, reconciliation effects,
  rewrite snapshots и request captures — JSON-поля внутри уже отдельных
  audit/provenance rows. Их нельзя автоматически дробить: сначала измерить
  максимальный размер и реальный read/write path.

Рост файла БД не доказывает, что виноваты транзакции. Размер main DB, WAL,
freelist, индексы, временные staging-копии и производные данные учитываются
отдельно на копии.

## 2. Общий принцип проектирования

Физическая форма следует рабочей нагрузке и границам атомарности:

```text
UI / prompt / Agent Ops
        │ намеренный запрос, лимит/курсор, поля-проекция
        ▼
Provider → domain service → repo/query API
                              ├─ bounded read: projection / range / page / IDs
                              └─ command: короткая транзакция + CAS/revision
        ▼
SQLite source-of-truth rows ── derived indexes / FTS / embeddings
        │                            │ rebuildable, versioned, invalidatable
        └── backup / sync adapters ──┘ (явная граница сериализации)
```

Каждый repository API должен явно задавать объём и семантику: `getById`,
`loadRange`, `loadPage(cursor)`, `getProjection`, `getForPrompt(budget)`,
`append`, `mutateOne`, `replaceAggregate`, `streamForExport`. Общий `getAll()`
оставлять только для явных export/backup/repair/full-rebuild путей. Не возвращать
весь большой owner object там, где вызывающему нужны настройки, счётчик, один
элемент или несколько ID.

Нормализация применяется к независимо изменяемым/странично читаемым сущностям.
Компактные настройки и действительно атомарные маленькие документы остаются
JSON. JSON каждого отдельного entry/message/evidence payload может оставаться
непрозрачным и версионированным; цель — ограничить чтение/запись одной сущностью,
а не разложить каждое её поле в колонку.

## 3. Транзакционный контракт — единый для всех доменов

```text
PREPARE (вне write transaction): сеть/LLM, тяжёлый JSON parse, кодирование,
  векторные вычисления, предварительная валидация и вычисление candidate hash
BEGIN Drift transaction:
  1. проверить owner, revision/source-currentness и operation lease;
  2. выполнить только ограниченный набор DB reads/writes по нужным ID;
  3. атомарно записать source rows + обязательные provenance/rollback rows;
  4. обновить revision/derived invalidation в той же транзакции;
COMMIT
PUBLISH: после commit опубликовать durable return; rebuildable индексы/jobs —
  идемпотентно по durable outbox/job или явно восстановимому сигналу.
```

Это целевая форма, не разрешение выносить проверку целостности за CAS. Всё, что
необходимо для корректности одной пользовательской операции (сообщение + tracker
snapshot/canon/effects/acceptance), остаётся атомарным. Не держать DB write lock
во время network/provider call, длительной сериализации больших коллекций,
isolate work, ожидания UI или повторных полных чтений. На границе транзакции
перепроверять captured revision/hash/ownership; при несовпадении — конфликт,
перечитать и безопасно повторить либо показать recoverable error.

Для длинных bulk/import/rebuild операций: ограниченные batches, checkpoint,
прогресс и возобновление. Между batch атомарность всей коллекции не обещать;
сделать состояние операции явным (`pending/running/complete/failed`), batch
идемпотентным, а публикацию результата — версионированной. Для обычной короткой
пользовательской операции batching не должен разрывать её обязательную атомарность.

## 4. Целевые схемы по доменам

Схемы ниже концептуальные: фактические имена/nullable/default/foreign keys,
индексы, legacy codec и migration уточняются на соответствующем срезе.

### 4.1 Chat + Raw Recall + UI (активная линия A–E)

```text
chat_sessions (identity, settings/draft, storage state; не полный transcript)
  ├─ chat_message_storage_rows(session_id, active_generation, revision, count)
  └─ chat_message_rows(session_id, generation, position_key, message_id,
                       role, timestamp, message_json)
       INDEX(session_id, generation, position_key)
       INDEX(session_id, generation, message_id)

prompt:
  tail range ───────────────────► обычное token-budget окно
  весь session embedding index ─► ranked candidate IDs ─► fetch exact rows
                                   (+ continuity neighbours) ─► Raw Recall
```

Сохранять identity `(messageId, swipeId, agentSwipeId)` и positional fallback
для legacy пустых/дублирующихся ID. Prompt window и Raw Recall — два независимых
потребителя: окно ограничено budget и идёт с конца; Raw Recall ищет семантически
по всему доступному прошлому и только потом читает source rows найденных
кандидатов. Текущий код загружает все embedding rows сессии, а точную source
проверку делает через полный `session.messages`; D должен устранить именно эту
полную материализацию, не урезая поиск концом чата. Нужны revision-fenced
candidate validation, multi-get source IDs, соседние реплики для continuity,
visible-window exclusion и fallback для ещё legacy-сессий.

### 4.2 Memory Book (отдельный source-of-truth refactor)

Текущее состояние: один `memory_book_rows` row на сессию содержит settings,
`entriesJson` и `pendingDraftsJson`. Одновременно один entry/draft меняется
независимо, поэтому агрегат создаёт лишнее decode/encode, полную замену и риск
lost update при параллельных генерации draft, approval и настройках.

Целевая логическая схема:

```text
memory_book_state(
  session_id PK, settings_json, last_processed_message_count,
  revision, updated_at)

memory_entries(
  entry_id PK, session_id, order_key, status, source, source_hash,
  active_revision_id, payload_json, revision, created_at, updated_at)
  INDEX(session_id, status, order_key)
  INDEX(session_id, source, updated_at)

memory_drafts(
  draft_id PK, session_id, status, source, payload_json,
  source_manifest_json, revision, created_at, updated_at)
  INDEX(session_id, status, updated_at)

memory_entry_revisions(
  revision_id PK, entry_id, version, payload_json, author, reason,
  created_at, reviewer, reviewed_at)
  UNIQUE(entry_id, version)

derived: memory_catalog_rows / memory_entity_rows / memory_salience_rows /
         embeddings / memory event registry — rebuild/invalidate by entry ID
```

Поля, нужные для выборок/конфликтов/индексов, вынести в typed columns; полный
codec отдельной сущности оставить в `payload_json` на первом проходе. Revision
history уже вложена в `MemoryEntry.revisions`; её перенос в отдельные immutable
rows устраняет переписывание всей revision list при одном edit и даёт точечную
загрузку, но требования UI/backup и legacy revisions проверить до решения.
Manifest/source anchors — durable safety evidence, не disposable catalog.

Команды: patch settings не читает entries; добавить/изменить/удалить entry
затрагивает одну строку и в той же транзакции нужные revision/event/invalidation
rows; обновление draft затрагивает только конкретный `draft_id` с revision/lease
CAS; approval транзакционно проверяет source manifest/currentness, фиксирует
entry + immutable revision + acceptance/event registry и создаёт durable работу
для derived embeddings/catalog. Генерация/LLM проходит вне транзакции; результат
публикуется только если draft revision и ownership всё ещё совпадают. Не терять
соседний draft при параллельном завершении.

Совместимость: legacy reader читает aggregate до первой миграции; новая схема
создаёт per-entry/per-draft rows в staging поколении/поэтапно; проверяет точные
codec payloads, IDs, order, source manifests, revision chain/count/hash; один
CAS переключает backend. Писать одновременно в два канонических backend нельзя.
Backup/cloud boundary пока собирает прежний MemoryBook JSON shape; import
идемпотентно публикует новую схему. Rollback требует сохранённого backup, а не
устаревшего frozen copy, если оно может воскресить удалённые данные.

### 4.3 Lorebooks и прочие агрегаты

`lorebooks.entries_json` — следующий явный кандидат на entry rows, если замеры
подтвердят частые точечные правки/поиск/большие книги. Возможная схема:

```text
lorebooks(lorebook_id, metadata/settings, revision)
lorebook_entries(lorebook_id, entry_id, order_key, enabled, keys/projections,
                 payload_json, revision, updated_at)
  INDEX(lorebook_id, order_key)
  INDEX(lorebook_id, enabled)
```

Сохранять activation bindings, entry IDs/order, backup/import shape, embedding
invalidation и session overlays. Не начинать эту миграцию до измерения размера и
write paths.

`characters` — большой card aggregate, но save/import/variant/revision semantics
сильно связаны: оставить цельным source payload, пока профиль не покажет
частичные writes/чтения. `tracker_snapshots`, Ledger effects, lorebook manifests,
rewrite provenance и support mutation journal — audit/rollback artifacts;
оставлять как отдельные bounded immutable records, не дробить только из-за JSON.
Проверять max payload, селективность выборок и удержание транзакции; если один
record действительно огромный, выносить только payload в дочернюю запись с
неизменной атомарной ссылкой/hash и тем же retention/backup контрактом.
Agent Ops list rows — summary/projection; heavy request/response body читать по
ID при раскрытии (часть уже устроена так, остальное измерять).

## 5. Единая матрица решений

Для каждой таблицы/потока один инвентаризационный record:

| Измерение | Вопрос |
|---|---|
| Владение | Канонические user data, audit/provenance, derived/rebuildable, cache или temp? |
| Payload | p50/p95/max bytes, JSON decode/encode time, число элементов? |
| Операции | Какие реальные сценарии читают/меняют; один элемент или весь aggregate? |
| Атомарность | Какие сущности обязаны commit/rollback вместе? |
| Чтение | ID, projection, tail range, keyset page, full export или scan? |
| Запись | Узкая колонка, одна entity, batch, append-only event, aggregate replace? |
| Подписки | Какие Drift watches инвалидируются и что после этого перечитывается? |
| Производные | Как версионировать/invalidate/rebuild без потери source truth? |
| Границы | Backup, restore, cloud sync, branch, delete/clear, downgrade, repair? |
| Evidence | До/после latency, transaction ms, rows/bytes, isolate/RSS, WAL/files? |

Приоритет выбирается по произведению ущерба (latency/lock/RSS/рост) и частоты,
с учётом риска потери данных. Не делать большой «общий rewrite» до этой матрицы:
единый фронт — общие API/инварианты/инструментация и миграционная политика;
физические изменения идут отдельными доменными поставками с работающим end-to-end
срезом.

## 6. План поставок

0. **Базовые измерения/инвентаризация.** На согласованной disposable копии:
   main/WAL/SHM, `page_count/freelist`, per-table bytes/count/max row; slow
   operation trace: query, JSON, isolate, transaction wall/lock, reactive,
   frame/RSS. Никакой VACUUM, очистки или правки live DB.
1. **Единый DB access contract/instrumentation.** Репозиторные bounded API,
   operation labels, timing/row/byte counters; транзакционные правила,
   cancellation/ownership/CAS и bulk progress. Не вводить общий ORM-wrapper или
   глобальный cache.
2. **Довести chat C и bounded chat D.** C отвечает за безопасное row storage;
   D отделяет chat tail/UI pages от global Raw Recall retrieval, Agent Ops
   anchor lookups и backup/export streaming. Замерять каждую границу отдельно.
3. **Memory Book source normalization.** Сначала representative baseline и
   contracts/tests; затем state/entry/draft/revision rows + resumable migration,
   backup/sync adapters, mutation APIs и complete lifecycle/branch/rollback.
4. **Остальные подтверждённые горячие агрегаты.** Отдельные решения для lorebook
   entries, тяжёлых Agent Ops payloads и любых иных кандидатов только после
   таблицы evidence. Не трогать компактные/immutable JSON по умолчанию.
5. **Удаление legacy paths.** Только после всех поддерживаемых legacy shapes,
   backup/restore/sync/downgrade, mixed-version policy и реальных device checks.

Срезы могут идти поэтапно и частично параллельно только при непересекающихся
владельцах; schema/DB write ownership не дублируется. Существующие принятые
функции не перезапускать ради нового umbrella plan.

## 7. Приёмка и остановка

Для каждой поставки есть конкретный flow, исходный и новый backend, parity
oracle, race/failure cases, migration interruption/resume и один повторяемый
до/после сценарий на одной копии. Измерять p50/p95, transaction duration,
read/write bytes, decode/encode count, isolate payload, peak RSS, WAL/DB size.
Показывать host/test и physical-device/profile отдельно. Называть успехом только
свой критерий; не требовать полного DB рефактора, чтобы принять независимую
безопасную поставку. Если после двух целевых исправлений упираемся в один
test-infrastructure blocker — остановить этот цикл и зафиксировать blocker.

Обязательные инварианты: нет network/LLM внутри DB transaction; нет
lost-update при конкурирующих draft/chat writes; source/provenance и rollback
commit атомарны; отменённый/stale owner не публикует результат; derived data
восстановимы; ordinary screen/query не читает всё «на всякий случай»; backup,
sync, branch, delete/clear и recovery сохраняют прежнюю семантику.

## 8. Что не делать

- Не шардировать SQLite на несколько файлов без доказанной независимой lifecycle
  и принятого отказа от cross-file atomicity.
- Не переносить целиком каждую таблицу/JSON «на всякий случай».
- Не убирать write barriers, CAS, leases, provenance/evidence или rollback,
  чтобы уменьшить число транзакций.
- Не делать большой транзакцией импорт/rebuild только ради атомарности всего
  набора; сделать restartable operation и атомарную публикацию поколения.
- Не удалять пользовательские данные/аудит как «мусор» без retention policy.
- Не объявлять DB причиной UI stall, пока trace не отделил SQL от Dart/WebView.
