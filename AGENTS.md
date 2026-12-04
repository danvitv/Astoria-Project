See [`CLAUDE.md`](./CLAUDE.md) for the project conventions, and
[`docs/WORKFLOW.md`](./docs/WORKFLOW.md) for branching and PR rules.

Subagents, delegation, and parallel agent work are explicitly authorized for
this project without separate approval. Keep delegated work within the user's
request and project rules; delegation does not expand permissions or authorize
otherwise restricted actions. See the delegation guidance in `CLAUDE.md`.

## Delivery scope

The Astoria Assistant branch targets a usable private dev preview. Do not restart
accepted work or expand the remaining backlog unless the maintainer asks for a
specific slice.

### Memory consolidation

- The ordinary Memory + Links path is implemented through review-ready drafts:
  durable jobs, app-scoped automatic execution and startup/resume recovery,
  shared model-budget planning, initial-scan backup, compact status/review UI,
  explicit acceptance, source-currentness fences and temporal safeguards.
- The automatic-flow checkpoint was `80148c05`. Its follow-ups added queue
  cancellation/status handling and scene-time / Ledger anti-transfer safeguards.
  The November 11 checkpoint recorded focused tests, scoped analysis and race review.
- This is locally delivery-ready, not device/provider quality proof. A live scan
  confirmed the worker and safety fences and exposed a v2 prompt/allocation bug:
  the response schema was underspecified and event IDs were not bound to their
  allocated sources. Both are now corrected, including collision-safe retry packs,
  but live provider re-validation remains pending. Failed v2 parser calls now keep
  a local-only diagnostic envelope with the exact request, raw response and parser
  error; the queue can copy it explicitly and warns that it contains private Memory
  Book text. AVD and a complete real-device scenario remain unrun; do not restart
  AVD implicitly.
- Accepted event-registry sync (`b429029e`), post-sync consolidation reconciliation
  (`d2d823f3`) and the improved Russian key matcher (`0575300f`) are implemented.
  Cross-branch lineage, structured witness/language semantics and richer revision
  history remain later work. Read `docs/untracked/MEMORY_CONSOLIDATION_PLAN.md`
  when present as local planning context; it does not authorize implementation.

### Astoria Assistant

- The assistant is integrated, enabled and usable for a dev preview. Its native
  workspace, provider/model flow, guarded tool loop, one-switch application-data
  read consent, source navigation, Memory Books wizard, selected diagnostics,
  bounded app-control actions and encrypted support-report flow are implemented.
- The complete original product plan is not finished. Remaining scope includes
  broader application control, richer causal diagnostics, unfinished credential
  migration/legacy plaintext cleanup, and live provider/device validation.
- [Assistant status](docs/ASTORIA_ASSISTANT_STATUS.md) tracks delivered capabilities,
  verification limits and any explicitly marked working-tree work. The
  [assistant plan](docs/ASTORIA_ASSISTANT_PLAN.md) tracks remaining product scope.

### Preview and distribution boundary

- Windows and Android may be built locally, and the manual `Build (Branch)`
  workflow may build an unsigned iOS artifact. These are dev-channel builds.
- Do not distribute binaries to testers or enable Drive/Discord/Telegram delivery
  without an explicit maintainer request and the required platform notices,
  signing and runtime validation. Workflow artifacts are not evidence of release
  rights, installation or runtime acceptance.
