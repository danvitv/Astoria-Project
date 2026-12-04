# Cloud sync performance repair

**Status: local performance repair for dev preview.** The runtime stores
reconciliation fingerprints and a transactional dirty queue in SQLite so
ordinary app restarts don't require the cache to be rebuilt. The persistent
whole-manifest journal, redundant pull
build elimination, and live provider measurements are deferred follow-ups,
not part of this delivery. Cloud file-existence checks remain enabled.

Final run on the disposable dev copy (190 chats, 1,307 entries): the
standard and indexed manifest matched, including local comparison metadata.
The build dropped from 63.5 s to 7.6 s with a warm index; the cold index took
58.1 s, and a new SQLite handle read the existing index in 6 ms without
reconciliation payload reads. With simulated cloud, unchanged push/pull took
11.4/15.2 s with no entity transfers. A new synthetic chat pushed in 12.1 s
and restored in 15.1 s. These are not live provider timings.

On a 2.35 GB copy of the dev database (186 chats, 1,291 manifest entries),
building the initial local manifest took 63–79 seconds in two runs without a
cloud connection. This establishes a local bottleneck, not which query is
responsible or how long a live Drive sync takes. Push also does repair and
merge work under the same progress label; report those times separately.

| Snapshot scenario | Total | Manifest builds | Cloud listing |
| --- | ---: | ---: | ---: |
| Unchanged push | 80.5 s | 76.6 s | 0.25 s, 24 simulated pages |
| Unchanged pull | 133.7 s | 72.1 s + 61.3 s | None |
| Push one new synthetic chat | 68.8 s | 65.4 s | 0.28 s, 24 simulated pages |

The unchanged runs transferred no entity payloads. The changed push began
transferring at 68.7 s. The corresponding pull did not finish before the
eight-minute **whole-test** timeout. The shutdown stack included the paged
reconciliation export; this is a profiling lead, not evidence that it caused
the timeout. Measure the changed pull separately before claiming a round trip.

On a fresh snapshot (187 chats, 1,298 entries), the phase baseline was 65.0 s:
57.1 s reconciliation, 3.0 s trackers, 2.6 s initial metadata, 1.1 s other
aggregates and 1.2 s finalization. Prioritize reconciliation; optimizing only
trackers cannot meet the target on this database.

After moving integer-key ordering into SQLite, one run on that same snapshot
took 62.6 s (55.1 s reconciliation). This is a small difference in a single
comparison, not proof of a repeatable speedup. Next, separate row reads from
effect integrity validation and canonical encoding/hashing inside reconciliation
before choosing the next optimization.

An instrumented build on the same copy took 63.5 s (56.1 s reconciliation).
Measured SQL executor calls for the entire build totaled 11.7 s, including
52,502 paged selects. Those timings include executor overhead but not all work
around the queries; the remaining time is not a direct CPU measurement. SQL
wait alone cannot explain the bottleneck. After avoiding duplicate decoding
and diffing of identical before/after state text, a run with the same SQL probe
took 59.2 s (51.2 s reconciliation), with unchanged query counts. The focused
fingerprint and effect integrity tests passed. This is an observed improvement
on one build, not the no-change sync target or a live provider timing.

## 1. Make one manifest build cheaper

- Measure SQL reads, decoding/hashing and avatar checks separately, plus
  folder setup, cloud manifest download, and each push preflight merge.
- Use query plans and aggregate timings to choose the first fix. Start with
  the reconciliation fingerprint/export path and per-session tracker reads.
  Replace repeated queries with batched or fingerprint-only reads where the result is
  identical. Keep authoritative deletion/owner data and canonical hashes;
  do not assume that the chat timestamp covers changes in its aggregates.
- Verify that old and new builders produce the same entries, hashes and local
  acceptance/restore metadata from the same state, ignoring generated times.

## 2. Avoid rebuilding what has not changed

- Target architecture: persist a local manifest index and a SQLite journal of
  changed sync keys. Record each affected key in the same transaction as the
  data change, including deletions, bulk writes, and dependent aggregates.
  Use a monotonic local revision, not `lastSync` or row timestamps, as the
  cutoff. Checkpoint local indexing separately from successful cloud sync;
  an upload failure must not acknowledge unpublished changes.
- Compare the local index, last agreed baseline, and downloaded cloud manifest.
  Recompute only dirty local keys. On pull, update the keys affected by the
  import rather than rebuilding the index; preserve accepted hashes, merge
  rules, and deletions. Changes beyond the captured revision stay pending.
- First slice: shadow-index reconciliation fingerprints on the existing
  snapshot, comparing against the full builder without changing sync decisions.
  An unchanged second run must read no reconciliation payloads; a single
  affected session must rehash only that session and produce the same result
  as a full build. Cover delete, concurrent edit, and interruption before
  enabling reuse. Fall back to a full rebuild on first use, restore, or an
  invalid index; do not reuse entries for sources without complete tracking.
- The first shadow probe is test-only and uses TEMP triggers on a single
  disposable SQLite connection. It is not the production journal. Before
  enabling reuse, review writes from other connections, REPLACE and cascade
  behavior, cross-owner references (notably effects looked up by run ID), and
  cache invalidation across schema or encoder changes. Keep expensive cold
  fingerprinting out of a single production write transaction; acknowledge only
  the revision actually fingerprinted.
  On the dev snapshot, all 90 reconciliation hashes matched the full build.
  The initial index took 51.9 s; a second refresh took about 1 ms, with two
  index-table reads and no reconciliation payload reads. This measures only
  the reconciliation index, not an entire manifest build or sync.
- With the test index feeding the actual builder on the same snapshot, all
  1,298 manifest entries and local acceptance/restore metadata matched. In
  the full round-trip test the standard build took 63.7 s and the warm indexed
  build 7.4 s. Unchanged push/pull took 10.7/14.9 s without entity transfers;
  a synthetic chat pushed and restored successfully in 11.0/14.8 s. These
  are fake-cloud timings; pull still builds the manifest twice.
- The app provider uses a persistent local index for reconciliation only.
  Writes enqueue affected owners in the same transaction on any connection,
  even when sync has not run in that process. Normal reopen reuses the index;
  schema or cache format changes force rebuild. Logical and native backups
  omit derived objects, so restoring builds a fresh cache on first sync.
  If the index cannot be trusted, use the existing streaming path.
  Refresh commits one owner at a time rather than holding the app database
  for the entire cold build. The final read verifies an empty queue and reads
  the cached hashes in the same transaction.
  This slice does not bump the database's `user_version` or add a durable
  journal for the rest of the manifest.
- The runtime index tracks replacement victims before
  the write using rowid and cross-owner unique keys. Ambiguous keys cause a
  conservative reset. Focused tests also cover cross-connection replacement,
  rollback, committed updates, deletion, and building the index on a fresh
  database handle. The fresh-handle test does not exercise the native restore
  workflow itself.
- First target a pull that applied nothing. Reuse the raw local snapshot only
  if nothing changed since it was read; otherwise use the current rebuild.
  The comparison manifest may contain substituted accepted hashes, so it is
  not interchangeable with the raw snapshot. Keep anchor verification and the
  accepted-hash, restore-marker, and deletion bookkeeping intact.
  The normal and pending pull paths now skip the dependent-state presence
  probe on an exact local match. Reconciliation and lorebook-overlay fallback
  probes select only the owner key. The final raw rebuild stays: binary repair
  can write even when no entries are imported, and there is no shared mutation
  fence over SQLite, preferences, and files.
  Applying a lorebook overlay now reads only the chat owner key. Reconciliation
  merge no longer fetches the parent chat separately before its transcript
  read; the transcript loader already checks whether the owner exists. Neither
  change alters the wire format or accepting-user selection.
- Then reuse the snapshot between push and pull when a local mutation check
  permits it. Keep these short-term improvements separate from enabling the
  durable index; an untracked source must still be read normally.

## 3. Make the cloud checks proportional

- Measure folder setup, manifest fetch, folder listings, and payload transfer
  separately for Dropbox and Google Drive. Record requests/pages, transferred
  bytes, and time spent on retries or provider throttling. On slow connections,
  even a sync with no changed payloads can be dominated by request latency;
  larger transfers can instead be limited by bandwidth.
- Folder listings check that unchanged manifest
  entries still point to existing files; a matching hash alone cannot detect
  a missing file. Move broad checks off the hot path only with a defined repair
  trigger (such as an observed missing file), periodic verification, and an
  explicit repair path. Keep the current behavior until those paths are tested.
- Separate progress for preparation, manifest build, existence checks and
  payload transfer so the longest phase is visible to the user.

Chat deletion leaves a durable marker in the cloud manifest. Pull applies it
through the local chat cascade, including reconciliation history. A device that
still has the chat can Push its surviving copy and journal before pulling the
deletion. An unmarked missing payload is handled separately: an exact local
copy can repair it, but a different local journal cannot replace it under the
previously accepted cloud hash.

## Acceptance

Use the same disposable SQLite snapshot and fake cloud before and after, with
unchanged push/pull and one synthetic chat round trip. Record manifest build
count and seconds, time to first payload, total time, and listing pages. Aim for
at least a 2× reduction in local preparation for a no-change sync on that
snapshot; never trade away correctness for the target. Regression coverage:
concurrent local edits, deletes, accepted hashes, missing cloud files, merge-only
history, and interrupted/retried sync. The current fake cloud uses a fixed
40 ms delay per simulated request and does not model bandwidth or throttling;
its timings are not a forecast for either provider. Compare controlled fast and
slow network scenarios separately from the local baseline, and validate live
Dropbox and Google Drive separately on disposable test data once authorized.

The existing lifecycle case `pull applies chat before its reconciliation state`
fails on the pre-benchmark baseline with `Reconciliation saw a stale chat
transcript`. Keep it as a correctness gate; do not interpret it as a benchmark
regression or weaken it to validate a speedup.
