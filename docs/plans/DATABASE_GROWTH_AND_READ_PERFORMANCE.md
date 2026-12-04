# Database growth and read-performance plan

**Status:** diagnostic companion to the unified architecture in
[`UNIFIED_DATABASE_ACCESS_REFACTOR.md`](UNIFIED_DATABASE_ACCESS_REFACTOR.md).
Chat-message storage slices A–C and the first bounded Agent Ops reads are
implemented. This plan owns growth attribution, read-path measurements and
remaining validation; storage design belongs to the unified plan.

## Problem statement

The reported SQLite database nearly doubled in about two weeks, while reads and
multiple screens feel slower. A chat with roughly 1,000 messages and Agent Ops
are concrete repro cases. The cause is not established: database bytes, WAL
growth, repeated full-history reads, isolate transfer/JSON decoding, reactive
query invalidation, Flutter rebuilds, and WebView rendering are separate possible
contributors.

Memory Book is also a known aggregate candidate: its canonical entries and
pending drafts are serialized as two JSON arrays in one session row. Baseline
measurements did not justify normalization; see the Memory Book decision in the
unified plan.

Legacy histories remain in `chat_sessions.messages_json` until migrated. New
chats use one JSON payload per message plus
indexes and resumable staging. During migration, the old blob and staged rows
coexist; successful publication clears the blob. This can temporarily raise disk
use, especially for a large session, and row/index overhead may leave the final
database larger than the old representation. Do not run another migration or
vacuum a user's live database as a diagnostic shortcut.

## Guiding decision: do not split the database yet

Splitting tables into separate SQLite files does not by itself stop a screen from
loading or decoding too much data. It adds cross-database transaction, backup,
restore, sync, deletion, migration, and consistency complexity. Keep one database
and improve access patterns first:

- Query only needed columns and bounded rows; use indexes and keyset/range reads.
- Keep SQLite work off the UI isolate, and avoid transferring large JSON values
  across the isolate boundary when only metadata is needed.
- Scope Drift watches to the tables and rows a screen actually uses; suppress
  unchanged projections instead of globally muting invalidation.
- Keep chat rendering virtualized/paged where the existing WebView contract
  permits it, and avoid rebuilding unrelated Flutter or WebView state.
- Keep images and other large binary assets in the filesystem, not SQLite.

Reconsider separate databases only if measurements show that independent
domains need different lifecycle, backup, or retention policies and the
cross-database atomicity trade-off is explicitly accepted. It is not the first
performance fix.

## Bounded work plan

### 1. Attribute the size increase before changing retention

On an explicit, private copy of the affected database, record:

- Main DB, `-wal`, and `-shm` file sizes separately, plus total directory size.
- `page_count`, `page_size`, `freelist_count`, and `journal_mode`.
- Per-table row counts and estimated payload bytes; identify top tables and
  largest rows, including chat messages, embeddings, request captures, debug
  history, snapshots, and staging rows.
- For each large session: message count, legacy JSON bytes, active row bytes,
  staging bytes, and whether the legacy blob has been cleared.
- App/version/schema, platform, measurement time, and recent import/backup,
  migration, embedding, or diagnostic-capture activity if known.

Do not infer that a large WAL is permanent growth: capture it before and after a
normal clean app shutdown/checkpoint on the copy. Do not run `VACUUM`, delete
rows, alter retention, or inspect private production data without explicit
authorization. If no safe copy or permission is available, provide read-only
instructions for the maintainer to gather these figures locally.

**Decision output:** name the top contributors by bytes and classify growth as
live payload, temporary staging/WAL, indexes/overhead, freelist, or unknown.
Proceed to cleanup only for a confirmed derived/rebuildable category with a
defined retention and recovery policy. **Sync check:** compare local entity size/hash
with its manifest and remote payload/page index; distinguish current reachable data
from cloud-retained historical pages before proposing GC.

### 2. Measure screen latency independently from storage size

Use the same private dataset copy and reproducible flows: open a 1,000-message
chat, scroll older history, open Agent Ops, and perform the specific slow DB-read
screen action. Record p50/p95 and peak memory for query time, JSON decode/encode,
isolate transfer, Drift emissions, state/provider rebuilds, and frame/render
time where instrumentation can distinguish them. Include a small-history control.

Use existing synthetic tests and optional performance instrumentation where
available; do not claim device performance from host test timings. For a device
claim, compare profile/release traces on the same device/build scenario and
measure frame times and main-isolate work. No provider/network call is needed.

**Decision output:** identify the dominant stage for each repro and the smallest
bounded query/subscription/rendering boundary that can change it. If the DB query
is fast but the screen still lags, do not redesign storage to treat a rendering
problem. **Sync check:** the read-only/performance path must not enqueue writes,
change sync hashes or create remote work; verify manifest and cloud payload hashes
are unchanged across the measurement.

#### Open investigation: slow creation of a new chat session

Reported delay from starting a new chat session until it is usable: up to
about one minute on Android, shorter but noticeable on Windows. The time spent
inside the database transaction has not been measured separately yet.

- Reproduce through the normal **New Session** action on a physical Android
  device and on Windows, with equivalent disposable data. Compare the first
  creation after app launch with a subsequent creation, and use a small DB as
  a control.
- Time the path from the action to the composer becoming usable. Measure the
  wait before the write transaction starts, SQL and commit time, and the work
  after commit separately. If the delay is before the transaction, check which
  queued write or DB initialization owns that interval; if it is after commit,
  check session reload and UI publication.
- Identify the dominant stage before choosing a fix. Use the same reproduction
  to measure any improvement and verify that the new session still persists and
  opens correctly.

**Windows headless baseline (2026-12-04):** the opt-in
[`new_session_benchmark_test.dart`](../../test/performance/new_session_benchmark_test.dart)
uses a disposable file-backed schema-v148 database (SQLite 3.53.1, DELETE
journal) and a single native Drift background connection. It follows the chat
route's `forceNewSession` sequence: await the chat provider, call the real
New Session notifier, then observe the new non-loading state after the notifier
returns. This is the provider-side readiness boundary. There was no GUI launch;
navigation, app startup jobs, WebView, frames, and actual composer input were
not measured. “First” starts with a fresh provider container and a lazy SQLite
connection on a new fixture copy, not a cold OS cache; “next” reuses both.

Each fixture starts with a 10-message current chat. The two large controls
have the same 32 additional row-backed chats of 1,000 messages each, either on
the target character or another character. Eight pairs per fixture; all
timings are in ms. SQL measures client-side executor round trips, including
SQLite work and isolate transfer, not just native statement execution. SQL and
index-history hydration overlap; both are included in the transaction body.

Final run, with the persona compatibility column initialized during fixture
setup. Values are medians except the total's nearest-rank p95 (the observed
maximum with eight samples):

| Fixture / action | Initial load | Prep before transaction request | Transaction admission | Body | SQL round trips | Index-history hydration | Outer commit | Post-commit to provider ready | Total p50 / p95 |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| Small (1.43 MB), first | 7.15 | 1.50 | 0.20 | 5.27 | 2.73 | 2.12 | 9.15 | 1.76 | 26.05 / 91.21 |
| Small, next | 0.06 | 0.96 | 0.18 | 4.56 | 2.20 | 1.77 | 7.52 | 1.69 | 14.97 / 17.78 |
| Large, target (156.00 MB), first | 6.31 | 1.12 | 0.12 | 635.86 | 291.37 | 630.27 | 113.74 | 1.55 | 765.30 / 833.24 |
| Large, target, next | 0.05 | 0.67 | 0.12 | 626.30 | 288.89 | 619.93 | 18.12 | 1.33 | 646.40 / 700.85 |
| Large, unrelated (156.07 MB), first | 5.67 | 0.91 | 0.11 | 3.13 | 1.84 | 1.03 | 147.22 | 1.32 | 157.90 / 348.00 |
| Large, unrelated, next | 0.03 | 0.57 | 0.11 | 2.58 | 1.36 | 0.97 | 17.45 | 1.02 | 21.89 / 37.79 |

The next-index calculation hydrates the target character's complete session
histories while holding the transaction, even though it only needs session
indexes. The same-sized unrelated-history control avoids that cost; its first
action was dominated by commit, whose cost on these copied files was variable
between runs. An earlier run on a pristine fixture also had 110–182 ms median
first-action prep on the large fixtures; prep fell to about 1 ms after the
one-time persona schema repair was moved into setup. A bounded
index query is the candidate for a separate fix; preserve the durable
high-water mark and collision retry when evaluating it. The benchmark checks
that both new sessions and their greetings persist after reopening and that the
character's current-session index points to the second creation. The action
intentionally writes local session state; no cloud sync was enabled or tested.

The one-minute delay was not reproduced in the headless Windows path. Windows
GUI/composer latency and the cause of the Android report remain open.

Reproduce on Windows with `TEMP` and `TMP` set to the physical scratch
directory and the shared `Local\AstoriaFocusedFlutter` mutex held:

```powershell
flutter test --no-pub --reporter expanded --dart-define=CHAT_NEW_SESSION_PERF=true test/performance/new_session_benchmark_test.dart
```

Each `NEW_SESSION` line contains the raw stage timings in microseconds.

### 3. Finish and evaluate the active message-row slice

The chat row-storage implementation is accepted; do not restart A–C. For any
follow-up boundary in `CHAT_MESSAGE_ROW_STORAGE.md`, verify on a disposable copy:

- A successful migration removes the old large history blob after verified,
  atomic publication; interrupted staging remains resumable and invisible to
  normal readers.
- Discard/retry removes only unpublished staging; ordinary edits invalidate
  stale staging; source remains canonical on failure.
- Report old-blob, active-row, staging, WAL, and total size before, during, and
  after migration. Quantify the temporary peak and steady-state delta.
- A per-message append/edit/delete does not decode or rewrite unrelated message
  JSON, and all required history consumers use the storage abstraction.
- Large-chat open, Agent Ops reads, and prompt preparation are tested separately:
  row storage alone does not make full-list UI hydration or an unbounded prompt
  read cheap.
- **Sync check:** legacy and row-backed sessions preserve the expected cloud
  contract; verify push, page-index publication, pull/merge into a disposable DB,
  delete/clear tombstones, and no resurrection on repeated sync. Old `.pages` are
  not assumed to disappear on ordinary updates.

Do not compact/normalize message JSON or drop compatibility data merely to make
the file smaller until round-trip, backup/restore, sync, downgrade, and recovery
requirements are resolved.

### 4. Address the measured remaining hot path

Prioritize according to evidence, in this order:

1. Replace unnecessary full-history reads with metadata projections or indexed
   range reads; avoid repeated reads of the same history within one screen
   operation.
2. Limit reactive query invalidation and provider rebuilds to relevant state;
   compare projections before emitting.
3. Add keyset pagination/windowing for long-chat presentation and bounded prompt
   assembly as a separate slice, preserving scroll anchors, search, selection,
   deletion, swipe identity, and token accounting.
4. Profile Agent Ops specifically: fetch only selected session/stage and bounded
   diagnostic payloads, with explicit truncation/retention for raw prompts and
   responses. Never silently delete referenced audit/provenance rows.
5. Reduce verified derived-data duplication only after a deterministic rebuild
   and backup/restore policy exists. Keep durable user-authored or provenance
   data.

Each change gets a before/after measurement on the same fixture and focused
regression coverage for its affected repository, state, or rendering boundary.
**Sync check for each change:** prove a read-path-only optimization leaves
manifest/payload identity unchanged; a storage-shape change also passes
upload/download/merge parity and explicit delete/tombstone handling. If it changes
page/blob layout, account for unreachable remote objects and test planned GC rather
than assuming sync prunes them.

**Agent Ops:** measure first-page reads separately from audit/evidence and
expansion. Reconciler projects debug runs and fetches full details by ID on
expansion. Its separate evidence task reuses one transcript for the audit,
message ordinals and the next actionable Ledger target, and reads only the
lorebook manifest identities and hashes (`2795d0fd`, `c7b150c2`).

### 5. Agent Ops paging contract and validation

Reconciler pages commits and debug runs, Collector pages runs and observations,
and Snapshots pages by message batch. These lists start with 10 items and expose
older pages with a remaining counter. Card Rewriter pages claims and proposals
and loads heavy details on expansion. Paging bounds displayed payloads; a
separate audit, blocker lookup, count or ordinal calculation can inspect older
metadata. See [the delivered read paths](CHAT_MESSAGE_ROW_STORAGE.md#11-состояние-поставок-и-следующие-шаги).

- **Snapshots:** first 10, then 20 per request by keyset. Display the count
  beyond the current cursor and never treat that count as an editable page size.
- **Count in the UI:** show how many older items are not loaded yet, next to the
  load-more control, and update it after each page. Confirmed by the maintainer:
  this is a remaining counter, not an editable "how many to load" field.
- **Heavy payloads:** only for rows that are on screen. Raw and repair responses
  are still fetched by run ID on expansion.
- **Direct access:** an item that another action needs (the latest commit for
  regeneration, a run referenced by a rewrite job, a link from another screen) is
  read by ID and never depends on which pages are loaded.
- **Snapshot changes:** refresh the requested window on snapshot-only changes;
  restart at the first page when the history version changes.
- **Snapshots order (maintainer decision):** by the message batch the snapshot
  is anchored to, newest batch first. The query computes positions from active
  message rows or a compact legacy position map. Ties use swipe, then agent
  swipe. The baseline snapshot with an empty message ID has no batch and is
  listed last. The "messages N–M" label uses the same position lookup.
- **What “message batch” means:** preserve the existing view semantics, not a
  new timestamp heuristic. For an anchored assistant message, `end` is its
  one-based message position; `start` is that position unless the preceding
  message is a user message, in which case it is the preceding user position.
  The opening assistant-user-assistant shape keeps its existing special case.
  The batch sort key is therefore `(end_position, start_position, swipe_id,
  agent_swipe_id, message_id)` descending, with the empty baseline
  after all anchored snapshots.
- **Identity requirement:** do not join a snapshot to a message by
  `session_id + message_id` alone. Legacy data permits empty or duplicate
  message IDs. The pager reports duplicate and missing anchors in either
  backend without an exact batch label; it does not guess an occurrence.
- **Paging cursor:** page by the complete batch sort key, not `OFFSET`. The
  cursor must contain the last `(end_position, start_position, swipe_id,
  agent_swipe_id, message_id)` returned. A cursor must remain stable
  while older pages are fetched even if a new snapshot is written at the head.
  Deleting or reordering messages may invalidate message-position cursors; then
  restart from the first page and show a refresh/recalculation state rather than
  mixing old and new pages.
- **Legacy fallback:** the pager decodes the JSON once per history version to
  derive compact positions, then reuses that map across pages. SQL computes
  row-backed ordinals from the active generation without decoding message JSON.
- **Snapshot-specific acceptance tests:** cover (1) two snapshots for one
  assistant endpoint staying adjacent, newest swipe/agent swipe first; (2) a
  later-created snapshot for an older message still appearing after a newer
  message batch; (3) the opening assistant-user-assistant batch; (4) the empty
  baseline and a deleted/unknown anchor; (5) duplicate or empty legacy message
  IDs; (6) fetching page 2 with the cursor after a new head snapshot is written;
  and (7) a message deletion/reorder invalidating the cursor and forcing a
  refresh. Assert both the displayed `messages N–M` label and the remaining
  count, not only row order.
- **Sync check:** paging/cursor changes are read-only and do not alter snapshot
  collection hashes. Push/pull into a disposable DB preserves snapshot anchors;
  deleting a session still emits the owner tombstone, while page fetch/cursor
  invalidation never does.

### Agent Ops measurement — 2026-11-28

Windows, native SQLite 3.53.1, synthetic row-backed database (25,726,976 bytes,
10,000 messages). Eight samples on one open connection with fresh providers
and a fresh snapshot pager. Median service reads, not UI rendering times:

| Read | Median | Observed range |
|---|---:|---:|
| Reconciler first page: 10 of 120 commits, full chain audit in batches of 20 | 19.6 ms | 18.6–45.1 ms |
| Reconciler first page plus automatic evidence: 120 logical commits, 10,000 message ordinals | 283.1 ms | 268.1–335.4 ms |
| Collector: 10 of 40 runs, 10 of 240 observations, off-page blocker still visible | 2.7 ms | 2.1–8.9 ms |
| Card Rewriter: claims, proposals, diagnostic summaries and overlay count | 4.6 ms | 4.2–15.8 ms |
| Snapshots: 10 of 500, with exact anchor positions | 40.9 ms | 39.7–43.3 ms |

`quick_check` passed. The main measured cost is the evidence read subscribed
to by the Reconciler tab; the first page does not wait for it to render.
Pagination bounds the number of returned rows, not the chain audit or the
snapshot ordinal calculation. No before/after claim; legacy, later pages,
expanded details, manual Collector cadence and physical devices were not measured.

**Paired Reconciler follow-up:** on a new file-backed fixture with 10,000
row-backed messages and 120 commits (22,564,864 bytes), the first page plus
evidence took **314 ms → 193 ms** median (eight alternating pairs after warm-up;
ranges 284–382 ms and 185–202 ms). Both paths returned the expected page size,
logical commit count, message ordinals and Ledger endpoint. The control used
the old two-transcript service flow with the current repository, not a separate
build of the previous revision. Compare the two numbers from this fixture,
not against the 283 ms from the earlier fixture. No UI or device measurement.
The next change also limits the audit's lorebook manifest read to variation
identity and hash; the timing above does not include that change.

## Exit criteria

- Agent Ops returns only the initial visible page for paged lists and reads
  heavy details on request; verify counts and refresh behavior separately from
  the metadata needed for audit, ordering and blocker detection.

- The two-week growth is attributed to specific tables/files or explicitly
  remains unknown pending a safe local measurement.
- The chat and Agent Ops repros each have a measured dominant cost, not just a
  general “SQLite is slow” label.
- The active storage migration has a measured temporary disk peak and
  steady-state size on a disposable large-history copy.
- At least one measured bottleneck has a bounded fix with correctness parity and
  a repeatable improvement; unrelated subsystems are not bundled into it.
- The user-visible report distinguishes established results, hypotheses, and
  remaining device-only validation.
- Every delivered item records its sync result: parity/hash, pull/merge and
  idempotency where relevant, deletion tombstone behavior, and remote page/blob
  retention or GC when the storage shape changes.

## Constraints and non-goals

- No access to live private app data, app launch, network/provider call, or
  destructive database maintenance as part of this planning task.
- No database sharding, wholesale cache layer, retention deletion, or schema
  rewrite without measurement and an explicit migration/recovery design.
- Do not treat smaller source files or fewer lines as a performance result.
