# Astoria workflow

Git, branching, checks and build distribution for the public AGPL-3.0
`danvitv/Astoria-Project` repository. The Git history of the Glaze-derived
project is intentionally preserved here. `origin` points to this
repository. Never open a PR against or push Astoria work to `hydall/Glaze`,
`danvitv/Glaze`, or the separate
`danvitv/Astoria-Project-Release` repository.

## Branches

| Branch | Build channel | Purpose |
|---|---|---|
| `master` | `stable` | Default branch and tested stable source |
| `dev` | `dev` | Current development and dev-channel builds |
| `feat/*`, `fix/*` | `dev` when built by CI | Optional isolated work based on `dev` |

When asked to work directly on `dev`, verify the branch and push only to
`origin/dev` after appropriate checks. Otherwise start an isolated branch from
`origin/dev` and open any PR **in Astoria**, with base `dev`. Do not base new
Astoria work on the leftover local `nightly`/`stable` branches from the Glaze
history. Preserve authorship and existing history; do not force-push shared
branches. Regenerate after editing a Freezed/Drift model with
`dart run build_runner build`.

Promote a tested `dev` revision to `master` only when the maintainer requests
it. Updating `master` or building from it does not by itself publish a binary
release. Binary distribution requires a separate maintainer decision plus the
applicable third-party notices, platform signing and runtime validation.

## Checks

[PR CI](../.github/workflows/ci.yml) runs on PRs targeting `dev`, `main`, or `master` (and may
also be triggered manually). It runs `flutter analyze` (only analyzer errors
are fatal), the Flutter tests, the DB migration suite separately, the WebView
render suite, and the bug-triage tests. Direct pushes to `dev` do **not**
automatically trigger PR CI; check the affected code locally or run CI
manually. Record which checks actually ran. Do not commit `.env`, OAuth
credentials, signing keys or local user data.

Before a full local Flutter test run, regenerate ignored outputs when missing
or when their inputs changed:

```powershell
dart run build_runner build --delete-conflicting-outputs
dart run easy_localization:generate -S assets/translations -s en.json -f keys -o locale_keys.g.dart
flutter test --reporter expanded
```

On Windows, use a physical scratch directory for `TEMP` and `TMP` if the usual
temporary path goes through a junction. Restore tests pin filesystem ancestors
and deliberately refuse reparse points. Run in a foreground terminal for live
failure output and `Ctrl+C` cancellation.

For WebView rendering tests, see the [test README](../test/webview_js/README.md)
and the [rendering rules](rules/message-rendering.md). `flutter run` is
interactive and belongs in a user terminal; see [project conventions](../CLAUDE.md).

## Build distribution

Start [**Build (Branch)**](../.github/workflows/build-branch.yml) from GitHub
Actions with **Use workflow from: dev**, selecting the platforms needed. It
uploads workflow artifacts with 90-day retention; it does not create a public
GitHub Release. The optional Discord announcement links directly to the Actions
run and does not copy builds through Google Drive. Downloading artifacts may
require signing in to GitHub. CI supplies `.env` from repository Actions
secrets. See [build channels](RELEASE_CHANNELS.md) and [Windows and OAuth
setup](ASTORIA_WINDOWS_DEV.md) for channel identities, data paths and Google
OAuth client selection. Verify Android
and Windows builds on actual devices before promoting a release; iOS builds are
currently unsigned and require an Apple signing or re-signing setup before
installation.

[**Build Release (Artifacts only)**](../.github/workflows/build-release.yml)
also only uploads 90-day workflow artifacts. Its GitHub Release job and the old
Telegram delivery jobs are disabled; its optional Discord announcement links to
the workflow artifacts. There are no permanent public binaries yet. The
separate `danvitv/Astoria-Project-Release` repository currently hosts the
README, logo and Our Picks feed; the app source and history live here.

Do not turn on automatic public binary distribution by repointing the old
same-repository release job. Establish dependency notices, destination
credentials, signing, runtime validation and a public release process first.
For the [private dev preview](../AGENTS.md#preview-and-distribution-boundary),
use local Windows/Android builds or an unsigned iOS artifact from **Build
(Branch)**. Uncheck **Post GitHub Actions artifact link to Discord**: it
defaults to on. Leave delivery off. Distribution requires an explicit
maintainer request, applicable notices, platform signing and runtime validation.
