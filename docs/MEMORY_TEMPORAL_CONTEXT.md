# Historical memory context

> Roadmap decision (2026-09-18): runtime source policing was reduced because
> historical source edits have low expected ROI. Automatic repair/maintenance,
> source-status badges, and history-browser UI are frozen. The revised planning
> document is
> `docs/untracked/TEMPORAL_MEMORY_EDITING_DESIGN.md` (local, gitignored).

Memory Books describe episodes at their source story time. Current Ledger and
Character Knowledge describe the applicable state at the generation boundary.
An NPC being alive in an earlier episode and dead later is chronology, not a
reason to rewrite the episode.

## Prompt and budget contract

- Both dedicated Memory Book blocks and memory macros contain the historical
  interpretation contract and the request's current story point.
- Each selected entry includes its existing `ledgerRange`, or an explicit
  unknown-time marker. Partial current clocks preserve only known components;
  device time and entry creation time are not substitutes.
- Raw Recall receives the same historical framing. Its text retains the
  distinction between dialogue, beliefs, and objective events.
- A shared packer measures the expanded Memory Book block, including headings
  and any summary excerpt. It repacks excerpts and removes the lowest-scoring
  remaining items until a positive memory budget fits. The legacy first-entry
  fallback cannot bypass that final cap. Null and zero budgets remain uncapped.
- Temporal headings are formatted at injection time, not written into memory
  bodies or embedding payloads.

## Character knowledge in Memory + Links

An explicit Memory + Links viewpoint selects one NPC in either mode. With
the field blank, ordinary chat uses the card name, even after a Studio turn
in the same session. Only Studio uses automatic scene selection. Its
effective Ledger scene at the requested turn supplies
`scene.present_entities`. With no participants, use the card name. With
multiple participants, require evidence for all of them unless the nonempty
focus fields (`scene.focus_npc`, `scene.focus_entity`, `scene.speaker`,
`scene.pov`) agree on one present participant. Stock Ledger uses
`scene.focus_npc` for a single clearly established viewpoint at scene end.
Treat an ambiguous exchange as a group scene. Neither the order of names nor
the previous focus establishes whose perspective applies. A name entered in
Memory Book settings overrides automatic selection for this chat until cleared.

The next generation reads the committed scene. It cannot predict a switch of
speaker inside an as-yet unwritten response. Regenerating a past turn uses the
scene before that turn, not a focus established later in the conversation.

Apply two independent checks: did the source exist at this point in the
story, and could the current viewpoint know it? A change of viewpoint cannot
move the story boundary. Do not infer understanding from the list of people
in the room or combine the knowledge of everyone on a narrator card.

For example, Alice tells Bob a code in Elvish. Karl witnesses it without
understanding. A courier then arrives. With explicit comprehension recorded
for Bob, his prompt can include the code. Karl's prompt can include the
courier's arrival but must omit the restricted source message, even when
Recall would include it as a neighbor. When both events are stored in one
indivisible Memory Book entry, omit the mixed entry for Karl. A separately
approved public entry can still be selected.

These decisions apply to the prompt projection. Keep the full transcript for
source verification. A summary without claim-level sources cannot be safely
split, so omit it when restrictions apply. This does not detect independent
retellings in unrelated sources or control what a model guesses.

### Resolving conflicting knowledge

Memory records how an episode was experienced. Ledger tracks a character's
current state, including beliefs that may be wrong. Resolve access once for
the selected viewpoint and story boundary before rendering either account.
Keep provenance checks on the complete, unfiltered history.

| Evidence | Expected prompt behavior |
| --- | --- |
| Karl did not understand the exchange; a Ledger fact credits him with its contents from that same source | Withhold the fact along with the restricted exchange. |
| Bob explains it to Karl in a later, independent turn | Allow the new account from that turn onward. Keep the original exchange restricted. |
| A later correction changes Karl's belief | Use the applicable Ledger state. Do not rewrite the historical episode or present a belief as narrator truth. |
| Two records use similar words but have different owners, sources or qualifications | Preserve the distinction. Text similarity alone proves neither duplication nor access. |

### What the shared projection can prove

In Memory + Links, the prompt projection checks Ledger facts against the
selected message, swipe and agent swipe. Private knowledge requires a single
matching owner. A group does not inherit each member's private facts. Ledger
trackers with a recorded source and the transitions that depend on denied
facts or tracker keys are filtered before packing. Manual canon controls and
legacy state without a source anchor cannot be attributed to a hidden episode.

Deduplication requires an observed or confirmed fact actually packed into the
prompt, identical text and one matching source with both swipe IDs. Preserve
the episode's time, links and other annotations. If the Ledger fact misses
the budget, keep the eligible Memory account. A heard claim is not proof.

## Regeneration boundary

When a regeneration target is supplied, the durable session determines the
ordered prefix before that target, including the selected swipe and agent swipe.

- Ledger uses the nearest committed snapshot matching a selected prefix anchor,
  with the initial game clock as the bootstrap fallback. Live manual controls
  and the present-day clock are not used as historical state.
- Card state uses the surviving session canon checkpoint and immutable character
  revision. Session lorebook revisions are resolved against that checkpoint.
  An ambiguous historical card lineage without a mappable baseline is rejected.
- Knowledge is reconstructed in memory: later reconciliation effects and
  cleanup are unwound, and facts superseded only by later sources can become
  eligible again. These reads do not modify current database state.
- Memory candidates must have nonempty source message IDs wholly inside the
  prefix. Unanchored legacy entries are omitted from historical retrieval.
- Raw Recall filters sources before ranking and compares stored text fingerprints
  with the selected source text. Missing, hidden, edited, or changed-swipe source
  text cannot reuse an old embedded excerpt.
- The unversioned session summary and entity index are omitted for historical
  generation. User configuration, extension instructions, and macro variables
  remain current configuration; this is not a snapshot of all application inputs.

## Immutable text revisions

- Entries carry an append-only list of text snapshots and an `activeRevisionId`.
  The current title, body, keys, paragraph offsets, and source-time label must
  match the final snapshot. Retrieval omits inconsistent projections.
- Old entries receive a synthetic first revision without changing their text.
  JSON export/import and chat branches preserve existing snapshots.
- Each snapshot records its source IDs/manifest, author, reason, creation time,
  and reviewer metadata where applicable. Source invalidation and swipe-index
  maintenance affect current eligibility, not the evidence stored in old snapshots.
- Manual edits use an atomic expected-entry check. A stale editor cannot replace
  newer content. Generic book saves also preserve the existing history and append
  changed text; they cannot replace an existing snapshot.
- Restoring a revision appends a new reviewed snapshot, even when its text matches
  the current body. It does not move the active pointer backwards. Restoration
  copies text only and cannot reactivate invalidated source evidence.
- The existing editor saves revisions automatically. Revision restoration is
  available through the repository/controller API; a history-browser UI remains
  separate. Explicit entry deletion retains its existing deletion semantics.

## Boundaries of this increment

The temporal increment adds framing and reads existing historical evidence.
Generated and approved summaries retain per-message source manifests, including
swipe and content fingerprints. Generation keeps cancellation and operation
ownership checks, while approval atomically verifies the expected draft; neither
path repeatedly rescans old source text. Historical regeneration validates its
bounded source prefix, and Raw Recall validates the exact stored text it reuses.

Ordinary forward retrieval does not repeatedly hash old chat messages. Before a
prepared request is sent, it only verifies that the exact selected MemoryBook
entries remain active and unchanged; this is an asynchronous ownership guard,
not historical source policing. Records already durably invalidated by message
or swipe deletion remain auditable and excluded from retrieval. Legacy entries
without a manifest retain normal non-historical compatibility behavior. A
manifest proves source identity and content, not that the summary itself is
semantically correct.

Typed occurrence ranges and character audience ACLs are still separate work.

Scene detection, automatic continuity digests, and a provider-wide request budget
manager remain separate work. The memory cap here is measured using the existing
token estimator, not provider billing tokens.

Manual consolidation is also separate planned work. One explicit run may inspect
at most 10 sequential active entries, produce a reviewable draft, and apply only
with an immutable before/after snapshot that supports rollback and branch-safe
copying. No consolidation model call or automatic trigger is part of this branch.

## Forks and generated Memory Book text

A message manifest identifies the source messages, but cannot date prose added
by an editor. For historical selection and new forks, the app verifies that the
active revision still matches the approved output, including keywords, of a
request built from the stamped transcript and a built-in template. Studio
Ledger applies the same check to inherited entries and to Memory Book context
on a manual rerun of the latest turn. Ordinary Ledger generation refuses older
turns and regeneration because that path has no verified predecessor state;
historical reconciliation has its own path. Custom input and older records
without that evidence remain usable in ordinary Memory Book review. New forks
omit unproven entries and reset unproven drafts so they can be generated again.

Accepted events and their links can be copied only if the evidence for the
whole consolidation request, including uncited inputs, fits the child transcript.
This check governs inheritance; the evidence does not prove that the model's
interpretation is correct. A historical cutoff does not invalidate the live
registry.

## Verification

Regression coverage includes partial and unknown clocks, historical beliefs,
alive-then/dead-now framing, all three packing modes, tiny budgets, memory macro
placement, Raw Recall source edits, historical card and lorebook checkpoints,
future fact supersession, reconciliation cleanup, request-prefix collection,
legacy revision migration, immutable history, stale editor rejection, and
restoration as a new revision. Focused fork tests cover edited and uncited
future text, and Ledger tests cover manual reruns and refusal of historical
turn generation.
Missing-endpoint recovery cannot backfill a historical turn through a manual
rerun; it reports the same limitation.
