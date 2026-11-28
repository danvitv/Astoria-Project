# Database growth and read-performance plan

**Status:** diagnostic companion to the unified architecture in
[`UNIFIED_DATABASE_ACCESS_REFACTOR.md`](UNIFIED_DATABASE_ACCESS_REFACTOR.md).
Chat-message storage slices A–C are implemented; do not restart them. This plan
owns measurements, read-path prioritization, and bounded Agent Ops reads; it does
not independently prescribe a second storage architecture.

## Problem statement

The reported SQLite database nearly doubled in about two weeks, while reads and
multiple screens feel slower. A chat with roughly 1,000 messages and Agent Ops
are concrete repro cases. The cause is not established: database bytes, WAL
growth, repeated full-history reads, isolate transfer/JSON decoding, reactive
query invalidation, Flutter rebuilds, and WebView rendering are separate possible
contributors.

Memory Book is also a known aggregate candidate: its canonical entries and
pending drafts are serialized as two JSON arrays in one session row. The full
normalization design and transaction boundary belong to the unified plan; this
document contributes measurement and workload evidence, not a parallel schema.

The current chat schema stores legacy histories in `chat_sessions.messages_json`.
The active row-storage migration introduces one JSON payload per message plus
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

**Agent Ops first measurement:** the default Reconciler tab loads the full chat
to compute message ordinals and find the next actionable Ledger target. It also
loads up to 50 full debug rows and filters by run kind in Dart. Measure both
reads separately. Try a summary projection with raw/repair responses fetched
by session and run ID only on expansion. Confirm whether the intended list is
reconciliation runs among the latest 50 overall or the latest 50 reconciliation
runs before moving the filter into SQL. Replace the full chat read only after
preserving the exact ordinal and Ledger target behavior on both storage backends.

### 5. On-demand batch loading across Agent Ops

Applies to every list on every Agent Ops screen: Reconciler (reconciliation
commits and debug runs), Snapshots (tracker snapshots) and Collector (runs).
Maintainer decision: the screen always loads the latest 10 items of each list;
everything older is loaded on request. No list hydrates its whole history when
the screen opens.

- **Initial load:** the latest 10 items per list, in a fixed order by creation
  time and then a stable unique ID. One aggregate count query for the items not
  yet loaded; no other payload is read.
- **Load more:** one page per request. Proposed page size is 20, by keyset on the
  same order rather than `OFFSET`; the size is a proposal to tune after the first
  measurement, not a settled value.
- **Count in the UI:** show how many older items are not loaded yet, next to the
  load-more control, and update it after each page. Confirmed by the maintainer:
  this is a remaining counter, not an editable "how many to load" field.
- **Heavy payloads:** only for rows that are on screen. Raw and repair responses
  are still fetched by run ID on expansion.
- **Direct access:** an item that another action needs (the latest commit for
  regeneration, a run referenced by a rewrite job, a link from another screen) is
  read by ID and never depends on which pages are loaded.
- **New items while open:** if the list is on its first page, prepend the new item
  and drop the overflow; otherwise add it to the "not loaded" count.
- **Snapshots order (maintainer decision):** by the message batch the snapshot
  is anchored to, newest batch first. The tab already sorts this way in Dart,
  but only after loading every snapshot and the whole chat. The message position
  is not stored on the snapshot row, so the page query has to take it from the
  message rows. Ties inside one batch (several swipes or agent swipes of the
  same message) are ordered by swipe, then agent swipe. The baseline snapshot
  with an empty message ID has no batch and is listed last. Snapshots of
  messages that are not row-backed yet have no cheap position in SQL: for those
  sessions fall back to creation time, or list them after the session is
  migrated. The per-snapshot "messages N–M" label comes from the same position
  lookup instead of the full chat read.
- **What “message batch” means:** preserve the existing view semantics, not a
  new timestamp heuristic. For an anchored assistant message, `end` is its
  one-based message position; `start` is that position unless the preceding
  message is a user message, in which case it is the preceding user position.
  The opening assistant-user-assistant shape keeps its existing special case.
  The batch sort key is therefore `(end_position, start_position, swipe_id,
  agent_swipe_id, stable_snapshot_id)` descending, with the empty baseline
  after all anchored snapshots.
- **Identity requirement:** do not join a snapshot to a message by
  `session_id + message_id` alone. Legacy data permits empty or duplicate
  message IDs, and the current Dart map silently keeps only the last duplicate.
  The row-backed API must carry the message occurrence/position (or a stored
  position key) as part of the snapshot anchor. If the existing snapshot row
  cannot be changed in the active storage slice, build a bounded compatibility
  resolver that detects ambiguous IDs and uses the current legacy behavior only
  with an explicit `ambiguous legacy anchor` marker; never claim an exact batch
  label in that case.
- **Paging cursor:** page by the complete batch sort key, not `OFFSET`. The
  cursor must contain the last `(end_position, start_position, swipe_id,
  agent_swipe_id, stable_snapshot_id)` returned. A cursor must remain stable
  while older pages are fetched even if a new snapshot is written at the head.
  Deleting or reordering messages may invalidate message-position cursors; then
  restart from the first page and show a refresh/recalculation state rather than
  mixing old and new pages.
- **Legacy fallback:** for an old JSON-backed session, one bounded preparation
  query may derive message positions and batch boundaries, but it must not
  repeatedly decode the whole chat for every page. Cache the derived mapping for
  the lifetime of one paging request/revision, invalidate it on a chat revision
  change, and report the fallback in diagnostics. The row-backed path should
  resolve positions through indexed message rows.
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
- **To check before implementation:** keep the Reconciler debug-run semantics
  decision from section 4; and keep this off the files the chat-storage agent is
  editing.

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

- Each Agent Ops screen opens with the latest 10 items per list and reads nothing
  older until asked; the remaining count is correct after paging and after new
  items arrive.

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
- Do not disturb the other agent's uncommitted implementation or test files.
- Do not treat smaller source files or fewer lines as a performance result.
