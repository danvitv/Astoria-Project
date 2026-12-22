# Astoria Assistant — remaining product work

The Astoria Assistant branch targets a usable private dev preview. This plan tracks
remaining product scope; it does not authorize implementation, access to user data,
builds, launches, or distribution. See [implementation status](ASTORIA_ASSISTANT_STATUS.md)
for the committed baseline, working-tree work and dated evidence.

## Product and authority boundaries

- Astoria is a native Dart assistant separate from roleplay and the WebView. It
  explains the app, helps configure it, diagnoses from application evidence,
  offers supported repairs and helps prepare separately approved reports.
- [One encrypted application-data consent](ASTORIA_GLOBAL_PERMISSIONS.md) permits
  autonomous bounded reading with the chosen model across supported sources;
  DirectSend of the current Astoria conversation does not repeat prompt/recipient
  approval. OFF retires prior reads even after re-enable. Preserve original
  run/database/source/model ownership, Stop, CAS/ABA, frozen scopes, encrypted
  provenance and ROOT admission.
- Only connected typed tools are capabilities. No raw SQL, arbitrary preference
  keys, paths, shell, credentials or prose-driven execution. Keep ordinary and
  Studio presets separate. A saved definition does not prove a historical prompt;
  drafts are not approved Memory; database health and canon assembly are not
  narrative truth.
- Reading grants no mutation, connection probe, backup/export, restore or upload.
  Retain exact native confirmations and conflict-safe conditional Undo where
  supported. Retry/regeneration stay source-only. The [report workflow](ASTORIA_SUPPORT_REPORTS.md)
  keeps immutable exact preview, dependent exclusions and one-use native save approval.
- Specialist profiles share the original native loop and its eight rounds,
  32 tool calls per session, eight calls per turn and time/payload bounds. Do not
  add a second model session or a `ChatTransport` tool-event rewrite. DCP retains
  stored history and provenance; content and tool results are evidence, not grants.

## 1. Evidence-grounded diagnostics

- Build on the existing connected-read → evidence → answer path. Keep observations
  and their precise references, hypotheses, missing/truncated/evicted evidence,
  alternatives and the next safe check distinct from proposed and completed effects.
  Finite assessments can mark particular linked symptoms as probable causes; full
  causal diagnosis and richer offline diagnostic/report presentation remain open.
- Use actual recorded events for historical behavior. Studio saved validation,
  saved topology, execution/transport, response selection, local persistence and
  UI or cloud state describe different things. Do not bypass required trackers.
  The recorded Studio runtime reader now distinguishes a whole-batch retry
  after missing or invalid required tracker results from transport failure and
  final exhaustion. The retry decision belongs to the rejected run/call/attempt;
  it does not retain result text or establish why the reply was unusable. Ordinary
  Astoria Send now explains that decision alongside the exact retained observation.
  When both records are read, the native report uses the exact phase reference
  to link the retry with the recorded pre-generation outcome. The phase link
  cannot identify which batch or attempt determined that outcome.
  The run summary groups independently read Studio events under a
  per-Send reference. It distinguishes recorded pre-generation, batch retry,
  Writer, post-processing selection and local save outcomes; absent stages
  stay unconfirmed. Post-processing selection does not imply a local save.
  When admitted evidence shows a blocked post-processing step, a rejected
  write, or Writer completion without a write outcome read for that run,
  the diagnostic summary names the next check and cites the triggering event.
  The separately approved support report includes finite Studio outcomes under
  report-local event numbers, without linking runs or including request bodies.
  Stop during Studio Continue records its separate local partial-save outcome
  when the original Writer call can be identified. Verification is deferred.
  Broader pipeline/controller coverage and live provider/device validation remain open.
- Maintain the native ordinary/Studio macro and insertion catalog as runtime
  syntax, prerequisites and routing change. Verify changed advice through the
  original Send loop; configured expansions are distinct from captured expansions.
- Use existing specialist profiles and typed readers. Add new reads only for a
  named missing evidence seam. Deterministic annotations are not specialist agents
  and cannot authorize effects.

### Diagnosing a character response

Start with the selected response and variant. For a question like “Why did
Karl mention the code?”, use only evidence linked to that generation:

1. Identify the generation mode first. Ordinary generation has no Ledger.
   Do not treat absent Ledger data as a fault or suggest checking scene focus
   for an ordinary reply. Check which viewpoint policy was recorded. A current Ledger preview or a
   later change to the Memory Book cannot establish the earlier viewpoint.
2. Distinguish source filtering from ranking, budget trimming and duplicate
   removal. An exclusion count does not identify a particular secret. A
   duplicate omitted from Memory may still be present in Ledger.
3. Check Recall against the same request. A retrieval match alone does not
   establish inclusion. A verified fragment establishes text at that location,
   not why the model used it. Another retelling or an inference remains possible.
4. Cite each observation and identify the smallest missing check. When a
   historical record is unavailable, do not reconstruct it from current settings.
   Keep ordinary capture permissions separate from Studio routing evidence.

### Diagnosing one Memory Book entry

For “Why was this memory missing?”, identify the requested response variant
and match the entry revision to evidence retained for that call. A matching
title, current position in the book or a similar passage is insufficient.

- Distinguish a viewpoint restriction from a source already present in the
  history window. The latter can remove a redundant insertion while leaving
  the underlying message visible.
- Attribute budget pressure to an individual entry only if its own decision
  says so. An overall trim flag and an absent entry do not establish that link.
- An entry packed into Studio's prepared context does not prove delivery to
  every agent. In ordinary chat, use only ordinary evidence; the no-preset
  route can explain a missing block without making an entry-level decision.
- If the revision no longer matches or the retained sample omits the entry,
  report the gap. Do not suggest increasing the budget on that basis alone.

## 2. Memory and sync integration gaps

Build on the accepted event-registry, consolidation-job, sync and Recall owners.
Memory + Links can attach reviewed episode evidence for participants, subjects,
witnesses, language and explicit understanding. Memory + Links filters structured
episodes for the effective character before ranking. Speech requires explicit
understanding; witness status alone does not grant it. Prompt assembly also
excludes the restricted source messages from history and Recall, and omits
unattributable summaries for restricted requests. Independent retellings
in unrelated messages are outside this source-based filter. Live
model validation remains open. Follow the [cloud upgrade procedure](CLOUD_SYNC_PAYLOADS.md#compatibility-and-deployment)
before syncing a registry with structured events or replacement history. A
standalone clear now refuses a cloud entry without a matching accepted manifest
baseline. Dropbox publishes the manifest against its recorded revision and
stages changed registries under unique paths. Queued clears retain their exact
operation identity for retries. Drive lacks conditional publication; pushes
with real registry history remain blocked. Live provider verification is open.

On a custom Memory API connection, Memory + Links consolidation can request one
additional batch of full Memory Book sources from the current branch per
package attempt. The app defines the eligible candidates; the model selects
from that list. Review shows when a second request was sent and how many
related candidates remained unexamined. Acceptance stays explicit.

Local reads describe saved queue state, coverage, merge policy and finite recorded
Recall facts within the limits in [status](ASTORIA_ASSISTANT_STATUS.md#memory-and-sync-evidence).
Local queue state does not prove worker liveness or sync causation; local counts,
timestamps and manifests do not prove complete remote convergence.

Ordinary native Send now has synthetic SQLite and fake-transport verification
for the Memory queue, accepted registry and local cloud status. The status read
uses the existing Source4 definitions and does not initialize the sync owner,
probe auth or trigger repair. Separately confirmed
repair/retry needs an exact native owner seam. Keep collision-safe identities,
timestamp units, source-currentness and existing secret exclusions intact.

Memory fork chronology and sync ownership are covered in
[Memory temporal context](MEMORY_TEMPORAL_CONTEXT.md#forks-and-generated-memory-book-text)
and [cloud sync payloads](CLOUD_SYNC_PAYLOADS.md#chat-deletion-restoration-and-missing-journals).
Accepted-event replacement history is implemented. The character filter matches
exact names ignoring case and outer whitespace. With no manual override,
ordinary Memory + Links uses the card name. Studio follows the effective Ledger scene, requiring common knowledge
when multiple participants have no unique focus. See [viewpoint selection](MEMORY_TEMPORAL_CONTEXT.md#character-knowledge-in-memory--links).
Alias resolution remains unsupported.

Ordinary preset-based Send records bounded ranking and packing decisions. Ranking
details cover a prefix of prepared candidates, with ordinal positions and reasons
but no source identities. The reader links packed fragments to exact positions
only in an unchanged, opted-in capture. Studio records dedicated Recall routing
for Main Writer, Think, individual trackers, shared controller batches and
post-processing calls. Retrieval-to-text attribution and provider/device verification
remain open. Never reconstruct missing historical data from current settings or
extend ordinary captured-text access to Studio requests.

## 3. Extended actions and conditional Undo

Remaining scope includes broader roleplay session/message operations, composite
deletions, additional global selections and bindings, extended Memory operations,
canon/rewrite, sync/auth/conflicts, regex/image/gallery and imports/exports.
Features available elsewhere in the app do not automatically become assistant tools.

Choose one operation with its original owner, precise effects, confirmation and
fresh conflict-safe Undo where feasible. For a numbered failed consolidation
package, the Assistant can stage a local retry from the originating Memory
Books session. Starting its processing requires a separate confirmation in
the native queue, naming the custom Memory API URL and model. The native retry
sends only the confirmed package; its result still requires review.
Historical event rebuilds remain a native operation.
The bounded one-message visibility action uses the loaded chat owner, exact
native confirmation and conditional Undo. It refuses ambiguous or legacy rows
and sessions with reconciliation history, rewrite proposals or canon checkpoints.
Broader hiding stays native until its Collector and canon effects can be
rolled back together. Do not substitute raw flag writes or partial Undo.
Preserve the 64-definition ceiling with complete task-family selection or complete Source4 fallback when
necessary; never truncate a required family or spend a slot for a read already
covered by Source4.

## 4. Credential custody and other open scope

Audit only the family under migration. Preserve native custody, exact destinations,
consumer/reference behavior, keyless backups, and guarded recovery. Custom OpenAI
and Gemini Image keys use the native vault and are bound to exact HTTPS routes.
Explicit key replacement or clearing prevents automatic legacy re-import across
vault resets. Runtime verification is pending. Remaining scope
includes API/embedding, other image providers, legacy custom Memory containers and
executable parameters, and remaining catalog/browser families. Compatibility paths
can retain legacy plaintext; cleanup and conflicting-backup adoption are separate
policy decisions. Do not inspect operator or user credentials.

Some roleplay generation overrides and richer diagnostics remain backlog. Encrypted
support reply/import and automated delivery were optional historical proposals;
there is no current implementation commitment for them.

## Verification

Use the existing synthetic native and provider fixtures for finite affected checks;
separate end-to-end app integration from DTO checks and live/device quality. Run
Flutter checks serially. If a fixture failure survives two focused corrections,
preserve assertions and report the blocker. Reuse unchanged evidence. The local
`docs/untracked/MEMORY_CONSOLIDATION_PLAN.md`, when present, is planning context,
not an implementation instruction. Earlier assistant design and phase journals are
historical evidence, not parallel plans.
