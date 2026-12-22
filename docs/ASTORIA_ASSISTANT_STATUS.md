# Astoria Assistant — implementation status

Code baseline reviewed on 2026-12-04: `1d92d376` on `feat/astoria-assistant`.
See the [remaining product plan](ASTORIA_ASSISTANT_PLAN.md) for open work. This
review was documentation-only; the test and build results below are from their
named checkpoints.

## Committed diagnostics

The consented `applicationData` dataset **Retained transport requests and call
diagnostics** contains **Retained transport and parser outcomes**. Studio
`recordedStudioRuntime` separates transport completion, post-processing selection,
and the final Writer's local persistence. Each record describes its own stage.

- `69c1141b`: `post_processing_selection_decision` reports replaced output, retained
  output after an empty result, or a pipeline blocked after retries were exhausted.
- `561df327`: `chat_response_commit_outcome` reports committed, rejected or failed
  local writes for Send, Regenerate and Writer-only retry. The event retains the
  original final Writer call/attempt identity and is settled when the write outcome
  is known. Tests cover a local write, stale-anchor refusal, Stop before commit,
  and the strict recorded-event reader.
- `5086cb8a`: `chat_continuation_outcome` reports append to the existing message,
  no usable text, rejection, or write failure. Tests cover durable append, empty
  output and stale-anchor refusal.
- `0adb73be`: `chat_continuation_stop_outcome` separately reports whether Stop
  saved usable partial text, had no usable text, or the local write was rejected
  or failed. Attribution requires the original started Writer call; a fallback
  reload cannot attest persistence. Verification is deferred.
- `db4d28a8`: `studioRecallRouting` records candidate count, packed-fragment count
  and packing reason, then counts dedicated Recall blocks routed into the Main
  Writer's constructed request and the subset still matching the packed text.
  Tests cover packed-but-not-routed and routed cases through the diagnostic reader.
  This projection contains no Recall text, query terms or excerpt IDs.

Missing records stay unknown. A local write does not prove display, current
variation selection, or sync. Constructed request facts do not prove provider
receipt. There is no new source definition or permission for these facts.

Other committed diagnostic slices include ordinary and Studio context budgets,
exact Studio history selection when emitted, finite provider completion facts,
and bounded causal assessments shown alongside durable answers and in separately
approved report snapshots (`fe4c109e` through `486de592`). The preset reference
catalog (`e388c654`) uses native ordinary/Studio macro and insertion definitions.
Saved syntax or local estimates do not establish historical expansion or provider
token use.

With both records admitted through Source4, ordinary Send can connect a
required-tracker batch retry to its exact pre-generation phase (`5c9a4165`).
The evidence keeps batch retries, transport failures and phase exhaustion
separate. Verified against retained Studio runtime rows with a fake model transport.

A diagnostic answer can group independently read records from one
Studio run under a per-Send, opaque reference. The summary distinguishes the
pre-generation decision, a batch retry, Writer completion or failure,
post-processing selection, and local save/append outcomes. Selected Studio
outcomes also appear under report-local event numbers in the approved support
report. Missing records stay unconfirmed. The ordinary Send
fixture verifies the blocked phase and retry path; real provider/device behavior
has not been verified for this change.

The existing single-script global regex Disable and Undo
confirmations show the target and its current/requested state in plain language.
The existing confirmation and conditional write owners are unchanged. Verified
through the native confirmation flow with test transport.

One-message hide/show and conditional Undo are wired through the original idle
chat owner. The native confirmation identifies the session, exact message and
visibility change. The action only accepts one unambiguous active
row with explicit visibility and no reconciliation, proposal or canon history.
Undo requires a fresh confirmation and unchanged native/storage ownership.
Runtime verification is pending.

## Memory and sync evidence

Ordinary preset-based generation can now retain `memoryDecisions` alongside
Recall packing. The existing Assistant reader exposes `recordedMemoryDiagnosis`
with viewpoint reason, exclusion and packing counts, hypotheses, unknowns,
alternatives and the next check. Ledger is Studio-only. Its absence in ordinary
chat is expected, even in a session previously used for Studio. Only verified offsets in
the matching retained capture link Recall to text. The aggregate does not identify
a character, a secret, or the provider's reasoning. Ordinary no-preset assembly
reports `no_preset` and the absent Memory block without inventing packing counts.
Studio records preparation decisions per call through `studioRecallRouting`;
these do not prove delivery to the provider. Missing or incompatible historical
Memory decisions remain unknown without discarding valid Recall evidence.
Synthetic ordinary Assistant Send tests cover matching, mismatched and absent evidence.

- **Committed — consolidation queue (`7e2bbe2c`).** In `applicationData` →
  **Maintenance status** → **Saved Memory consolidation packages**, read local
  queue status, attempt count, epoch-second timestamps, and an allowlisted reason.
  Cancellation coverage matches accepted entry, revision and fingerprint in the
  same session and branch; work beyond the bound is unknown. A saved running item
  proves neither a live worker nor a sync-induced cancellation.
- **Committed — accepted event metadata (`1060dbc2`).** The **Accepted Memory event
  registry sync metadata (no Memory prose)** dataset exposes the local aggregate's finite
  kind/state/revision, normalized epoch-second timestamps and bounded counts, plus
  the metadata winner order and collision-preserving merge policy. Collision origin
  is not persisted. No Memory text, private identifiers, manifests or fingerprints
  are exposed. A local event does not establish cloud presence or completeness.
  Both readers were also verified through ordinary Send on synthetic SQLite
  with a fake model transport and application-data read consent.
- **Memory + Links — structured episode evidence.** The review shows quotes for
  explicit participants, subjects, witnesses, language and comprehension. After
  acceptance, prompt assembly rechecks source revisions and uses the verified
  labels as historical narrator evidence. Memory + Links excludes restricted
  source revisions before ranking and filters linked endpoints for the effective
  character. A synthetic SQLite scenario checks the context collector, worker
  codec and full/chunk-first packing for both block and macro output. It keeps
  a public result while withholding private speech from an uncomprehending
  witness and an absent character. The shared generation context filters source
  message IDs from history, retrieval queries, Recall hits and neighbors. Fast
  and prefetched assembly apply the same restrictions. When restrictions apply,
  summaries and unattributable prefetched strings are omitted for this request;
  stored data stays intact. Synthetic tests cover indexed and in-memory Recall
  and the Balanced mode control. Independent retellings in unrelated messages
  can still appear. Mixed-version sync of structured registries is unsupported.
- **Memory + Links — bounded follow-up.** On the custom Memory API, the app
  offers a bounded list of same-branch candidates. The model may choose one
  batch of full sources, with at most two POSTs on the follow-up path. Review
  shows the second request and the unexamined remainder; acceptance remains
  explicit. Drafts whose first request included offer cards do not authorize
  inheritance into a fork: the existing proof does not cover those cards.
  Covered by local tests with fake transport; live provider and device behavior
  have not been verified.
- **Memory + Links — invalidated event history and rebuild.** The registry
  keeps invalidated events visible separately from active events, with the
  recorded reasons. With a custom Memory API, rebuilding queues a draft from
  the current revisions of all that event's sources for explicit review. During
  review, the user can select one new event as an explicit replacement or accept
  the draft without a replacement. The registry keeps the original event with
  its invalidation reasons and shows the successors and their current status.
  This is revision history, separate from the story links used in prompts.
  Replacement history is branch-local and travels in registry sync schema 4
  and portable ZIP v17. Update all clients before syncing a registry with
  replacements. ZIPs without replacements retain their previous format.
- **Assistant — local retry staging (`e8d08f8f`).** From the originating
  Memory Books session, confirm a numbered failed consolidation package or
  its verified subset. The staged retry survives restart and stays outside
  automatic processing until separately confirmed in the native queue.
  This is separate from historical event rebuilds.
- **Exact native retry dispatch.** Native confirmation shows
  the exact custom Memory API URL and model. Only that package is sent, once,
  after rechecking ownership and sources at the transport boundary. An
  interrupted attempt never returns to automatic processing. Runtime
  verification is pending.
- **Cloud sync — registry clear preflight (`da4c24f6`).** A standalone local
  clear will not delete a live cloud registry whose downloaded manifest entry
  differs from the last accepted baseline or has no usable baseline. This
  cannot protect against a simultaneous write after the manifest download.
- **Committed — Cloud sync local status.** The `applicationData` →
  **Cloud sync local status (no remote verification)** read samples an already
  initialized owner. It returns the selected provider, local connection, operation
  phase, conflict presence and app-wide last recorded sync time (epoch
  milliseconds). An absent owner yields an unavailable result. The read does not
  initialize sync, perform a network request, disclose credentials or repair
  anything. Provider auth validity, per-event cloud presence and remote convergence
  remain unknown. Ordinary Send with a fake model transport verifies that
  catalog discovery does not sample the owner, denial blocks the read, and
  consent yields the local result without live network access. Focused reader
  tests cover passive observation, finite projection and stale refusal. Live
  providers remain unverified.
- **Committed — ordinary Raw Recall (`3ed2e01f`, `4a8f5d97`).** Preset-based Send
  separates retrieval, ranking, packing and the actual local Recall block. Recorded
  ranking facts distinguish lexical-only addition of the preceding assistant reply,
  overlap via Russian normalization, and provisional lexical admissions below the
  semantic cutoff. Per-fragment records can now explain local packing decisions
  for up to 24 candidates per run, prioritizing packed fragments and reporting
  omitted coverage. Exact positions in optional captured text are available only
  when the assembled block matches the sanitized capture. These records do not
  prove provider receipt. A separate retrieval record shows the first 16 prepared
  ranking candidates, the omitted count, and observed decisions such as semantic
  or lexical admission, cutoff rejection, and source verification rejection.
  It contains no query, excerpt text, raw score or source identifier, and does
  not link ranking positions to captured text.
  Existing call records remain readable. Older builds do not decode the new
  version of the call facts on records containing retrieval details.
  Under existing read consent, **Raw Recall evidence and captured text** can quote
  a non-truncated sanitized block only with an exact session/run/call/attempt and
  recorded position. The device-local **Settings → Advanced → Save Raw Recall text**
  toggle defaults off for protected saved connections. When on, it retains only the
  redacted Recall fragment in request history; disabling it stops future capture.
  Older/missing or ambiguously mapped captures are unavailable. Studio records
  routing counts per Main Writer, Think, individual tracker and post-processing
  attempt. The counts cover dedicated Recall blocks in the constructed request,
  without captured excerpts. Shared controller batches record aggregate routing
  per attempt; if their serialized system message changed, block survival is
  unknown. Older readers still recognize Writer routing but do not decode
  the expanded call facts for the added lanes.

## November 5, 2026 checkpoint and earlier deliveries

The historical small-slice request resumed work after WIP checkpoint `e6260978`.
The main Rewrite UI path and its 35-case authored native corpus have passing scoped
evidence. Historical permissions/results apply only to their named continuations.

The November 5 review recorded passing serial evidence for all 35 authored Rewrite
UI cases (18 unchanged + five retained Undo + 12 SQL/publication boundaries). Configuration
tests are not all green: 11 pass, then the direct-core-send protected-model-change
case fails waiting for the first model signal; fail-fast leaves later cases unrun.
This failure was recorded at `7ec24cab`. No product failure was established
by that fixture signal failure, and no device/full-plan acceptance is inferred.

The review began at `90adea16`; the Astoria WIP checkpoint was `e6260978`.
Custom Memory API custody
is verified for draft generation and Summaries, with exact native destination binding,
keyless public settings, synthetic retry/cancellation and final publication guards.
Legacy plaintext remains. At that checkpoint, one-message visibility/Undo was
blocked on cleanup/raw preservation. The seventh pipeline FIFO passes all
24 preferences-owner cases; 18 scalar CAS regressions also pass.
The earlier request authorized one release APK, then continued coding. That dev build
passed in 118.9s (159.6 MB); it was not installed or launched. OpenRouter-image custody
now passes 50 connection, 54 lifecycle and nine native model-UI cases, with bounded
review findings resolved and affected block/codec/matcher regressions passing. It
preserves custom proxies/signed assets and original/current publication guards; legacy
plaintext remains. These later changes are not in the APK. Native regex discovery passes
five new cases (26 loop cases total);
seven existing port cases are reused. Frozen-definition readiness now passes 66 cases
at ordinary base 63, with complete overflow families under the unchanged ceiling.
One idle non-vector pending-approval draft supports text-only edit/fresh retained Undo:
34 loop cases, two actual Memory handoffs and seven refreshed global-profile/compatibility
cases pass. Its own post-commit tickets prevent stale cache/Undo publication; actual
Cancel retains live Undo, and raw-token/byte/preview boundaries pass. No approval or
generation is implicit. Exact removal/fresh retained Undo of one such draft also passes
45 loop cases and one additional actual Memory handoff; seven actual base-63 profile/
compatibility cases pass. Raw element/delimiter deletion and original-array restoration
preserve unknown fields and order, while raw changes after preview refuse. Joint journal,
own commit tickets and distinct uncertain/retired facts remain required. No entry deletion
or provider cancellation is implicit. Both later draft slices are absent from the APK.
NovelAI IMAGE custody now passes 41 connection, 36 NovelAI lifecycle and five native
model/UI cases, plus 22 provider/extraction cases. The affected shared lifecycle/service/
codec corpora pass with original/current error-instruction and publication guards.
Actual scalar edits preserve hidden/private saved leaves; encoded model checks capture
the original policy before awaiting preferences. Legacy plaintext remains, and the
delivered APK excludes this later slice. Other credential families remain unfinished.

Naistera's synthetic native slice is verified: 26 connection and 26 protocol cases,
three key/scalar UI cases and the late-policy catalog-denial case. The affected 141
lifecycle, 18 character/catalog-description and 24 preferences-owner cases pass.
Original HTTP -> queued physical catalog persistence -> picker/model selection now
passes, as does late-CURRENT refusal. Unrelated auth-load summaries no longer invalidate
the selected family's sheet epoch; original ownership/CAS/privacy guards remain, with
independent review closed. Direct queued CAS and both affected Naistera scalar cases
pass; a combined run later stalled in the old NovelAI fixture and was not repeated.
This is synthetic native integration, not live/device quality. Plaintext/APK unchanged.

Local Rewrite Reject/Undo has verified direct original-repository execution and its
original-file native UI corpus; this is not exhaustive product/device UI coverage.
Seventy-seven pure readiness cases pass; accepted ordinary runtime base remains 63.
The first authorized UI diagnostic located an original snapshot-future scheduling
stall. Existing bounded join now reaches persisted Reject and same-owner HEADER Back;
cleanup closes. Earlier receipt discovery proved `completed`/`count=1`, then Undo
`unavailable`. The next two bounded diagnostics locate refusal after `observeUndo`:
the original loaded job/operation do not match the saved Reject rows. The hidden
Review's subscription resumes on HEADER Back, but its asynchronous watcher publication
was not joined before the fixture's fresh Send. One existing bounded join of that
original provider on the visible Review now yields a PASS for Review -> Astoria ->
confirmed Reject -> HEADER Back -> fresh confirmed Undo. The same mounted owner,
exact prior decision/revision, raw payload/evidence and encrypted undone journal are
asserted. No snapshot/owner replacement, new harness or product guard change occurred.
Temporary source probes were removed; the other 34 authored UI cases were not run
at that checkpoint. The November 5 review above records their later scoped evidence.
Existing NativeInputFixture evidence is reused:
a genuine Reject -> fresh Undo baseline plus 12 fault cases: delivered rollback refusal,
undelivered rollback uncertainty, SQLite commit-hook automatic rollback, retained
delivered facts without stale successor, and delivered COMMIT/outer-error uncertainty.
Both epoch and callback-only late retirement are covered. The latter had issued a
current successor; original captured authority now gates issuance, with review closed.
No additional widget success is inferred from repository evidence. That checkpoint's
single-test analysis had no errors/warnings and 12 style infos; scoped analysis of
the three changed test files during the November 5 review reported no issues.

At this checkpoint, bounded read-only specialists were connected and
verified in the original Send cycle, without extra sessions or effect authority.
The historical Memory keyless-export credential gap is fixed and verified through
synthetic DB-to-ZIP export; this is not migration or plaintext cleanup. Loaded-title
rename/conditional Undo, Chub custody, bounded recorded Studio outcomes and passive
rich text were verified slices.
Saucepan token custody is also verified, with plaintext preserved and native-device
limits explicit. Global persona/ordinary-preset selection and bounded native
diagnostic presentation are verified. Existing-identity DataCat linked-account custody
is verified with guarded approval publication and fenced first-install compatibility.
Linked/anonymous client and owner suites pass 142 distinct cases, including exact
unverified-write outcomes. Cold absent-binding history remains unknown. Twenty-eight
affected Memory catalog/session/wizard regressions pass. Constructed
Studio request/callback metrics are verified in 46 projection and 20 native runtime/
source/UI cases, with no provider-wire or token-use claim. Originating-graph regex
custody now passes 28 native/port cases. One Memory entry revision/Undo has 38 passing
cases plus the actual pushed handoff and rendered-header Back case. Desktop cloud OAuth
passes 55 synthetic cases and 35 existing diagnostic/consistency regressions.
Rout.my image custody/current error-publication guards now pass the selected native
connection, lifecycle and model-UI cases, with codec/provider regressions passing.
Other image providers and live generation are not claimed. Definition freezing passes
35 pure/native cases; its native limit remains 64. Six private FIFO preferences
regressions pass 32 cases; scoped changed-source analysis has no errors/warnings.
Only the requested APK was built; no other rebuild, live call, private data
access, application launch or push occurred.
Read-access redesign commit: `d73093fb` on
`feat/astoria-assistant` (original baseline `4f1f9d58`). Subsequent bounded UI
verification fixes are complete for the named Send/settings debts and recorded
in the follow-up repository history.
The earlier October 31 documentation audit used `1546a53f`.

### SQLite readers and reports — November 2026 delivery

The temporary Windows restart checkpoint was committed as `fead7a60`; the prior
UI-debt commit is `6f9b9476`. The user's subsequent «Продолжай» resumed the two
preserved tasks, not the complete original assistant backlog. Follow-up reader
scenario corrections and report-selection ownership changes are recorded in the
follow-up repository history.

- Eleven domains now cover the 64 registered SQLite tables through fixed logical
  readers or explicit private-infrastructure exclusions. The two added domains
  expose 15 application datasets and bounded exact-AAD reads of other encrypted
  Astoria conversations. Credentials, vectors, authority/CAS fields and source
  receipts are excluded; credential columns are not selected by API readers.
- All thirteen new-data cases passed across the bounded affected runs. Native
  source regression also passed all fourteen cases. The three formerly failing
  success flows are closed: actual retained validation is batched only inside the
  original native ROOT; long exhaustive privacy scenarios use separate runs rather
  than raising repository, capture or disclosure limits.
- Report snapshot, full exact preview, exclusions with derivative closure,
  real libsodium recipient encryption, native ciphertext save and the protected
  local CLI are integrated. Seventeen latest targeted native report checks passed,
  including the compiled standalone DPAPI/Sodium CLI and stock executor ROOT.
  Eight report-widget cases passed, including retirement during content selection
  without constructing/querying replacement provider graphs. Earlier unaffected
  crypto/ROOT and 33 save-port checks remain separate, reusable evidence.
- At this checkpoint, Android/Kotlin release built in 390.4 seconds (156.9 MB), the
  standalone CLI bundle compiled with native assets, and Windows release passed
  in 81.5 seconds. These first builds used the unconfigured recipient; following
   explicit user approval, the configured-recipient APK rebuild passed in 49.7
   seconds (156.9 MB) and Windows rebuild in 10.1 seconds. Both rebuilt clients
   contain the real public recipient; the native CLI bundle is unchanged.
  The prior checkpoint passed a Windows release build in 89.1 seconds
  and fifteen selected startup/native-ABI cases; it is historical evidence, not a
  substitute for the current distribution builds or a device launch.
- The user explicitly chose local production key creation. The compiled native
  CLI created recipient `astoria-support-20261101-62ba1e85`, keeping the private
  DPAPI file outside the repository and bundling only its public descriptor.
  No private bytes were read by the model or printed. With that recipient in the
  rebuilt clients, export is enabled; a null descriptor still refuses safely. See
  [native reports and operator CLI](ASTORIA_SUPPORT_REPORTS.md).
- Cancellation before ciphertext admission prevents report-byte transfer; Android
  selection may leave an empty document if best-effort deletion fails. Admitted
   OS I/O is not undoable. The subsequent global-preferences slice below adds a
   separate original revision/ABA owner; it is not part of the 64-table claim.

Controlled native/UI evidence is not a GUI/device launch, live-model diagnosis,
private database inspection or full-project regression certification.
The two resumed SQLite/report tasks are closed within these stated boundaries;
follow-up source, test, public-descriptor and documentation changes are recorded
in the local repository history. No push was performed.

**The assistant is integrated and enabled, but the complete original product plan
is not finished.** The November 1 request delivered a bounded implementation slice:
one global data-read consent, autonomous multi-source reading and a simpler UI.
That request did not resume the entire original backlog or authorize private runtime access,
installation or release actions. The read-access backend and simplified UI are
implemented. Native source/permission and the bounded Send/settings UI evidence
are accepted. The later explicit November 2 instruction resumes the active plan
without builds. This is still not full product or device acceptance.

## November 1 product decision

Replace per-category, per-session and per-body reading approvals with one native
consent to use application data. After enabling it, Astoria independently discovers
and reads needed sources, including several sessions. One switch revokes access.
API keys, tokens and other credential material remain excluded. The selected model
connection may be external or local; no additional per-provider consent flow is
part of this redesign. Technical source ownership, bounded projections and Stop
checks remain mandatory, not user-facing permission puzzles.

Sending a support report to the developer is a separate decision. Its exact preview
must say whether session titles/history or other personal content are included and
allow exclusion or cancellation. Read consent never authorizes export or upload.
The recipient-encrypted report/export/decoder is implemented with controlled
native/UI evidence and an explicitly provisioned public production recipient.
No unavailable preview or unconfirmed save may be presented as already created
or sent.

### Delivered access slice and limits

- The single read grant is stored in the existing encrypted global profile. New
  grant-bearing policies use strict version 3; legacy policies never automatically
  consent to application-wide reading. Normal source/model/category/recipient
  switches and mandatory source pickers are removed from the UI.
- The first configured-model Send offers consent. Declining allows ordinary chat
  and suppresses further invitations for the current app lifetime; an accepted
  grant persists independently of the conversation. Later enabling is explicit.
- Authorized source catalogs return bounded redacted labels, dates, session
  numbers and all original opaque handles on a page, rather than one manually
  selected target. Native code establishes run-local frozen scopes automatically;
  catalog and body disclosures retain encrypted provenance before actual POSTs.
- Trusted history-index preparation runs before source snapshots, with a bounded
  newest-session window and time/step budgets. It does not rewrite canonical
  history. Large or older unprepared sources may remain incomplete; this is not
  an unlimited scan or a promise that every stored row is immediately readable.
  Advanced native index diagnostics remain available separately.
- OFF retires reads immediately, including across runtimes/repositories sharing
  the same actual database owner. A failed encrypted denial write stays locally
  blocked and exposes a save retry; fresh native consent cannot resurrect an old
  run. An unsaved denial is in-process protection, not a durable guarantee after
  restarting the process or replacing the database owner.
- Credentials and secret-bearing JSON/header containers remain excluded before
  searching, slicing and transmission. Read consent grants no mutation, repair,
  backup, export, report, connection-test or upload authority.
- Theme/provider entry cards now route global-profile users to ordinary native
  settings instead of asking for hidden legacy prerequisite toggles. Historical
  nonglobal wizard composition remains compatibility code, not the normal UI.
- This policy does not implement a new local-model transport. Existing native
  model routes still require HTTPS; local HTTP endpoints and live models were not
  exercised or newly enabled by this read-access change.

## Integrated capabilities

| Capability | Current implementation and boundary |
|---|---|
| Native workspace | Desktop/mobile UI, separate conversations, encrypted local history, Send/Stop, guarded edit/delete/retry/regeneration. These are Astoria conversations, not full roleplay-session CRUD. |
| Model connection | Independent Astoria provider/model profile shared across its conversations, model catalog, native key entry and finite typed tool rounds for the supported provider protocols. |
| Context | Manual and automatic compaction with an encrypted checkpoint and the remaining conversation suffix; compaction does not delete stored history. |
| Permissions | One global encrypted application-data read consent, frozen technical source ownership, revocation and separate dangerous-action authority. Legacy exact-source/recipient policies remain compatibility-only. See [global permissions](ASTORIA_GLOBAL_PERMISSIONS.md). |
| Setup and actions | Theme/provider entries open native settings. Existing bounded UI/configuration and character/persona/lorebook/preset/Studio/Memory tools retain their original action-specific restrictions; the read grant does not enable every action. This is not arbitrary application control or a universal mutation/Undo engine. |
| Loaded roleplay title | Exact native-confirmed rename and retained conditional Undo for one selected, idle original chat owner. Absent/null/empty/text titles, unrelated data and native replacement/cascade retirement are covered. No bootstrap or full roleplay CRUD; external/untracked ABA is not certified. |
| Recorded Studio diagnosis | Finite phase/controller/call outcomes with stable attempts and opaque references; separate post-processing selection, Send/Regenerate/retry local commits, and Continue append outcomes. Native credential-backed Studio calls omit raw captures. Missing branches remain unknown. |
| Recorded Raw Recall | Ordinary preset-based Send separates lexical reranking and provisional admission from packing and optional sanitized captured text. Studio reports Recall routing counts for Main Writer, Think, individual trackers, shared tracker batches and post-processing. Neither reader attests provider receipt. |
| Passive rich replies | Native selectable headings/lists/literal code fences without links, loaders, HTML execution or actions. Current-policy projected text remains the only input. |
| Chub credentials | Dedicated guarded vault custody and native consumers; provider state has no key, logout records an empty tombstone, HTTP publication preserves original and current redaction. Legacy plaintext is retained; other credential families and native-device validation remain open. |
| Saucepan credentials | Dedicated guarded bearer-token custody, native extraction/account consumers, newest login/set/logout admission and empty tombstone. Failed storage permits no fallback; corrupt handle metadata does not hide authentication. Legacy plaintext stays; device/URL-dialog UI validation is not claimed. |
| Integrity and recovery | Bounded database/session/Collector/Ledger checks and specific repairs, conditional repair Undo, native SQLite snapshots, separate cold-start restore on Windows/Android. Restore preparation in chat is informational; it does not perform restore or restart. |
| Source navigation | Four read-only tools across eleven domains, fixed typed coverage of the 64 SQLite tables, autonomous bounded catalog/search/read after one consent, trusted bounded index preparation and encrypted catalog/body disclosure provenance before the actual model POST. Private infrastructure and non-SQLite preferences are not arbitrary raw sources. |
| Support reports | Native safe facts and optional personal commentary, full immutable preview/exclusions, separate one-use native save approval, recipient-encrypted ciphertext and a Windows DPAPI-protected local decoder. A real public recipient is provisioned; private custody remains outside the client/Git. No upload/Discord automation. |

Ordinary DirectSend uses the current Astoria conversation without a separate
recipient/prompt approval on every request. Other conversations/private source
bodies require the separate application-data grant, not inherited DirectSend
authority. Existing finite metadata tools can return bounded factual
projections to the model; they must not be described as zero data egress.

## Source navigation: current, not the old disabled checkpoint

`ASTORIA_SOURCE_NAVIGATION_EXPERIMENTAL` defaults to **true**. An explicit false
disables this composition; an enabled feature flag does not grant body access.

The exact tools are `astoria_sources_list`, `astoria_source_contents`,
`astoria_source_search` and `astoria_source_read`. Domains are game history,
ordinary presets, Studio presets, Memory, saved summaries, Ledger state, Ledger
snapshots, reconciliation, character knowledge, fixed `applicationData` datasets
and `astoriaConversation` sources. The model gets no SQL, paths, regex, grant,
mutation, report-export or index-maintenance tool.

Index preparation is not a grant. Authorized redacted catalog labels can now reach
the selected model. Navigation still requires fresh exact technical
run/source/snapshot/scope/recipient/model custody derived from native consent; Stop,
route/model changes, source mutation and ABA retire it. Retry/regeneration expose
only source tools, not the action/backup graph, and cannot replay earlier effects.

Later commits supersede the October 27–28 incomplete checkpoints:

- `395372a9`: enabled production source navigation by default.
- `a0f104cc`: separated original source ownership from approval authority.
- `4195a0b9`: batched source fences only inside the original writer-excluding ROOT
  admission; recorded validation includes source flows, native safety, engine and
  legacy compatibility. Earlier long-flow budget failures are historical.
- `3ac87c62`: newest-first local target picker, dates and safe pagination.
- `bcb40025`: compiler-target-aware SQLite exports for Windows and Android;
  `tool/sqlite3_source.c` makes manual target switching/restoration unnecessary.

Earlier tests cover genuine local preparation and native/model flows across all
nine domains. The old ordinary-preset `updated_at` SQL error, overwritten ABA
failure category and obsolete two-tool/offset protocol fixtures have been corrected.
The October audit read their code and recorded validation. The November checks
below verify the new access slice, not a rerun of every nine-domain legacy case.

## Remaining product scope

| Original stage | Disposition |
|---|---|
| Security foundation | Assistant credential/broker/redaction path is integrated. Compatibility deliberately retains legacy Drift fallback; full migration of every original secret family is not established as complete. |
| Workspace and history | Integrated, including passive headings, lists and literal code fences. Some originally proposed generation overrides remain outside the current UI. |
| Guided setup | Theme/provider entry uses ordinary native settings for global-profile users. Memory Books has a verified five-question native wizard with separately confirmed session/global plans, fresh Undo, local readiness and exact-owner Books navigation. Live/provider/device validation is not claimed. |
| Tools, skills, agents and DCP | Actual tool execution, compaction, curated diagnostic skills and bounded read-only specialist profiles in the original loop are integrated. Full structured causal diagnosis remains open. Tool rounds share the dedicated native transport and budget, not an extra model session or a streaming tool-event extension to `ChatTransport`. |
| Support reports | The bounded native facts/commentary, immutable preview/exclusions, recipient encryption, `.astreport` save and DPAPI-protected decoder slice is integrated with targeted native/UI evidence and explicit public-recipient provisioning. Physical-device/provider I/O and the richer original diagnostic product are not claimed complete. |

The Memory Books quick action is wired to the native wizard. The extended graphical
case now passes all five questions, shown session/global plans, separate native
Confirm/Undo, local readiness and the real Books interface for the selected loaded
session. The first-transition blocker was a test tapping disabled Next while an
off-viewport lazy spinner hid pending metadata work, not a production controller
defect. Dedicated stale-read and exact-owner navigation cases also pass. Original
repositories, encrypted journal and existing security assertions remain in use.

The report UI prepares an explicit preview. No file is implied before an
actual successful native save; a null/unconfigured recipient disables export.
Per-install history encryption is not report encryption for the support recipient.
The public production key/keyId was provisioned by explicit user approval through
the documented local CLI, not simulated with a demo key. Private key material
remains in the CurrentUser DPAPI file outside the repository and conversation.

The broader application-control backlog includes full roleplay session/message
operations, composite deletion and global selections/bindings, extended Memory
entry/draft/revision/index jobs, canon/rewrite actions, sync/auth/conflict actions,
regex/image/gallery operations, other imports/exports and general Undo. Some of
these features exist elsewhere in the app; that does not make them assistant tools.
Missing unsafe owner seams are deliberate refusals, not permission to bypass them.

### Delivered follow-ups — November 2026 evidence

The user resumed the remaining original-plan work in order. The completed
one-consent/SQLite/report slice above is not being implemented again.

1. **Memory catalog integration is closed.** A normal Send can invoke the exact
   confirmed local rebuild through a private, consumed native effect/source lease.
   This is not a navigation-body grant: the original model requester is retired
   before the effect, no later provider POST is admitted, and canonical book,
   drafts, settings, other sessions, vectors and entities stay unchanged. Missing
   read consent refuses before private preparation reads. Actual native cases
   cover CAS, Stop, shared-OFF, generic/OTHER-source retirement and reentrant
   TARGET mutations; the effect's own observed source fence is the only exception.
   Retry/regeneration have no catalog effect graph. The new authority boundary
   passed its bounded independent review and relevant existing regressions.
2. **Studio dependency restoration is closed.**
   `agentEnabledBeforeDependencyOff` now survives the general codec, canonical
   export/import and ordinary repository save. Tests exercise a real native agent
   toggle followed by an editor rename/settings save and re-enable, preserving
   both previously enabled and disabled dependents. Malformed restoration values
   are not coerced into booleans; existing Main Writer/CAS safeguards remain.
3. **Global saved-preferences reading is closed.** Five fixed datasets cover
   Memory, pipeline, global/Studio regex, bindings and both variable stores, using
   fifteen known keys and a separate original-store/producer revision owner.
   Actual routed writers retire readers before optimistic publication, deferred
   acquisition or queue admission, including backup/import/sync and whole-cache
   theme reloads. Failed acknowledgements or overlapping stale reloads quarantine
   affected keys; neither a successful later acknowledgement nor replacement
   provider silently renews an old lease. Readers do not run load-time migrations
   or substitute defaults for saved values. Credentials and private binding IDs
   are excluded; regex/scripts remain inert. Existing four source tools and all
   repository/disclosure/capture limits are unchanged.
4. **Memory Books wizard native/UI delivery is verified.** Five questions and three independent
   session/global store plans are implemented. Native session CAS/journal/Undo,
   global acknowledged-write safeguards and the synthetic approval-to-injection
    chain have targeted evidence, reused without rerunning unchanged work. The
    resumed root closed the first graphical Next blocker with its concrete lazy
    busy-child cause, then confirmed graphical session/global Confirm/Undo,
    readiness and opening the exact active owner's Books tab. Six held readiness
    retirement edges and one fresh-global case passed; owner ABA and wrong-session
    navigation refuse before mounting books workflows. Four ordinary MemorySheet
    search cases remain green. Scoped analysis has no errors/warnings; baseline
    informational hints remain. Windows release built successfully in 91.9s.
    Diagnostics and individually bounded extended actions follow as separate slices.

The earlier integrations are in checkpoint `e5fd03d8`; the resumed wizard delivery
was subsequently recorded in `6f4dd35a`.
The completed Memory integration
passed its targeted native cases and 27 existing mutation/effect/fence regressions;
Studio passed 44 repository/codec/toggle/control cases and scoped analysis.
The Memory+Studio Windows release checkpoint built successfully in 81.8s at
`build/windows/x64/runner/Release/Astoria.exe` (the full Release folder is needed).
The global-preferences slice then passed actual FILE/model discovery, contents,
search and issued reads for all five families, encrypted provenance before each
continuation POST, cold/malformed no-write cases, direct imports and owner/ABA/
failure retirement. Four stale-reload orderings passed, along with one actual sync
queue-admission case and 29 existing variable/settings/theme regressions. Scoped
analysis has no errors/warnings; informational hints remain. Its Windows release
build passed in 80.7s. This does not certify external processes/isolates, arbitrary
raw-plugin writers, a manual GUI/device run or a live provider.

## Evidence and supported limits

- November access-slice verification: five permission/codec cases and fourteen
  real native-file/scripted-provider source cases passed. The latter include two
  named sessions plus the current saved Studio preset in one run without picker
  or body-confirmation callbacks, eight encrypted disclosures before respective
  continuation POSTs, canonical-history preservation, credential exclusion,
  failed-OFF persistence, cross-runtime revoke/re-enable, Stop and mutation.
- Two existing native source-only retry/regeneration cases passed without adding
  the action/backup graph. These are compatibility regression cases, not live
  provider evidence or complete global-consent retry certification.
- The first-Send grant and decline UI cases now pass through repeated Sends and
  another conversation without extra read dialogs. Their former timeout was a
  test readiness error: selection publishes the new ID before the queued encrypted
  read completes. The existing real/Flutter turn driver now waits for the native
  snapshot and displayed composer to be ready; no production guard was changed.
  The earlier changed-draft-during-consent case remains passed and unchanged.
  All eight settings/access widget cases now pass: OFF during native work,
  configuration/source instability, failed persistence with explicit retry,
  one-consent grant/revoke at widths 236/360/1120 and cancellation without grants.
  The timeout was a test-zone deadlock: the cipher key FIFO retained a completed
  widget-zone Future, while a subsequent runAsync decrypt waited for a late callback
  in that unadvanced zone. The existing bounded real-turn/pump driver resolves it
  without changing the cipher, controller, production widgets or assertions.
  Narrow-panel tests scroll lazily built groups and advance layout before actual
  hit-tested gestures. Two existing desktop/mobile settings layout cases also pass,
  with current output-limit/DCP labels and the application-data control reachable.
- Scoped analysis of the assistant/source boundary reported no errors/warnings;
  remaining backend/test hints are informational. The final five UI/composer/test
  files reported no issues after explicit mounted guards and import cleanup.
  The three changed Send/settings test files also report no issues after the
  post-commit driver/readiness/scroll corrections.
  A whole-project analyzer attempt timed out and is not completed evidence.
- The earlier access-slice APK passed at 155.0 MB without manual SQLite target
   switching. The later configured reader/report/Kotlin/CLI/Windows
   builds passed; their results belong to that delivered slice, not this
  historical APK. No GUI/device launch, installation, live provider, actual user
  database or full regression suite is included. Production key creation was
  separately approved and performed through the standalone native CLI without
  reading private bytes into the model.
- At the runnable `bcb40025` checkpoint, Windows release and Android release APK
  builds passed with the same unchanged SQLite configuration; 15 targeted
  startup/native-ABI tests passed. The analyzer had zero errors/warnings and 15
  deferred infos. Kotlin Gradle migration advisories were nonblocking. These are
  checkpoint results, not fresh results for the current HEAD or full assistant.
- Native/model/UI validation uses declared synthetic fixtures and scripted
  providers. It establishes controlled integration behavior, not the quality of
  a live model's autonomous tool selection or exact diagnosis of the old screenshot.
- SQLite VM progress callbacks and chunk checks provide bounded best-effort work,
  not a hard deadline during overflow-page/OS I/O. Do not promise absolute Stop or
  physical-disk latency guarantees.
- Android snapshots are app-private, not a portable external backup export. Android
  restore/Keystore/VFS/launcher runtime evidence is still absent; iOS recovery is
  not implemented. The Windows close-result `busy` versus `unsupported`
  classification remains a recorded evidence question, not proof of lost exclusion.
- Accepted restore scope is logical committed SQLite state. Corrupt/unopenable
  target headers, exact main/WAL/SHM bytes, power-loss atomicity and missing vault
  key recovery are not supported guarantees.
- Reuse accepted unchanged evidence. Resume only a named delivery slice; this
  bounded redesign does not reopen all old gates or create a new full-suite
  certification project.

## First native diagnostic path — November 2026 evidence

The November 2 root continuation added five immutable diagnostic checklists and
deterministic observations over already-admitted native metadata. They introduce
no new tools, permissions, model calls, probes or effects. Observation counts,
configured credentials and canon assembly are not proofs of causal diagnosis,
credential validity or narrative truth; these helpers are not specialist agents.
Model/local help/report UI wording was aligned with global read consent,
connected preferences and the existing encrypted report preview/save flow.

Seventeen pure diagnostic cases plus one local-help and one existing native
regeneration case pass. Four native UI cases now pass actual Send/read/correlated
continuation/durable answer, DCP duplicates, provider-prose rejection and native
Stop (23 distinct relevant cases). Scoped analysis has no errors/warnings; the
two changed tests report no issues. The old timeout was a tap before the native
input-button rebuild; a subsequent unavailable tool was an incompatible legacy
embedding seed. Only fixture timing and original-native synthetic target setup
were corrected, with all assertions, original owners and budgets retained.
The committed checkpoint is `6f4dd35a`. This first slice did not cover live model
quality or full causal diagnosis; later slices added bounded native actions and
credential custody.

### Linked recorded failures and requested Windows build

The existing `requestDiagnostics` source supplies one complete finite-column
failure observation and a run-local request reference only for exactly one
session/run/call/attempt match. Missing/duplicate captures do not yield a guessed
link. Recorded HTTP/timeout/parser outcomes are facts about that saved event, not
proof of credential validity or root cause. Current redaction, original ownership,
source budgets and separate action/report approvals remain unchanged; no new tool,
schema, permission or probe was added.

Sixteen new cases pass, including the actual five-POST native Send/source-read/
encrypted-answer path. Twelve affected first-slice cases were refreshed, not
counted again. The latest selected run passed 28 cases plus one existing saved-
data/truncated-capture/privacy regression. Scoped analysis has no errors/warnings;
13 existing navigation infos remain. The two corrected test files report no issues.

The requested Windows release build passed in 76.3s. Run
`build/windows/x64/runner/Release/Astoria.exe` with the full Release directory.
It is the default **dev** channel. The running Debug was left untouched; no agent
launch, installation, process kill, live call, private-data access or push occurred.
Those updates were local at that historical delivery; subsequent commits incorporated
source changes. Its bounded diagnostic delivery and build are not whole-plan
completion or a claim about today's dirty files/artifacts.

### Saved Studio block validation

The real `StudioPresetCodec`/`StudioPresetValidator` now supplies a complete
native Studio settings unit. Existing validation behavior/messages are preserved,
with finite rule codes added. The unit exposes counts, bounded coded issues and
unambiguous block-array positions, not private IDs/content or authored diagnostic
prose. Original strict shape, source/current-owner/redaction/ROOT fences remain;
ordinary presets with the same ID do not receive a Studio validation result.

This is saved codec/block-rule validation only, not runtime normalization, full
agent-graph/required-controller execution, historical prompts/phases, connection
validity or narrative semantics. It does not rewrite the preset or grant repairs.
Recovery warnings, truncated issue lists and missing checks remain explicit.

Twelve new cases pass (seven pure, four native FILE/source, one native five-POST
UI path); nine existing validator and eight affected advice cases pass as
regressions. Scoped analysis has no errors/warnings, with one unchanged navigation
info; the corrected new test reports no issues. Source/evidence updates were local
at that historical delivery. Its Windows release build passed in **84.1s** with Studio
validation included, superseding the pre-Studio 76.3s output. Default dev channel,
full Release folder required. The running Debug was not stopped or launched.
The user explicitly resumed coding after that pause, not an application launch.
The following topology slice is newer than the 84.1s build; no new build was run.

### Saved Studio agent topology

A separate complete native settings unit now uses the real phase splitter and
ontology-declared requirements on enabled, ordered codec agents. It reports finite
observations for Think without Main Writer, codec suppression, conflicting saved
identity/toggles, unavailable declared prerequisites, disabled locked controllers,
order/writer ambiguity and actual legacy final fallback. Original array positions
replace private IDs; saved presets and vaults are not changed, controllers are not
executed. The existing block-validation unit remains independently redacted.

Thirteen new cases pass (ten pure, two native FILE/source, one five-POST native UI)
plus thirteen refreshed Studio/advice regressions: selected run 26/26. New inference
warning/style hints were corrected; scoped analysis has no errors/warnings, and
the three corrected files report no issues. No source tool, permission, shape/
owner/Stop/redaction fence, runtime behavior or quota was weakened.

The scope is current saved topology only, not actual controller outcomes/retries,
full graph/runtime/auxiliary lanes, historical evidence or connection validity.
The topology delivery was subsequently recorded in `d56d506a`; it did not cover
runtime/history checks, extended actions or credential migration.

## Plan and history pointers

The old session handoff was folded into this status and the remaining product
plan. The full November 5 record, including bounded test/fixture details,
historical build timings and the November 3–4 prompt-saturation case, is preserved
in Git: `git show 7ec24cab:docs/ASTORIA_ASSISTANT_HANDOFF.md`. In that case the
repeated terms appeared across several prompt layers; exact historical channel
attribution and post-repair vector eligibility were not established in the review.

The original design and detailed journals are local ignored artifacts:

- `docs/untracked/ASTORIA_ASSISTANT_PLAN.md`
- `.slim/deepwork/astoria-assistant/progress.md`
- `.slim/deepwork/astoria-app-control/progress.md`
- `.slim/deepwork/astoria-source-navigation-cleanroom/progress.md`

These artifacts are archived design/evidence, not a second active plan. Their
old granular permissions, prompt/recipient approvals, transport proposals, report
format, pending executors and build hashes are not current task state. The active
tracked plan explicitly distinguishes superseded design from remaining product
scope. This repository summary distinguishes remaining
implementation, changed design and missing runtime evidence; no completion
percentage or whole-product acceptance is claimed.

Exception: `docs/untracked/MEMORY_CONSOLIDATION_PLAN.md` is pending local planning
context, not an archived Astoria executor journal. Read it when present as directed
by `AGENTS.md`; it grants no implementation authority.
