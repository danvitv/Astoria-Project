# Astoria build channels

The public source repository uses `master` as its default stable branch and
`dev` for ongoing development. Both manual build workflows derive
`BUILD_CHANNEL` from the selected branch and pass it to Flutter and the native
Android/iOS build steps:

| Branch | Channel | Android applicationId | iOS bundle ID | Windows data folder | Drive root |
|---|---|---|---|---|---|
| `master` (also `main` if selected) | `stable` | `app.astoria.flutter` | `com.danvitv.astoria` | `Astoria` | `Astoria` |
| `dev` | `dev` | `app.astoria.flutter.dev` | `com.danvitv.astoria.dev` | `Astoria-dev` | `Astoria-dev` |
| feature / other working branch | `dev` | `app.astoria.flutter.dev` | `com.danvitv.astoria.dev` | `Astoria-dev` | `Astoria-dev` |

A local Flutter build without `--dart-define=BUILD_CHANNEL=...` defaults to
`dev`; Android Gradle and [iOS channel configuration](../ios/Flutter/Channel.xcconfig)
default to `dev` independently. If you change the Dart define locally, match it
with the Android `BUILD_CHANNEL` environment variable or the iOS channel
configuration, as applicable.
On all desktop platforms the local data folder is `Astoria` or
`Astoria-<channel>` (Windows `%APPDATA%`, Linux XDG data home, macOS Application
Support). Mobile uses a per-app sandbox (`app_flutter/Astoria` on Android,
`Documents/Astoria` on iOS). The database is `astoria.db` on every platform.
Startup imports eligible legacy Glaze data without deleting the original or
overwriting an existing `astoria.db`. OS preferences are scoped to the Astoria
app identity; see the [Windows and OAuth setup](ASTORIA_WINDOWS_DEV.md).

Developer mode is opt-in on every channel: unlock it by tapping the About
version badge seven times. The build watermark stays visible on all `0.x`
builds (including stable), unless a user chooses to hide it. These values are
stored in SharedPreferences. By default, only non-beta stable builds hide the
watermark; developer mode defaults off independently of channel.

## Cloud isolation and credentials

Google Drive uses the channel-specific `Astoria` root shown above. Dropbox
uses an App-folder-relative `/dev` subtree on working builds; stable uses the
App-folder root. Separate Dropbox app keys are optional; a stable wipe must
not delete existing dev, staging or nightly subfolders. See
[the Dropbox adapter](../lib/features/cloud_sync/services/dropbox/dropbox_adapter.dart).

Channel isolation does not separate older and newer versions of the same
channel. Before using the structured Memory registry or replacement history
on a shared cloud root, follow the [Memory registry upgrade procedure](CLOUD_SYNC_PAYLOADS.md#compatibility-and-deployment).

Desktop Google auth uses `GDRIVE_CLIENT_ID` (OAuth **Desktop app**).
Android Google Sign-In uses `GDRIVE_ANDROID_SERVER_CLIENT_ID` (OAuth **Web
application**) plus a Google Android OAuth registration for each native
package ID and signing SHA-1. iOS uses an OAuth **iOS** client whose registered
bundle ID must match the build:

| Channel | Actions secret for iOS OAuth client ID |
|---|---|
| `dev` | `GDRIVE_IOS_CLIENT_ID` (existing dev secret) |
| `stable` (`master`) | `GDRIVE_IOS_CLIENT_ID_RELEASE` (create before building) |

The iOS jobs of both manual workflows select the corresponding secret and
generate the reversed Google URL scheme from it before building. If that
channel's ID is missing, **its iOS job fails early** rather than building a
binary that appears to have a working but mismatched callback. The other
platforms' builds do not need the iOS secret. For local iOS builds, put the
client ID matching the intended bundle ID into the ignored `.env` and run
`bash ios/Runner/generate_env_xcconfig.sh` before building. Each native
bundle ID needs its own Google iOS OAuth registration. Full setup:
[Windows and OAuth setup](ASTORIA_WINDOWS_DEV.md).

Build outputs are 90-day workflow artifacts, not published GitHub Releases.
Optional Discord announcements link directly to the Actions run without Google
Drive. Automatic release publishing and Telegram delivery remain disabled; do
not equate channel `stable` with a permanent public binary release. Consult
[the workflow guide](WORKFLOW.md) before distribution.
