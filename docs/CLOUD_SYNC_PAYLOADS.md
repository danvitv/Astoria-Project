# Cloud sync payload transport

Reconciliation journals keep the exact runs, effects, lorebook evidence,
collector boundaries and writer claims. The current paged store exports logical
schema 3: it can carry full effects or compact checkpoints and transitions.
Its incremental manifest fingerprint projects those forms to the same effect
identity. Journal schema, transport envelope version, and sync manifest version
are separate version numbers.
The current sync manifest version is 18, which added accepted Memory event
registry facts; the snapshot recovery below was introduced in version 17.

## File and memory budgets

- Every physical JSON file retains the **30 MiB UTF-8** physical-file limit.
- Chats and tracker snapshot collections below 512 KiB use plain JSON. At or
  above that threshold they use `__syncPayload`
  version 1 / `gzip+base64-chunks`, with a **128 MiB** decoded JSON budget.
  Gzip compression runs off the UI isolate. Each compressed part is at most **768 KiB**
  (at most **1 MiB** base64), with at most 256 parts. All original messages,
  reasoning, Studio outputs and swipe variants survive the transport round trip.
- Reconciliation journals below 512 KiB use plain JSON in their journal schema.
- Larger journals use `__syncPayload` version 2 / `gzip+base64-pages`.
  Each independently compressed page decodes to at most **512 KiB**; its base64
  cloud file is below **1 MiB**. A record may span multiple physical pages.
- The root index is limited to **8 MiB**, with explicit section counts and
  ordered page hashes/sizes. Page names are derived only from validated SHA-256
  values under `<entry.path>.pages/<sha256>.b64`, never supplied cloud paths.
- Temporary staging has a separate **8 GiB** disk budget, at most 32,768 pages
  and 500,000 records. This never relaxes any physical-file limit.
- A single domain record has a **32 MiB** decoded budget; normalization metadata
  is bounded to **64 MiB**, with at most 10,000 rows per metadata section.
  Local preflight includes failed/claimed collector rows consumed by bulk reads,
  even though those rows are not exported. Memory is proportional to one page,
  one supported record, and bounded run metadata—not the whole provenance log.

The aim is reconciliation provenance for long chats (including 10k-message
histories), not a guarantee of unrestricted message/record size. Individual
effect validation still parses its full before/after snapshots. Chat rendering
and generation retain their existing representations. Compressed chat transport
still assembles the whole bounded chat JSON; it is not message-level delta sync
or a guarantee of unrestricted 10k-message chat size.

## Export and import

The production store exposes a replayable section source. Fingerprinting and
export read bounded DB pages, preserving current filters, normalizations and
ordering. A consistent DB snapshot is held only while fingerprinting or writing
private local staging, never during cloud requests. An export whose fingerprint
changed since manifest building cannot publish under the older manifest hash.

Local export validates each effect from the same row it exports, without a
second effect query. Effect validation decodes and canonical-checks each of the
four state row lists once, reusing the decoded rows for the exact diff. Hashes
frame the already-validated canonical lists in the original sorted key order,
without another parse/encode of the complete states. All integrity checks remain.
The downstream codec still enforces exact record/metadata
budgets; redundant outer row encoding is omitted. Private NDJSON staging batches
small rows in at most 64 KiB per section (nine sections), while large rows bypass
those buffers. All pending tails flush before the snapshot becomes usable.

NDJSON section streams are divided into independent gzip pages. Existing
content-addressed pages are reused. New journal pages use gzip OS byte 255
(unspecified), so Windows/Android/Apple OS metadata does not change their hashes.
Published legacy pages are also reusable: the uploader checks the exact SHA-256
of the same compressed bytes with supported legacy OS headers and retains the
matching original descriptor/path. No old pages need renaming or re-uploading
just to adopt the portable header. Actual changes to page bytes still require
upload; fixed 512 KiB boundaries can shift after inserting/editing earlier rows,
and differences in the compressed body are not treated as identical content.
All pages are uploaded before the small root index; the overall sync manifest
follows successful tasks as before.

Progress counts completed entity tasks, not tasks started or retry attempts.
Journal pushes distinguish local preparation, completed pages (and actual page
uploads), and root publication. Overall manifest publication has its own phase
label; a full entity counter does not mean that final publication has finished.
Journal pulls show completed pages (cached vs. downloaded), section checks, full payload
verification and application separately. A downloaded page is counted only
after size/hash/decompression checks and its private staging write complete;
the journal task remains incomplete until the verified source is applied.
Pull finalization likewise labels rebuilding the local manifest, verifying
anchors and saving the accepted manifest. The final manifest build still runs;
its reconciliation slice can reuse unchanged fingerprints from the persistent
SQLite index. See [sync performance](SYNC_PERFORMANCE_PLAN.md). The full entity
counter counts applied tasks, not completion of this final local pass.

On pull, the reader validates all descriptors before any page request, loads
and decompresses one bounded page at a time to private temporary files, then
checks section counts and the complete virtual JSON fingerprint. Only then may
the store begin a **single transaction** replaying the complete staged source.
Normalization/divergence, acceptance ordering, invalidation resets and collector
validation remain global decisions, never independent per-page imports.
The final merged state is checked against the same record/count/byte budgets
inside that transaction. Abort/reset ownership is checked through transfer and
before transaction completion; retries cannot adopt a later sync generation.

A missing/corrupt page cannot partially apply domain history. Failed page uploads
leave an old root readable. This is safety for one journal, **not** a transaction
spanning every file in the entire sync; other successful uploads can remain after
a different task fails. Temporary artifacts are disposed on success and error.

### Verified local page cache

The production reader retains compressed pages under the channel's private app
data root, `cache/reconciliation-pages-v1`. It contains only SHA-256-named page
bytes, not credentials, account metadata, manifests or accepted-state markers.
Pages contain private journal evidence; gzip is compression, not encryption,
and they have the same local filesystem privacy boundary as the database. This
disposable directory is not part of the backup exporter or cloud upload.

The cloud root is still fetched on every journal import. Each cached page must
match that root's compressed length and SHA-256; bounded gzip decoding, section
counts and the complete logical fingerprint remain mandatory before the single
merge transaction. Cache contents never establish cloud ownership/acceptance and
cannot cause an upload to be skipped. Identical hash-verified bytes may be reused
within this app installation even after switching cloud providers/accounts;
only the currently fetched and validated cloud index selects those bytes.

Missing/damaged cache files are downloaded again. Cache IO failure falls back to
the normal transport, but workflow/abort retirement still propagates. Verified
pages from an interrupted pull survive for the retry without partially applying
history. Upload also caches the exact new or reused compressed bytes, so a PC's
morning push can prime the pages needed by its later pull from the phone.

The cache is limited to **256 MiB / 2,048 pages** per production owner, with old
managed pages evicted to make room; page reads and metadata inventory are bounded.
Writes use a private temporary file plus atomic rename. Cache eviction/deletion
never deletes database history or cloud pages. Interrupted-process temporary
writes may leave a bounded pending artifact; cache failure is not a sync failure.
The first pull after upgrading may still download every page: the old transport
already deleted its temporary files. Later pulls download only cache misses or
changed pages. There is no DB migration or wire format change, and this is still
a full staged journal verification/merge, not per-record delta sync or a cached
local manifest fingerprint.

### Cloud page cleanup

Paged publication protects pages referenced by the new and previous indexes.
Best-effort cleanup deletes at most 100 unreferenced `.b64` files per publication
with a 250 ms pause between deletions. The provider must report a modification
timestamp at least an hour old; missing or future timestamps keep the page.
Small plain publications protect a preceding paged root; some providers skip
listing for plain roots to avoid creating empty folders. This does not guarantee
that every superseded page will be reclaimed. When replacing a live cloud
entry with a tombstone, push attempts to remove the journal's `.pages` and
`.parts` or the chat's `.parts`. This is best-effort; tracker snapshot tombstones
do not currently clean up their chunk directories.

## Chat deletion, restoration, and missing journals

New forks use an independent `fork-…` chat ID. Sync keys the chat, MemoryBook,
accepted Memory registry and deletion records by that ID; the displayed session
number can coincide across devices and is not a sync identity. Legacy IDs are
left intact. When a checkpoint-era fork has an identifiable owner but a legacy
sync record cannot establish the same owner, sync refuses the ambiguous change.
If the cloud entry or owning chat changes while a session conflict is open,
the client asks for a fresh pull instead of applying the saved choice to a
different version.

Push retains an explicit chat tombstone in the cloud manifest. Chat and
dependent payload files remain in storage: deleting by path before publication
can damage a competing writer, and deleting after publication can erase a
restored chat. Independent entities such as Studio presets retain their existing
file deletion behavior. A pull that accepts the chat tombstone deletes through
the local session cascade before importing surviving
data. If a local edit keeps the deletion in conflict, dependent entries must
not delete or replace local history independently. A device with a surviving
chat can push it before accepting the deletion; its journal publishes under
its actual local fingerprint, even if comparison used an older accepted hash.

A missing root without a tombstone is a repair case. When listing confirms the
file is absent, a matching local fingerprint can repair it. A differing local
journal that only compares equal through an accepted cloud hash cannot repair
or trigger compact republication under that hash; sync reports the verified
missing file instead.

## Compatibility and deployment

The accepted Memory registry writes schema 1 for legacy records, schema 3
when structured event annotations are present, and schema 4 when explicit
replacement history is present. Current clients also read schema 2, which
introduced fork-qualified records. Older readers may drop optional lineage
evidence from schema 1; absence of that evidence does not confer inheritance
eligibility. Registry source hashes and stored source manifests keep their
original message-evidence format.

Do not sync schema 3/4 on a root that an older client can still write to.
An older client may reject a live registry and still publish a deletion or
replace its contents after clearing the chat. Before enabling sync on an
existing root, back up local databases and the cloud data, take old writers
offline (including background sync), and update every client. A mixed-version
preview needs a separate provider account or app namespace with its own root
and manifest. Keep the pre-upgrade database copy for binary rollback.
Dropbox pushes read the manifest and its revision together. Every push,
including one with no local registry, publishes with strict revision match
or create-only if absent. Changed registries use fresh create-only JSON
paths; old fixed paths remain readable. The manifest is the commit point.
A clear publishes a tombstone, **not physical erasure**. Old files and
unpublished staged files remain in the account, consuming space and retaining
their contents. Do not prune them while readers or writers may be active.

The pending deletion queue saves a unique `registryClearId` bound to the
accepted entry before submission. A retry requires that exact baseline and
matching live payload, or recognizes its own already published tombstone.
Pull acknowledges only the queue prefix seen during its initial comparison.
A registry clear queued during the final rebuild retains its previous accepted
baseline and remains pending for the next push.
After contention retry the push from a fresh manifest. If the registry has
changed, pull manually, review the restored facts and clear again if intended.
Drive's name-based lookup cannot enforce exclusive creation and conditional
replacement. Push fails closed on adapters without these guarantees when a
registry or tombstone is present locally, remotely or in the accepted baseline.
Chat deletion queues child records even for chats without Memory. When neither
the cloud nor the accepted baseline contains that registry, the chat tombstone
alone covers its synthetic child. Drive can publish this deletion and other
registry-free changes. A standalone clear still requires conditional publication.
Drive cannot safely update even unrelated manifest entries in a root with real
registry history. Keep such roots on a conditional provider. Registry-free
Drive publication assumes no legacy or external writer adds registries.
Pull remains available. These guarantees require all writers to be upgraded;
other entity payloads and explicit whole-root wipes are outside this protocol.
Current clients open forks by exact ID. An older client's numeric navigation can
be ambiguous when independent forks share a display number.

Updated readers accept plain and paged journals in supported schemas 1–3.
Portable gzip headers and retained legacy page descriptors use the same version-2
index; existing paged readers can read both without a schema upgrade.
The bounded-map transport also accepts version-1 gzip/chunk envelopes for chats,
tracker snapshots, and reconciliation compatibility adapters. Transport support
does not require a separate database migration. **Update both phone and PC before
syncing:** old builds may not support chunked payloads, paged journals, or journal
schema 3 (even in plain JSON). Failed/corrupt chat downloads do not write a
conversation or accept its cloud manifest entry.

For a phone whose push stopped at the old payload limit, install updated builds,
push from the phone owning the latest history, then pull on PC. Do not overwrite
the newer phone cloud files by pushing an older PC session first.

## Snapshot history recovery (manifest version 17)

Post-pull consistency keeps historical snapshots from surviving older card
revisions, including inherited epochs predating a branch root, and snapshots of
existing inactive variations. Only deleted coordinates and explicitly discarded
canon epochs are pruned. The live Ledger still uses an exact active committed
snapshot compatible with current canon; historical retention is not promotion.

Older builds could accept a truncated `tracker_snapshot` aggregate as a local
normalization. Version 17 records a local-only pending repair for those old
accepted hashes. It survives push-first upgrades and prevents publishing the
known truncated aggregate over complete cloud history. A normal pull retries it
once, after any owning chat import. Authored snapshot edits or unsafe owner states
do not trigger automatic replacement. Successful repair clears the marker even
if harmless normalization remains; failures leave it pending.
If the cloud owner has advanced while the local chat is unchanged and repair is
pending, push stops before publishing files and requires pull first. An explicit
cloud chat deletion follows the push-first restoration rules above; a pending
repair does not authorize publishing a known truncated snapshot collection.

Production replacement validates rows before deletion and runs delete/inserts in
one transaction, with exact snapshot/chat compare-and-swap and ownership checks
for recovery. Update the affected app and pull normally; do not delete the local
chat merely to bypass its canon timeline or create a sync tombstone.
