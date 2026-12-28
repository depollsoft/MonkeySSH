# Deployment Guide

This guide covers automated deployment to TestFlight, Play Store internal
testing, Firebase App Distribution, and public store releases.

## App Variants

| Variant | Android Package | iOS Bundle ID | Display Name | Purpose |
| --------- | ---------------- | --------------- | -------------- | --------- |
| **private** | `xyz.depollsoft.monkeyssh.private` | `xyz.depollsoft.monkeyssh.private` | MonkeySSH β | PR previews, internal testing |
| **production** | `xyz.depollsoft.monkeyssh` | `xyz.depollsoft.monkeyssh` | MonkeySSH | App Store / Play Store releases |

Both variants install side-by-side on the same device.

## Prerequisites

### Apple Developer Account

1. Log in to [App Store Connect](https://appstoreconnect.apple.com/)
2. Create **two** apps:
   - Bundle ID: `xyz.depollsoft.monkeyssh` — name: "MonkeySSH"
   - Bundle ID: `xyz.depollsoft.monkeyssh.private` — name: "MonkeySSH β"
3. Create an **App Store Connect API Key**:
   - Go to Users and Access → Integrations → App Store Connect API
   - Generate a new key with "App Manager" role
   - Download the `.p8` file (you can only download it once)
   - Note the **Key ID** and **Issuer ID**

### Google Play Developer Account

1. Log in to [Google Play Console](https://play.google.com/console)
2. Create **two** apps:
   - Package: `xyz.depollsoft.monkeyssh` — name: "MonkeySSH"
   - Package: `xyz.depollsoft.monkeyssh.private` — name: "MonkeySSH β"
3. Create a **Service Account**:
   - Go to Setup → API access
   - Create a new service account in Google Cloud Console
   - Grant "Service Account User" role
   - Create and download a JSON key
   - Back in Play Console, grant the service account access with "Release manager" permissions

### Firebase App Distribution

Every push to a same-repository pull request, plus app changes pushed to
`main`, distributes the **private** flavor to Firebase App Distribution testers
(see the Firebase Distribution workflow below). Pull requests build unsigned
artifacts without deployment credentials; a trusted `workflow_run` validates
and distributes the immutable artifacts. Fork pull requests are skipped. One-time
setup in the [Firebase console](https://console.firebase.google.com/) for
project `monkeyssh`:

1. Open **App Distribution** and press **Get started** for both private apps
   (`xyz.depollsoft.monkeyssh.private` on Android and iOS)
2. Create a tester **group** with alias `testers` (or set the
   `FIREBASE_TESTER_GROUPS` repository *variable* to a comma-separated list of
   your group aliases) and add tester emails to it
3. Create a **service account** in the Google Cloud console for the Firebase
   project, grant it the **Firebase App Distribution Admin** role, and download
   a JSON key — this becomes the `FIREBASE_SERVICE_ACCOUNT_JSON` secret
4. **iOS only:** App Distribution installs ad hoc builds, so every tester
   device UDID must be registered in the Apple Developer portal. Have testers
   register through the invite link (Firebase collects the UDID), then add the
   device in the developer portal.

   Apple requires **at least one registered device** before it will issue an
   ad hoc profile, so register a device before the first firebase deploy. The
   first deploy then creates the `AdHoc_*` match profiles automatically,
   reusing the existing distribution certificate. Later device registrations
   are picked up automatically too (`force_for_new_devices`), so no manual
   step is normally needed. To force a refresh anyway:

   ```bash
   cd ios
   bundle exec fastlane regenerate_profiles type:adhoc
   ```

### Fastlane Match (iOS Certificates)

1. Create a **private Git repository** for storing certificates (e.g., `github.com/yourorg/certificates`)
2. Initialize match locally:

   ```bash
   cd ios
   bundle exec fastlane match init
   ```

3. Generate certificates for every shipped iOS bundle ID, including the Live
   Activity, notification service and Share extensions. Set up the
   [share App Groups](incoming-shares.md#signing-follow-up-for-maintainers)
   before generating profiles. `bundle exec fastlane
   regenerate_profiles` does this for both apps and also registers any
   extension bundle ID the developer portal lacks; by hand:

    ```bash
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.private
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.ConnectionStatusLiveActivity
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.private.ConnectionStatusLiveActivity
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.NotificationService
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.private.NotificationService
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.Share
    bundle exec fastlane match appstore --app_identifier xyz.depollsoft.monkeyssh.private.Share
    ```

### Mac helper signing

Private and production builds for both mobile platforms use the same Mac
helper. Follow [the Developer ID setup](monkeymux-assets.md#enable-developer-id-signing)
to add its identity to match and enable signing.

### Desktop downloads

Publishing an app release on GitHub starts the desktop builds in `release.yml`.
They use the same commit, version, build number and signed MonkeyMux payload
as the store builds. Manual store deployments and the rolling `store-assets`
release skip desktop packaging. The Windows and Linux downloads include
`SHA256SUMS.txt` and `desktop.sigstore.jsonl`. The direct Mac build has
a separate checksum and attestation so the Mac can ship independently.

| Download | Installation |
| --- | --- |
| Mac `-macos-universal.dmg` | Drag MonkeySSH Direct to Applications and open it from there. |
| Windows `-setup.exe` | Run the per-user installer. The Start menu entry launches MonkeySSH. |
| Windows `.zip` | Extract the whole folder to a fresh directory and launch `monkeyssh.exe`. |
| Linux `.deb` | Install with `sudo apt install ./MonkeySSH-1.2.3-linux-amd64.deb`, using your downloaded filename. |
| Linux `.AppImage` | Make it executable. With no FUSE, use `--appimage-extract-and-run`. |

Linux builds target Ubuntu 24.04 x86-64. The AppImage bundles Flutter and
plugins and uses the system GTK 3, libsecret and graphics libraries. An
unlocked Secret Service provider such as GNOME Keyring is needed for credentials.
Install and start Avahi for Nearby sync.

#### Direct Mac distribution

`MonkeySSH Direct.app` runs on Apple silicon and Intel. It has its own
bundle ID (`xyz.depollsoft.monkeyssh.direct`), Application Support directory
and login Keychain service. It uses the hardened runtime and the camera,
microphone and location permissions in `macos/Runner/Direct.entitlements`.
It runs outside the App Sandbox so its signed updater can replace the
application. Keep the installation in a writable folder, such as
`~/Applications`. The Mac App Store app keeps its existing sandbox, billing
and update path. Shared Pro on the direct build requires Nearby sync.

The direct release uses the [existing Developer ID Application certificate](monkeymux-assets.md#enable-developer-id-signing)
and the App Store Connect team API key for Apple's notary service.
The build job has no signing secrets. A separate Mac job signs nested code
first, checks the app's identity and architectures, then submits the app and
disk image for notarization and staples both tickets. Only a verified DMG
can reach GitHub Releases. The Mac App Store `.pkg` is a separate artifact.

For a Mac-only run, select **Release → Run workflow**, choose a published
`vX.Y.Z` tag that contains this workflow, and select **mac-direct**. The tag
provides the version. This channel ignores the platform checkboxes and the
version override. It skips store version resolution, submission and metadata
sync. Use it when the direct assets are absent. It does not overwrite existing
release attachments.

```bash
gh workflow run release.yml --ref v1.2.3 -f channel=mac-direct
```

To verify a Mac download, save `macos.sigstore.jsonl` alongside the DMG
and substitute its actual version and tag.

```bash
gh attestation verify MonkeySSH-1.2.3-macos-universal.dmg \
  --bundle macos.sigstore.jsonl --repo depollsoft/MonkeySSH \
  --signer-workflow depollsoft/MonkeySSH/.github/workflows/release.yml \
  --source-ref refs/tags/v1.2.3
shasum -a 256 -c MonkeySSH-1.2.3-macos-universal.dmg.sha256
```

For a local unsigned build on a Mac with the repo's Flutter SDK, Go, Xcode
and MonkeyMux assets, run `bash scripts/build_direct_macos.sh 1.2.3 123`.
The output under `build/direct` is for testing the build layout. Only use
the notarized download for installation and update testing.

#### Windows and Linux signing and verification

The [Windows helper setup](monkeymux-assets.md#enable-windows-signing)
must be enabled. The desktop signing jobs reuse the helper workflow’s
authorized environment and Azure Artifact Signing profile. No additional
client secret is needed. The first signing job signs the app and updater
without checking out the source. It checks the timestamp, publisher and
Authenticode status of both. The packaging job compares both executables
with the originals and puts them in the ZIP and Inno Setup installer.
A separate signing job signs the resulting installer.

GitHub Actions signs the digests of all four downloads with a Sigstore
build provenance attestation and verifies it before upload. This also
covers the DLLs in the ZIP. To verify a download with the GitHub CLI, save
`desktop.sigstore.jsonl` beside it and substitute the actual tag and filename.

```bash
gh attestation verify MonkeySSH-1.2.3-linux-x64.AppImage \
  --bundle desktop.sigstore.jsonl --repo depollsoft/MonkeySSH \
  --signer-workflow depollsoft/MonkeySSH/.github/workflows/release.yml \
  --source-ref refs/tags/v1.2.3
```

A missing package, approval or signature stops the release asset upload.
The store deployment jobs remain independent.

#### Automatic updates

The GitHub desktop packages ship with `monkeyssh-update` in the Mac app's
`Contents/Helpers` folder or beside the Windows and Linux executable. It checks the public latest release and accepts only a higher
stable `x.y.z` version, with an optional `v` tag prefix. Keep tag and package
versions aligned. The updater verifies Sigstore provenance for the exact
`depollsoft/MonkeySSH` release workflow and tag, the filename and SHA-256.
It also checks Authenticode for Windows installers. Missing assets, failed
verification and network errors leave the running copy alone.

The automatic check runs at startup and during foreground use. After a
successful check with no newer release it waits a day. Failed checks can
retry on the next launch or hourly while open. The switch in **Settings →
About** controls future checks on that device. A manual check also downloads
and applies a newer release, even with the switch off.

- **MonkeySSH Direct** checks the DMG attestation and stages the app on the
  same volume. It verifies Gatekeeper acceptance, the Developer ID team,
  the direct bundle ID and version before waiting for quit. It checks both
  signatures again and swaps the two app directories atomically. If the app
  is on a read-only disk image, install it in a writable folder first.
- **Windows** waits for all windows to close and runs Setup in the current
  directory without restarting applications. An extracted ZIP receives the
  same signed installer in portable mode, without creating shortcuts or an
  uninstall entry.
- **AppImage** requires write access to the directory containing the image.
  The updater replaces it atomically, keeping the original filename. The
  running application continues using the previous image.
- **Debian** waits for **Install update** before requesting authorization through
  `pkexec`. A desktop polkit agent and `dpkg` are required. If the prompt is
  dismissed or unavailable, the downloaded release can also be installed
  manually from GitHub. Reopen the application to use the new version.

For local packaging tests, run the following from the repository root in
Bash or Git Bash, using the same version in each step. Development builds
leave automatic updates off unless the release flag is explicitly enabled.

```bash
# Linux
(cd desktop/updater && go build -trimpath -ldflags '-s -w -X main.current=1.2.3' -o ../../build/monkeyssh-update .)
flutter build linux --release --no-tree-shake-icons --build-name=1.2.3
bash scripts/package_linux.sh 1.2.3

# Windows
(cd desktop/updater && go build -trimpath -ldflags '-s -w -H=windowsgui -X main.current=1.2.3' -o ../../build/monkeyssh-update.exe .)
flutter build windows --release --no-tree-shake-icons --build-name=1.2.3
pwsh -File scripts/package_windows.ps1 -Phase stage -Version 1.2.3
pwsh -File scripts/package_windows.ps1 -Phase package -Version 1.2.3
```

Local builds under `build/desktop` are unsigned. The release uses Inno Setup 6
and the x64 Visual C++ redistributable files from Visual Studio.

### Android Upload Keystore

Generate a release keystore:

```bash
keytool -genkey -v \
  -keystore upload-keystore.jks \
  -keyalg RSA \
  -keysize 2048 \
  -validity 10000 \
  -alias upload
```

Signed Android release builds require `android/app/key.properties` (see `key.properties.example`) and the real upload keystore. Debug builds for local development do not require release signing material.

## GitHub Secrets

Configure these secrets in your repository settings (Settings → Secrets and variables → Actions):

### iOS / Apple

| Secret | Description | How to get it |
| -------- | ------------- | --------------- |
| `MATCH_GIT_URL` | Private Git repo URL for certificates | `https://github.com/yourorg/certificates.git` |
| `MATCH_PASSWORD` | Encryption password for match | Set during `fastlane match init` |
| `MATCH_GIT_BASIC_AUTHORIZATION` | Base64-encoded `username:PAT` | `echo -n "username:ghp_token" \| base64` |
| `APP_STORE_CONNECT_API_KEY_ID` | API Key ID | From App Store Connect → Integrations |
| `APP_STORE_CONNECT_API_ISSUER_ID` | API Issuer ID | From App Store Connect → Integrations |
| `APP_STORE_CONNECT_API_KEY_CONTENT` | API Key content (raw .p8 PEM) | Contents of `AuthKey_XXXXXX.p8` file |

### Android / Google Play

| Secret | Description | How to get it |
| -------- | ------------- | --------------- |
| `ANDROID_KEYSTORE_BASE64` | Base64-encoded keystore | `base64 -i upload-keystore.jks` |
| `ANDROID_KEY_ALIAS` | Keystore key alias | Set during `keytool -genkey` |
| `ANDROID_KEY_PASSWORD` | Key password | Set during `keytool -genkey` |
| `ANDROID_STORE_PASSWORD` | Keystore password | Set during `keytool -genkey` |
| `PLAY_STORE_SERVICE_ACCOUNT_JSON` | Service account JSON key content | Downloaded from Google Cloud Console |

### Firebase App Distribution

| Secret | Description | How to get it |
|--------|-------------|---------------|
| `FIREBASE_SERVICE_ACCOUNT_JSON` | Service account JSON key with the Firebase App Distribution Admin role | Google Cloud Console for the `monkeyssh` Firebase project |

Optionally set the `FIREBASE_TESTER_GROUPS` repository **variable** (not a
secret) to override the default `testers` group alias.

## Workflows

### PR Preview (`preview.yml`)

Triggered when a PR to `main` gets the `ready-for-ci` label. Builds the **private** flavor and:

- **iOS**: Builds an unsigned release IPA for `/deploy` promotion to TestFlight
- **Android**: Builds an unsigned release AAB plus a debug-signed APK for direct download in the PR comment

When `/deploy` promotes a PR preview, it reuses the existing unsigned preview artifacts when their build number is still ahead of the latest private deploy. If a newer private build has already been deployed, the workflow automatically rebuilds with a fresh build number before uploading to TestFlight and Play internal.

### Deploy Private (`deploy-private.yml`)

Triggered on push to `main`. Builds the **private** flavor and deploys to:

- **iOS**: TestFlight (MonkeySSH β)
- **Android**: Play Store internal testing track

This ensures TestFlight and Play Store internal testing always reflect the latest `main`.

### Firebase Distribution (`firebase-distribution.yml`)

Triggered after each successful **PR Preview** and **PR Preview iOS** run, and
whenever a push to `main` touches app code. PR code runs only in the
unprivileged preview workflows. The trusted default-branch workflow verifies
that the artifact SHA is still the PR head, checks out trusted deployment code,
then signs and uploads the immutable artifact using the **private** flavor:

- **iOS**: ad hoc signed IPA (match `adhoc` profiles; tester devices must be
  registered in the Apple Developer portal)
- **Android**: release-signed universal APK (no Play account link required)

Release notes carry the associated PR number and title, source branch, version,
and latest commit SHA and subject. Direct pushes without an associated PR retain
the branch and commit details. Main distributions serialize because they may
refresh the shared match repository. PR artifacts use existing ad hoc profiles
in read-only mode, so each trusted artifact consumer can run independently.
Stale PR artifacts are rejected before signing. TestFlight and Play
uploads are unaffected: `/deploy` on a PR still promotes to TestFlight + Play
internal, and pushes to `main` still run Deploy Private.

### Release (`release.yml`)

Triggered by:

- Creating a GitHub Release (tag format: `vX.Y.Z`)
- Manual workflow dispatch

Published GitHub releases deploy both platforms to production using the tag as
the exact version. Manual runs provide:

- **Channel**: `production` (default) or `internal`
- **Platforms**: independent iOS, Android and macOS toggles, all enabled by default
- **Version**: optional exact `x.y.z` override

For production iOS releases without an override, the workflow selects the next
available patch version from App Store Connect. It uploads metadata,
screenshots, App Preview videos, and the binary together, submits the version
for review, and releases it automatically after approval. Starting another
release while a review is active cancels that review and advances the App Store
version before uploading the replacement release.

Production macOS releases do the same for the Mac App Store, with the listing copy
of the iOS app and the Mac pages of the `store-assets` release. Without any Mac
screenshots, in the archive or already in App Store Connect, the build is uploaded
but not submitted, because App Store Connect refuses it.

Production Android releases upload the listing and AAB to the Play production
track as a completed rollout, send the changes for Google review, and publish
automatically after approval. Internal runs upload to TestFlight and Play
internal without changing the production store listings.

Android listing icons are managed as Play Store metadata; iOS App Store icons
come from the submitted app build's asset catalog.

Android release workflows fail early if the signing secrets or local `android/app/key.properties` configuration are missing or incomplete. This prevents release builds from silently falling back to the debug keystore.

### Sync Metadata (`sync-metadata.yml`)

Triggered automatically on pushes to `main` that touch repository-managed store
**copy**/icons, and can also be run manually to sync store metadata without a
new build. Useful for updating app descriptions, Android listing icons, or
other listing text.

Regenerated screenshots, iOS App Preview videos, and demo videos are **not**
stored in git. CI downloads the latest rolling `store-assets` GitHub Release
archive (published by `scripts/store_assets.sh publish` / the Publish Store
Assets workflow) before validation and Fastlane upload, and re-hosts that media
as workflow artifacts.

Supports selecting:

- **Platform**: iOS, Android, or both
- **App**: private, production, or both

### Publish Store Assets (`publish-store-assets.yml`)

Validates the rolling `store-assets` release archive and uploads Actions
artifacts (`store-assets`, platform screenshot sets, App Previews, demo
videos). Optionally chains into Sync Store Metadata. Local publishers should
prefer:

```bash
./scripts/store_assets.sh publish --generate all --platform both --sync
```

### GitHub Deployment Environments

Store uploads create GitHub Deployments so PRs and the repository deployment
view show the latest status for each supported channel:

| Environment | Updated by |
| ------------- | ------------ |
| `iOS Private / TestFlight` | PR `/deploy`, Deploy Private |
| `Android Private / Play Internal` | PR `/deploy`, Deploy Private |
| `iOS Private / Firebase App Distribution` | Firebase Distribution (PR revision or push to `main`) |
| `Android Private / Firebase App Distribution` | Firebase Distribution (PR revision or push to `main`) |
| `Android Private / Internal App Sharing` | PR Preview Internal App Sharing |
| `iOS Production / TestFlight` | Release (`internal` channel) |
| `Android Production / Play Internal` | Release (`internal` channel) |
| `iOS Production / App Store` | Release (`production` channel) |
| `Android Production / Play Production` | Release (`production` channel) |
| `iOS Private / App Store Metadata` | Sync Metadata |
| `iOS Production / App Store Metadata` | Sync Metadata |
| `Android Private / Play Store Metadata` | Sync Metadata |
| `Android Production / Play Store Metadata` | Sync Metadata |
| `windows-signing` | Windows helper signing for `main`, releases and maintainers' PRs |
| `windows-signing-review` | Windows helper signing that waits for approval |

### Build Numbers

All deployable builds use epoch-derived build numbers (`$(date +%s) / 10`) — monotonically increasing regardless of how many PRs are active. PR info is stored in build metadata, not the build number.

## Store Metadata

Store metadata is managed per-app in the repository. Each app variant (private
and production) has its own metadata directory with distinct names and listing
copy. Android also has per-variant Play Store icon metadata.

### iOS (App Store Connect)

```
ios/fastlane/
├── screenshots/             # NOT in git — restored from store-assets release
│   └── en-US/               # Shared App Store iPhone, iPhone Duo and iPad screenshots
├── app-previews/            # NOT in git — restored from store-assets release
│   └── en-US/               # Optional App Store product demo videos
├── metadata-private/        # MonkeySSH β (preview app)
│   ├── en-US/
│   │   ├── name.txt         # "MonkeySSH β"
│   │   ├── subtitle.txt
│   │   ├── description.txt
│   │   ├── keywords.txt
│   │   ├── release_notes.txt
│   │   ├── privacy_url.txt
│   │   └── support_url.txt
│   ├── review_information/
│   │   └── notes.txt
│   ├── copyright.txt
│   └── primary_category.txt
└── metadata-production/     # MonkeySSH (production app)
    ├── en-US/
    │   └── (same structure)
    ├── copyright.txt
    └── primary_category.txt
```

Fastlane `deliver` no longer uploads iOS App Store icons through metadata sync;
App Store Connect uses the app icon embedded in the selected build.

`review_information/notes.txt` holds the App Review notes shown to Apple's
reviewers. App Store Connect only accepts a review-detail update when the full
App Review contact is also supplied, so the sync reads the contact from CI
secrets (never committed, since this repo is public):

- `APP_REVIEW_CONTACT_FIRST_NAME`
- `APP_REVIEW_CONTACT_LAST_NAME`
- `APP_REVIEW_CONTACT_EMAIL`
- `APP_REVIEW_CONTACT_PHONE` (E.164 format, e.g. `+14155550123`)

When these secrets are unset, the notes sync is skipped with a warning and the
rest of the metadata still syncs.

### Android (Google Play)

```
android/fastlane/
├── metadata-private/        # MonkeySSH β (preview app)
│   └── android/en-US/
│       ├── title.txt        # "MonkeySSH β"
│       ├── short_description.txt
│       ├── full_description.txt
│       ├── icon.png         # 512x512 (private banner icon)
│       ├── images/
│       │   ├── featureGraphic.png   # in git
│       │   ├── phoneScreenshots/    # NOT in git — store-assets release
│       │   ├── sevenInchScreenshots/
│       │   └── tenInchScreenshots/
│       └── changelogs/
│           └── default.txt
└── metadata-production/     # MonkeySSH (production app)
    └── android/en-US/
        └── (same structure)
```

Edit committed listing copy and metadata will sync on the next release deploy, or trigger the **Sync Metadata** workflow manually. Publish regenerated screenshots/videos with `scripts/store_assets.sh publish` instead of committing them.
Android `icon.png` files are auto-regenerated from `assets/icons/monkeyssh_icon*.png` during deploy/metadata-sync workflows, so marketplace icons stay aligned with the app icon assets.
Google Play text limits still apply to the repository files: `title.txt` must stay within 30 characters, `short_description.txt` within 80 characters, and `full_description.txt` within 4000 characters. You can validate them locally with `python3 scripts/validate_play_store_metadata.py`.
App Store text limits can be validated locally with `python3 scripts/validate_app_store_metadata.py`.

`python3 scripts/generate_store_screenshots.py` and `python3 scripts/generate_store_demo_videos.py` make the screenshots and videos from the real app, with real agents working on a small demo project over SSH. [store-assets-prompt.md](store-assets-prompt.md) explains the scenes, the copy, the capture host and the options. Each device gets eight screenshots, and so does the Mac (`macos/fastlane/screenshots/en-US`). iPhone Duo gets its own eight, which App Store Connect requires from April 2027 for apps built with the iOS 27.1 SDK and which earn the product page's iPhone Duo badge.

For a screenshot-only refresh, download the current archive first to keep the videos, then publish without `--generate` so the archive does not overwrite the new captures. Omit `--sync` when preparing a PR rather than updating live listings. The publisher also uploads `monkeyssh-agent-workspace.png`, the README gallery, made from the first three iPhone pages; `python3 scripts/generate_store_screenshots.py --gallery-only` makes it alone.

`scripts/validate_store_screenshots.py` and `scripts/validate_store_demo_videos.py` check sizes, duration, audio and movement, and read the text on macOS to confirm that every scene shows its own headline and app content and nothing private.

After generation, **do not commit the binaries**. Publish them instead:

```bash
./scripts/store_assets.sh publish --sync
```

That uploads a rolling `store-assets` GitHub Release archive. CI downloads it during Sync Metadata / production releases and also exposes the media as Actions artifacts. Restore into a checkout with `./scripts/store_assets.sh download`.

### Agent slash command

For an end-to-end guided release (copy review, media publish, optional ship),
invoke the repo skill:

```text
/prepare-release
/prepare-release --ship
/prepare-release --media-only --sync
/prepare-release v1.2.3 --skip-media --skip-copy --ship
```

Skill source: `.agents/skills/prepare-release/SKILL.md`.

The future refresh prompt lives in `docs/store-assets-prompt.md`.

> **Note:** Apple and Google require unique app names per account. The private app uses "MonkeySSH β" to distinguish it from the production "MonkeySSH" listing.

## Building Flavors Locally

### iOS release validation prerequisites

Validate iOS releases locally with Xcode 27.1, the version CI and release builds select (`/Applications/Xcode_27.1.app` on the `xcode-27` runner image). The iPhone Duo fold and vertical bar reader needs the iOS 27.1 SDK; an older Xcode still builds the app, without it.

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer  # Xcode 27.1
flutter build ios --flavor production --release --no-codesign
```

Do not validate releases with a side-by-side Xcode beta or point release unless its selected SDK has a matching installed iOS runtime. For example, Xcode 26.4.1 fails when only the iOS 26.2 simulator runtime is installed.

Flutter 3.41 also warns that UIScene lifecycle support will soon be required. MonkeySSH has a custom `AppDelegate` for native method channels, document pickers, Live Activities, and foreground/background state, so the automatic Flutter migration is not safe. Track the manual migration as release work: add `UIApplicationSceneManifest`, introduce a `SceneDelegate`/`FlutterSceneDelegate`, switch plugin registration to `FlutterImplicitEngineDelegate`, and move scene foreground/background handling out of `AppDelegate` together.

```bash
# Private flavor
flutter build apk --flavor private --release
flutter build ios --flavor private --release --no-codesign

# Production flavor
flutter build apk --flavor production --release
flutter build ios --flavor production --release --no-codesign

# With custom version
flutter build apk --flavor private --release --build-name=0.1.0-pr.1 --build-number=12345
```

### Firebase analytics and crash reporting

Firebase Analytics and Crashlytics are compiled into the app but disabled at
runtime unless Firebase is explicitly enabled for the build:

```bash
flutter build apk \
  --flavor production \
  --release \
  --dart-define=FLUTTY_FIREBASE_ENABLED=true
```

MonkeySSH uses Firebase project `monkeyssh`.

Before enabling that flag, provide the Firebase app config for the matching
platform/flavor:

- Android: `android/app/src/private/google-services.json` and
  `android/app/src/production/google-services.json`
- iOS: `ios/Runner/Firebase/private/GoogleService-Info.plist` and
  `ios/Runner/Firebase/production/GoogleService-Info.plist`

The config files are ignored by git so release automation should write them
from encrypted secrets before the build. Without these files, the app keeps
telemetry unavailable and the native Crashlytics upload phase skips dSYM upload.
The in-app Settings toggle controls both Firebase Analytics collection and
Crashlytics collection; collection defaults to off for existing and new installs.
The Android manifest and iOS Info.plist also disable Firebase collection by
default so native startup cannot collect before Dart applies the saved setting.
Firebase's current Apple SDK requires iOS 15 or newer. iOS and macOS builds
resolve every plugin and the Firebase SDK through Swift Package Manager, so
there is no Podfile and no `pod install` step. The `Upload Crashlytics dSYMs`
build phase reads the `run` script from the resolved SPM checkout under
`$BUILD_DIR`. It handles two cases differently: with no Firebase config it
logs a plain `Skipping Crashlytics dSYM upload` note, which is the expected
state for unconfigured builds; if the config is present but the run script
is missing it emits an Xcode `warning:`, because that means dSYMs silently
did not reach Crashlytics. Neither case fails the build.

GitHub Actions reads Firebase config from these repository secrets and writes
the matching flavor file before each build:

- `FIREBASE_ANDROID_PRODUCTION_GOOGLE_SERVICES_JSON`
- `FIREBASE_ANDROID_PRIVATE_GOOGLE_SERVICES_JSON`
- `FIREBASE_IOS_PRODUCTION_GOOGLE_SERVICE_INFO_PLIST`
- `FIREBASE_IOS_PRIVATE_GOOGLE_SERVICE_INFO_PLIST`

When the relevant secret is present, the build passes
`--dart-define=FLUTTY_FIREBASE_ENABLED=true`; otherwise Firebase remains
disabled for that build.

## First-Time Setup Checklist

- [ ] Apple Developer account active
- [ ] Two apps created in App Store Connect
- [ ] Two apps created in Google Play Console
- [ ] Private Git repo created for fastlane match
- [ ] `fastlane match init` run locally
- [ ] Certificates generated for both bundle IDs
- [ ] Android upload keystore generated
- [ ] Google Play service account created with JSON key
- [ ] App Store Connect API key created with .p8 file
- [ ] All GitHub Secrets configured
- [ ] First manual upload to Play Store done (required before API uploads work)
- [ ] Firebase App Distribution enabled for both private apps, tester group created
- [ ] Firebase service account created with App Distribution Admin role (`FIREBASE_SERVICE_ACCOUNT_JSON`)
- [ ] At least one iOS tester device UDID registered (required for ad hoc profiles)
