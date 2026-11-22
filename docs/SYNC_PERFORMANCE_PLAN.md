# Cloud sync performance repair

On a 2.35 GB copy of the dev database (186 chats, 1,291 manifest entries),
building the initial local manifest took 63–79 seconds in two runs without a
cloud connection. This establishes a local bottleneck, not which query is
responsible or how long a live Drive sync takes. Push also does repair and
merge work under the same progress label; report those times separately.

## 1. Make one manifest build cheaper

- Measure SQL reads, decoding/hashing and avatar checks separately, plus
  folder setup, cloud manifest download, and each push preflight merge.
- Use query plans and aggregate timings to choose the first fix. Start with
  per-session tracker reads and then the dominant aggregate stores. Replace
  repeated queries with batched or fingerprint-only reads where the result is
  identical. Keep authoritative deletion/owner data and canonical hashes;
  do not assume that the chat timestamp covers changes in its aggregates.
- Verify that old and new builders produce the same entries, hashes and local
  acceptance/restore metadata from the same state, ignoring generated times.

## 2. Avoid rebuilding what has not changed

- First target a pull that applied nothing. Reuse the raw local snapshot only
  if nothing changed since it was read; otherwise use the current rebuild.
  The comparison manifest may contain substituted accepted hashes, so it is
  not interchangeable with the raw snapshot. Keep anchor verification and the
  accepted-hash, restore-marker, and deletion bookkeeping intact.
- Then reuse the snapshot between push and pull when a local mutation check
  permits it. If still needed, add a durable per-entity change journal with
  transaction-bound writes, retries and a full-build fallback. Do not require
  a storage migration for the first fix.

## 3. Make the cloud checks proportional

- Measure folder listings independently. They check that unchanged manifest
  entries still point to existing files; a matching hash alone cannot detect
  a missing file. Move broad checks off the hot path only with a defined repair
  trigger (such as an observed missing file), periodic verification, and an
  explicit repair path. Keep the current behavior until those paths are tested.
- Separate progress for preparation, manifest build, existence checks and
  payload transfer so the longest phase is visible to the user.

## Acceptance

Use the same disposable SQLite snapshot and fake cloud before and after, with
unchanged push/pull and one synthetic chat round trip. Record manifest build
count and seconds, time to first payload, total time, and listing pages. Aim for
at least a 2× reduction in local preparation for a no-change sync on that
snapshot; never trade away correctness for the target. Regression coverage:
concurrent local edits, deletes, accepted hashes, missing cloud files, merge-only
history, and interrupted/retried sync. Live Drive timing is a separate check.
