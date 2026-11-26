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

**Замер (26.11.2026), копия живой базы.** Нормализацию по этой схеме решили не
делать: выигрыша по размеру и времени нет.

- Размер: 148 сессий, 6,2 МБ всего (0,4% полезных данных базы, 1,58 ГБ), медиана
  5,9 КБ. Три сессии несут 2,9 МБ; в них 74–76% байт `entries_json` — вложенная
  история `revisions`, которая повторяет `content`, `sourceManifest`, `keys`.
- Время на самом большом журнале (66 записей, 1,7 МБ JSON, Windows, JIT-скрипт
  `dart run`, не Flutter-тест): чтение 6,4 мс, из них история 2,1 мс; запись
  (модели → JSON) 5,0 мс. Полный цикл изменения такой книги — около 25 мс.
- Чтение книги целиком на отправке (`memory_injection_service`) и запуске Ledger
  (`ledger_turn_runner`) стоит единицы миллисекунд и на телефоне, по оценке,
  десятки: измерения на телефоне нет.

Остаётся риск не по размеру: `MemoryBookRepo.put` пишет агрегат, прочитанный
выше по стеку, поэтому одновременные изменение записи, утверждение черновика и
настройки могут перезаписать друг друга. Это отдельный вопрос корректности;
нормализация нужна ему, только если конфликт воспроизводится. До этого не
начинать.

### 4.3 Ledger reconciliation effects — первый DB-growth implementation target

На read-only snapshot v145 таблица `ledger_reconciliation_effects` занимает
примерно 497 MB сериализованного payload в 701 строке; около 449 MB — полные
before/after knowledge snapshots. Каждая операция записывает состояние всех
knowledge facts, а не только изменения. Это O(R×F) по объёму хранения при R
reconciliation runs и F накопленных facts, и сильнее соответствует приросту за
ноябрь, чем один только transcript. 1,402 state occurrences содержат 1,024
уникальных exact states: content-addressed deduplication сэкономила бы лишь
около 135 MB на этой копии, поэтому это не полноценное решение роста.

Offline prototype на read-only snapshot сравнил каждое `before → after` и явный
bridge между несмежными состояниями: около 4.5 MB effect deltas + 26.2 MB
bridges вместо 492.3 MB полных state JSON (оценка экономии ~461.5 MB до
checkpoint/индексов/SQLite overhead). Это оценка сериализованного payload, не
физический shrink и не production benchmark. Она оправдывает прототип; финальный
storage layout принимается только после round-trip проверки и замера
reconstruction cost.

Первый implementation slice должен быть **versioned delta + bounded checkpoint**,
а не удаление старых эффектов:

```text
reconciliation_state_checkpoint(
  session_id, chain_ordinal, state_schema, canonical_state_json,
  state_hash, created_at)
  INDEX(session_id, chain_ordinal DESC)

reconciliation_state_transition(
  run_id PK, session_id, chain_ordinal, checkpoint_id NULL,
  before_state_hash, after_state_hash, exact_delta_json, effect_hash,
  created_at)
  INDEX(session_id, chain_ordinal)
```

Схема концептуальная: сначала доказать, что delta описывает каждое поле
`ledger` и `character_knowledge` без потери, включая изменения lifecycle,
supersedes, cleanup journals и invalidations. Нельзя предполагать, что следующий
run's `before` равен предыдущему `after`: снимок показал только 8 точных соседних
совпадений. При внешних изменениях нужен явный bridge delta от прошлого `after`
к текущему `before`, иначе реконструкция выдумает непрерывность. Каждые K
переходов и на reset/branch boundary сохранять checkpoint; K выбирается по
измеренным reconstruction latency и размеру checkpoint. Чтение эффекта
реконструирует от ближайшего checkpoint, применяет bridge и effect delta и
проверяет `before/after` hash; repair/restore может восстановить bounded chain.
Существующий immutable v1 effect остаётся читаемым и backup-compatible до
завершения versioned rollout; никаких destructive rewrite в текущей базе без
resumable copy migration и rollback plan.

**Текущий статус:** v147 при обновлении схемы создаёт только staging. Репозиторий
сохраняет прогресс по ordinal, сохраняет исторические пропуски эффектов и умеет
атомарно убрать дубли снимков после проверки точного восстановления. Backup
сохраняет прежний формат; repair и support читают логические эффекты. Облачный
формат описан отдельно в разделе синка.
На отдельной Windows-копии сессия из 105 запусков прошла публикацию и повторное
чтение с проверкой хешей: 173,2 → 12,8 МБ для снимков, checkpoints и дельт
(без служебных колонок и индексов; не размер файла SQLite). Подготовка — 17,5 с,
публикация — 8,1 с после перехода на один проход вместо 60,9 с в первом прогоне.
После отделения проверки от записи повторная репетиция на Windows-копии:
подготовка 18,3 с, проверка вне транзакции 8,2 с, атомарное переключение 203 мс.
Триггеры отменяют разрешение на переключение при изменении любого входа проверки.
Миграция при открытии подключена только для выбранного чата и с 25.11.2026
включена по умолчанию (`ASTORIA_LEDGER_AUTOMIGRATION=false` возвращает прежний
читатель без переноса); автоматического массового переноса при старте нет.
Пауза, возобновление и смена чата проверены локально. Новые локальные эффекты и
копии при ветвлении используют компактную запись с первого запуска или после
публикации миграции. При разрыве цепочки начинается новая контрольная точка;
исторические эффекты, пришедшие с синком, и ещё не перенесённые чаты могут
хранить полные снимки. Перед фиксацией компактная запись читается обычным
читателем и сравнивается с исходным эффектом. Синк и бэкап по-прежнему
используют логическое представление v1. Тест прямой записи проверяет совпадение
payload и отпечатка с полным хранением и повторное двустороннее слияние.

**Репетиция на всех сессиях (2026-11-25).** `test/ledger_rehearsal_test.dart`
(Windows, `ASTORIA_LEDGER_REHEARSAL_DB`) и `test/android_ledger_rehearsal.dart`
(эмулятор x86_64, profile) прогоняют производственный
`ChatOpenLedgerMigration.migrateOnOpen` по каждой сессии копии v145 (2,44 ГБ,
91 сессия со сверками, 821 запуск, 701 эффект, 120 эффектов отсутствуют), затем
переоткрывают базу и читают каждый эффект с проверкой хешей. Результаты:

| показатель | Windows, debug-тест | эмулятор, profile |
|---|---|---|
| перенесено / без эффектов | 68 / 23 | 68 / 23 |
| сессии без строки чата (не открываются) | 0 | 0 |
| снимки эффектов | 492,3 → 46,9 МБ | 492,3 → 46,9 МБ |
| в т.ч. дельты + контрольные точки | 30,8 + 16,1 МБ | 30,8 + 16,1 МБ |
| всё время переноса | 78 с | 222 с |
| крупнейшая сессия: всего / с диалогом | 25,7 / 17,2 с | 58,2 / 40,2 с |
| вторая: всего / с диалогом | 23,0 / 15,7 с | 50,4 / 35,5 с |
| медиана по сессии | 0,12 с | 0,76 с |
| пик RSS | 330 МБ | 431 МБ |
| файл базы после переноса | 2,44 ГБ (534 МБ в freelist) | 2,44 ГБ |

Хеши, аудитные поля и точные diff всех 701 эффектов совпали до и после, на
обеих платформах; 120 отсутствовавших эффектов не придуманы. Порядок обхода —
по идентификатору, а не по порядку открытия пользователем.

**Файл не сжимается сам.** Перенос только освобождает страницы; их займут новые
записи, прежде чем файл снова начнёт расти. Сжатая копия до и после переноса
почти одинакова (623,1 и 624,8 МБ), то есть текст старых снимков, вероятно,
остаётся в свободных страницах файла до их переиспользования или `VACUUM`.
Верно ли это, не проверялось.

**Автоматическое сжатие файла (2026-11-25).** После завершённой фазы Ledger при
открытии чата `DatabaseCompaction.afterMigration`
(`lib/core/db/repositories/database_compaction.dart`) читает freelist и решает,
запускать ли `VACUUM`:

- запуск, только если свободных страниц не меньше 256 МБ, иначе страницы
  остаются на будущее, чтобы не стоять после каждого небольшого переноса;
- не более одного запуска на процесс и соединение; следующая проверка — при
  следующем запуске приложения;
- свободного места на диске нужно не меньше двух размеров файла плюс 64 МБ:
  SQLite пишет копию базы и журнал, для базы 2,4 ГБ это около 4,9 ГБ;
- пауза и смена чата учитываются только до старта: `VACUUM` нельзя прервать и
  он блокирует все запросы к базе до конца, поэтому на это время показывается
  блокирующий диалог без кнопки; сама проверка порога диалог не показывает;
- сбой (в том числе нехватка места в процессе) атомарно откатывается, база
  остаётся прежней, попытка повторится при следующем запуске.

**На Android автоматическое сжатие выключено (с 25.11.2026).** На телефоне
(POCO, Android 15, сборка `f59e54f9`) перенос всех чатов завершился, а во время
сжатия процесс упал с `SIGABRT` внутри `libflutter.so` на UI-потоке. Начало
отчёта (сигнал, `Abort message`, имя потока) не получено, причина не установлена;
проверялось сжатие до этого только на Windows. `chatOpenCompactionEnabled`
(`lib/features/chat/services/chat_open_migration.dart`) выключает его на Android
по умолчанию; `--dart-define=ASTORIA_DB_COMPACTION=true` включает обратно для
диагностической сборки, `=false` выключает на любой платформе. Без сжатия файл
не уменьшается, но освобождённые страницы занимает новая запись, и данные от
этого не страдают. `VACUUM` атомарен: оборванный запуск откатывается при
следующем открытии базы. Включать обратно только после выяснения причины.

Репетиция `test/database_compaction_rehearsal_test.dart`
(`ASTORIA_COMPACTION_REHEARSAL_DB`, Windows, debug-тест) на перенесённой
копии: 2 444 242 944 → 1 908 215 808 байт за 35,7 с, freelist 534 МБ → 0,
`quick_check` = ok, `rowid` не изменились ни в одной из 78 таблиц без
`INTEGER PRIMARY KEY`. Повторное открытие сжатого файла и чтение всех 701
эффектов с проверкой хешей прошло (`evidence_equal` = true, 66,5 с с холодной
памятью состояний). По чтению кода (не прогоном): `VACUUM` увеличивает
`schema_version` (31 → 32, измерено), поэтому индекс манифеста синка при
следующей синхронизации переустановится один раз, как после любой миграции
схемы; индекс истории заново проверяет схему и продолжает работу.

**Цена чтения.** Сборка одного эффекта из дельт прокручивает до 16 переходов от
контрольной точки и стоит около 0,3 с на столе и 0,46 с на эмуляторе; проверка
хешей — 0,024 и 0,034 с. Чтение всех 701 эффектов подряд занимало 232 с и 349 с.
Поэтому добавлена память уже собранных состояний на соединение: около 32 МБ,
перед использованием текст снова хешируется и сравнивается с неизменяемым
переходом, ремонт с бюджетом байтов её не использует. Повторное чтение
всех 701 эффектов подряд на эмуляторе: 349 с → 120 с (0,46 → 0,14 с на эффект),
все результаты совпадают; тест с подмененным состоянием в памяти показывает,
что неверное состояние отбрасывается, а не возвращается. На Windows то же
чтение: 232 с → 56 с. Время прежнего
прямого чтения строки не измерялось; известно только, что одна проверка
хешей стоит 0,024–0,034 с, то есть массовое чтение (бэкап, экспорт синка,
ремонт) стало заметно дороже. Дальнейшая оптимизация не сделана.

**Не проверено:** физическое устройство ARM, release-сборка, живое облако и
смесь версий клиентов, задержка записи новых эффектов на устройстве, время и
пиковая память автоматического `VACUUM` на эмуляторе и телефоне (на эмуляторе
после размещения копии базы остаётся около 1 ГБ, чего мало для запуска),
повторная публикация и уборка страниц на живом Dropbox (только на фейках),
массовый перенос всех чатов на телефоне и эмуляторе (на копии реальной базы
на Windows — 81 с, см. выше), свертка текстов чатов до и после массового
переноса.

**Sync gate для этого среза:** versioned export schema сохраняет logical v1
meaning; проверить push, page-index/pages, pull в пустую БД, merge в БД с
локальными facts, повторный sync, branch/rollback, explicit session tombstone и
mixed old/new schema. При смене `.pages` наборов обычное обновление оставит старые
pages; GC проектируется отдельно и запускается только с reachability+grace
period. Сначала безопасный serializer/reader + differential parity tests, затем
resumable migration на disposable копии; никакой cloud GC в первой поставке.

### 4.4 Lorebooks и прочие агрегаты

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

#### Lorebook use manifests — общие снимки текста записей (v148)

Замер на копии живой базы 26.11.2026: `lorebook_use_manifests` 315.5 МБ +
`lorebook_use_manifest_entries` 315.4 МБ = 631 МБ (40% payload), при этом
уникальных тяжёлых частей записи всего 928 (6.4 МБ). Манифест и строка
evidence каждого поколения несут один и тот же текст записи.

Решение — не новая колонка и не другая строка на диске в-sync, а форма
хранения payload:

- `lorebook_entry_snapshots(snapshot_id PK = sha256 тяжёлого JSON, heavy_json)`;
  тяжёлые ключи — `entry`, `rawContent`, `renderedContent`.
- Компактный манифест — тот же canonical JSON, где тяжёлая часть заменена на
  `"snapshot": "<sha256>"`; компактный evidence — light-поля с той же ссылкой.
  Компактация разрешена, только если обратное развёртывание воспроизводит
  `manifest_hash` байт в байт.
- Наружу (`repo`, sync legacy + paged export, backup, repair image, Coverage,
  card evolution) выходят только логические строки; hash облака не меняется.
- Триггеры `<table>_no_update` теперь пропускают единственный переход
  logical → compact (все прочие колонки неизменны); повторная перезапись
  компактной строки запрещена. Снапшот удаляется триггером `AFTER DELETE` на
  entries, когда его больше никто не называет.
- Схема 148 создаётся при открытии базы, без диалога в чате. Существующие
  строки переписывает отдельный фоновый проход после открытия готового чата
  (одна транзакция на манифест, пауза 16 мс, вычисления в isolate). Он не
  требует автомиграций сообщений и Ledger и возобновляется после паузы.
  `ASTORIA_LOREBOOK_SNAPSHOTS` — сборочный флаг, по умолчанию `true`.
  `false` отключает проход и компактную запись, сохраняя чтение обеих форм.

Репетиция на копии (`test/lorebook_manifest_storage_rehearsal_test.dart`):
payload 630.8 → 49.2 МБ (−92%), компактировано 2724, оставлено 867 (все без
entries), ошибок 0, каждый манифест разворачивается в свой `manifest_hash`,
fingerprint 92 сессий и hash sync-индекса не изменились, `quick_check` = ok.
Проход 138 с на ПК (из них ~57 с намеренных пауз), максимальный интервал между
манифестами 453 мс. Файл не сжимается сразу: освобождено ~495 МБ страниц
(`freelist_count` 1782 → 127238), они переиспользуются; на Android auto-VACUUM
выключен. Время на телефоне не измерено.

Свежая репетиция с явным `ASTORIA_LOREBOOK_SNAPSHOTS=true`: schema 147 → 148,
630.9 → 49.3 МБ payload, 2724 манифеста упаковано, 931 оставлен, ошибок 0.
94 fingerprint и хеши sync-индекса совпали; повтор упаковал 0, `quick_check=ok`.
Проход 184 с на ПК. Файл не уменьшился: 125490 страниц (~490 МиБ) свободны
для повторного использования.

Ограничение: support dataset показывает компактные манифесты без текста
записей.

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
   frame/RSS. **Sync-проверка:** зафиксировать локальные manifest/payload/page
   counts и облачные counterparts для затронутых сущностей; сравнить upload,
   remote manifest и pull на копию. Никакой VACUUM, очистки или правки live DB.
1. **Единый DB access contract/instrumentation.** Репозиторные bounded API,
   operation labels, timing/row/byte counters; транзакционные правила,
   cancellation/ownership/CAS и bulk progress. **Sync-проверка:** убедиться, что
   instrumentation не меняет payload/hash; существующий entity round-trip и
   tombstone tests остаются зелёными. Не вводить общий ORM-wrapper или глобальный
   cache.
2. **Довести chat C и bounded chat D.** C отвечает за безопасное row storage;
   D отделяет chat tail/UI pages от global Raw Recall retrieval, Agent Ops
   anchor lookups и backup/export streaming. **Sync-проверка:** legacy и row
   session дают одинаковый cloud payload/hash; проверить push, pull в пустую
   копию, merge в уже заполненную, delete/clear tombstones и delete/restore
   round-trip; проверить, что Raw Recall восстановит source IDs и текст после
   pull. Замерять каждую границу отдельно. Показ чата до полной загрузки
   решено не делать: он меняет только индикатор загрузки, а не чтение из базы
   и память (2026-11-25, см. «Решили не делать» в описании среза D в
   [`CHAT_MESSAGE_ROW_STORAGE.md`](CHAT_MESSAGE_ROW_STORAGE.md)).
3. **Ledger reconciliation state compaction.** Сначала versioned delta/checkpoint
   codec и точные reconstruction/parity tests; затем resumable local migration
   и обновлённый sync/backup contract. **Sync gate:** push/pull/merge, hash parity,
   rollback/branch, mixed schema, explicit tombstones; никакого GC старых cloud
   pages до отдельной проверки reachability.
4. **Memory Book source normalization.** Сначала representative baseline и
   contracts/tests; затем state/entry/draft/revision rows + resumable migration,
   backup/sync adapters, mutation APIs и complete lifecycle/branch/rollback.
   **Sync-проверка:** aggregate legacy и normalized local state сериализуются в
   один совместимый/versioned cloud contract; проверить upload → remote
   manifest/pages → pull/merge → approval/edit/delete/branch, tombstones и
   повторный sync без resurrection дубликатов.
5. **Остальные подтверждённые горячие агрегаты.** Отдельные решения для lorebook
   entries, тяжёлых Agent Ops payloads и любых иных кандидатов только после
   таблицы evidence. **Sync-проверка обязательна отдельно для каждого выбранного
   домена:** payload parity, pull/merge в disposable DB, точечное удаление и
   tombstone/cleanup. Не трогать компактные/immutable JSON по умолчанию.
6. **Удаление legacy paths.** Только после всех поддерживаемых legacy shapes,
   backup/restore/sync/downgrade, mixed-version policy и реальных device checks.
   **Sync-проверка:** upgrade старого cloud payload, round-trip с актуальным и
   предыдущим поддерживаемым schema/protocol, удаление legacy remote objects по
   явному протоколу и подтверждение, что старый клиент не воскресит их.

### Sync и облачная очистка — обязательный gate каждого среза

Локальное удаление/компактизация **не означает**, что облачный объект удалён.
Для reconciliation state текущий sync публикует один `reconciliation_state`
manifest entry на сессию; большие payloads раскладываются в неизменяемые
content-addressed `.pages`, а индекс указывает используемые страницы. Обычное
обновление публикует новый индекс и намеренно оставляет старые страницы для
параллельных/старых читателей. Удаление сущности с явным tombstone вызывает
удаление основного cloud file и её `.pages`. Обычная компактизация оставляет
orphan pages, поэтому sync собирает их сам (см. «Уборка страниц» ниже).

**Ledger, схема 3.** Публикуем контрольные точки и дельты напрямую из компактного
хранилища; для ещё не перенесённых эффектов отправляем полную запись. На приёме
восстанавливаем состояния и проверяем хеши перед сохранением. Хеш манифеста
схемы 3 одинаков для полной и компактной форм одного журнала; размер считается
по фактическому payload. Локальный индекс манифеста перестраивается после
обновления формата. Схемы 1 и 2 по-прежнему читаются.

**Повторная публикация после переноса (25.11.2026).** Перенос не меняет хеш, а
решение о пуше сравнивает только хеш, поэтому без этого правила журнал уже
однажды отправленный оставался в облаке в прежнем объёме до следующего запуска
Ledger. Теперь журнал, у которого локальное хранилище компактно и который это
устройство ещё не отправляло в компактной форме, отправляется ещё раз при
равном хеше. Отметка `gz_sync_compact_reconciliation_published` (SharedPreferences,
набор id сессий) ставится после публикации, в папке которой не осталось страниц
вне нового индекса; если остались (молодые или из предыдущего индекса),
отметка не ставится и следующая синхронизация публикует журнал ещё раз, чтобы
их убрать. Не больше 20 журналов за одну синхронизацию. После принятия журнала
отметка ставится, только если в нём не было полных записей.

**Уборка страниц (включена 25.11.2026).** При каждой публикации `reconciliation_
state` sync перечисляет папку `.pages` и удаляет страницу, только если она не
входит ни в новый, ни в предыдущий индекс и облако не меняло её минимум час
(`server_modified`/`modifiedTime`). Нет времени изменения, время в будущем или
ошибка списка — страница остаётся. Не больше 100 удалений за публикацию с
паузой 250 мс; ошибка удаления останавливает уборку и не считается сбоем
публикации. Для журнала меньше 512 КБ предыдущим индексом считается бывший
paged-индекс, поэтому при сжатии до маленького файла его страницы уходят со
следующей публикацией. На Google Drive listing создаёт отсутствующую папку,
поэтому для маленьких журналов там уборка пропускается. Для Dropbox сначала
выполнен только отчёт без записи в облако; живая уборка не проверялась.

**Инвентаризация Dropbox — решили не делать (26.11.2026).** Разовая сверка
облака со списком на удаление не проводится: по решению Данви облако не
трогаем. В облаке остаётся то, что уже там лежит (в том числе страницы старых
индексов, если живая уборка их не подберёт); новые журналы публикуются в
компактной форме.

**Прерванный push (исправлено 25.11.2026).** Sync грузит файлы сущностей, а
манифест — последним. Если push остановился между ними (в тот день — 429 от
Dropbox во время повторной отправки всех журналов), в облаке лежит уже новый
файл `rewrite_job_history` / `memory_event_registry`, а манифест ещё называет
старый хеш. Следующий синк сверял файл с манифестом и падал с
«cloud hash mismatch» на каждом запуске, выхода из этого состояния не было.
Теперь файл, побайтово равный локальным данным этой же устройства, считается
своей незавершённой публикацией: сливать нечего, push повторно публикует
манифест. Файл, не равный ни манифесту, ни локальным данным, по-прежнему
ошибка. Покрыто тестами на push, на pull и на отказ; на живом облаке
повторный запуск после исправления не проверялся на момент коммита.

Для массового переноса при входе в приложение показывается одноразовый диалог
(`lib/features/chat/services/all_chats_migration.dart`): «Перенести все»
запускает проход по всем чатам — сначала сообщения, затем Ledger и реконсилы
каждой сессии, в конце та же проверка сжатия файла; «Отмена» или закрытие
диалога оставляют перенос на момент открытия чата. Ответ хранится в
`chat_storage_migration_prompt_answered`; если переносить нечего, ответ
записывается без вопроса; на приветственных экранах вопрос не показывается.
Ответ записывается только после того, как экран переноса закрылся сам.

Экран не закрывается при уходе в фон: проход останавливается после текущего
чата, на экране написано, что перенос ждёт возвращения, и продолжается с того
же места. Потеря фокуса окна (`inactive`) фоном не считается. Первый вариант
(2026-11-25, до `2bc60f52` включительно) закрывал экран на первом же `inactive`
и записывал ответ: на ПК так было перенесено 4 чата из 185, Ledger не тронут.
Исправлено тестами `a pass cut short waits on screen for the user to return`,
`a resume during the last paused step continues at once`,
`losing window focus does not pause the pass`; все три падают на старом экране.
Установки, где ответ уже записан тем вариантом, вопрос больше не зададут:
сбрасывать ключ `flutter.chat_storage_migration_prompt_answered` вручную или
оставить перенос на открытие чатов.
Репетиция `test/all_chats_migration_rehearsal_test.dart`
(`ASTORIA_ALL_CHATS_REHEARSAL_DB`) на копии базы от 25.11 (Windows, debug-тест):
185 чатов за 20,3 с, 91 сессия Ledger за 60,7 с, всего 81 с, сбоев 0, после
прохода переносить нечего, `quick_check` = ok, дайджест всех эффектов до и
после (включая переоткрытие файла) одинаков. Файл при этом не уменьшился:
545 МБ в свободных страницах, то есть в конце прохода сработает проверка
сжатия. Перенос сообщений в этой репетиции проверен только встроенной
проверкой публикации, сверкой текстов чатов до и после не проверялся.

Перед любым дальнейшим cloud GC нужно проектировать и тестировать: вычисление
достижимых pages по подтверждённому опубликованному индексу, защитный срок/границу
старых читателей, обработку конкурентной публикации, dry-run отчёт
(количество/байты и объекты-кандидаты), retry и восстановление. Удалять
разрешено только после публикации и проверки нового manifest и при доказанной
недостижимости; tombstone
удаление целой сущности остаётся отдельным путём. Не просить пользователя
чистить облако вручную и не запускать cloud cleanup без отдельного dry-run,
явного протокола и подтверждения.

Для каждого среза синк-проверка — это не только unit test сериализатора:

1. локальный source → экспортированный payload/hash/manifest;
2. upload через существующий transport, включая paging и reusable pages;
3. чтение cloud manifest и всех указанных страниц;
4. pull/merge в пустую и в существующую disposable БД;
5. повторный sync идемпотентен, не меняет смысл и не возвращает удалённые
   строки;
6. edit/delete/clear/branch порождают правильные tombstones/замены, а облачные
   объекты удаляются только по правилам владельца.

Срезы могут идти поэтапно и частично параллельно только при непересекающихся
владельцах; schema/DB write ownership не дублируется. Существующие принятые
функции не перезапускать ради нового umbrella plan.

## 7. Приёмка и остановка

Для каждой поставки есть конкретный flow, исходный и новый backend, parity
oracle, race/failure cases, migration interruption/resume и один повторяемый
до/после сценарий на одной копии. Измерять p50/p95, transaction duration,
read/write bytes, decode/encode count, isolate payload, peak RSS, WAL/DB size.
Критерий поставки включает соответствующий sync-gate из раздела выше: push/pull,
merge, idempotency, deletion/tombstone и cloud-page retention/cleanup, когда они
затронуты.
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
