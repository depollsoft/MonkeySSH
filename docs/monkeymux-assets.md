# MonkeyMux build assets

MonkeySSH embeds MonkeyMux helpers for Linux, macOS, and Windows on amd64 and
arm64 so it can install the matching helper over the existing SSH connection.
The compressed executables and their checksum manifest are generated build
outputs and are intentionally ignored by Git.

## Local builds

Generate or refresh the assets before `flutter pub get`, testing, or packaging:

```bash
./scripts/build_monkeymux_assets.sh
```

The script fingerprints the MonkeyMux source, pinned Go toolchain, ConPTY
inputs, and packaging tools. It exits without rebuilding when all outputs are
present and the fingerprint matches. Force a clean rebuild when diagnosing the
packaging process:

```bash
./scripts/build_monkeymux_assets.sh --force
```

The exact packaging toolchain is declared by the `toolchain` directive in
`remote/monkeymux/go.mod`. Builds disable VCS stamping, strip local paths, and
record no timestamps, so the same source and toolchain produce the same
executables, and the same SHA-256 digests, on every supported build host.

The Windows helpers are compiled with an edited copy of two of Go's own files,
through `go build -overlay`. The edits are in `GO_EDITS` in
`scripts/verify_monkeymux_assets.py`. The build says so when a Go update no
longer matches one. A plain `go build` or `go test` uses Go's files as they are.

- Go 1.26 and 1.27 hold a 32 MB buffer that only FIPS mode uses, and Windows
  charges every process for it from the start. The edited copy allocates the
  buffer when FIPS mode needs it. The build stops if a Windows helper has more
  than 4 MB of zeroed variables, so a Go update cannot bring the buffer back
  unnoticed. Go 1.28 has its own fix: delete this edit when the toolchain moves
  to it.
- Go asks Windows at the start of every program for a notice when the PC wakes
  up, so that its timers catch up. Some versions of Windows take 75 ms to drop
  that request when the process ends, one process at a time. The edited copy
  asks one second later, so that quick commands never do. The Go test
  `TestProcessEndTime` writes the time of the CI machine's Windows to the job
  summary.

The helpers for each CPU share most of their code, so they are packed one after
another into one xz archive per CPU (`assets/monkeymux/bin/helpers-<cpu>.xz`).
The manifest records the offset, size and SHA-256 of each helper and the SHA-256 of its archive.
The app verifies the archive before decoding and the selected helper before
upload. Each build records its own archive digest because liblzma versions can
produce different bytes. Helper identity still uses the executable digest.

The decoder uses a 16 MiB dictionary and accepts individual helpers up to
32 MiB. Concurrent installs share an in-flight decode of the same helper.
Different decodes run one at a time to limit peak memory.

## CI and releases

CI builds `assets/monkeymux/` once per workflow run and uploads it as a
short-lived workflow artifact. Flutter analysis, tests, and platform package
jobs download that artifact before running `flutter pub get`. Private and
production builds share a separate packaging workflow for the release commit. Jobs that reuse an
already packaged AAB or IPA do not regenerate MonkeyMux.

The workflow artifact is only an internal build handoff. The final Flutter
application still contains all six helpers, preserving installation on remote
hosts without a separate web download.

### Signed helpers in PR previews

A same-repository PR preview can reuse the signed Mac helpers from its
`main` base. Both preview workflows compare the PR head and base using the
packaging fingerprint and signer script. An app-only change or a helper
test change qualifies. A change to the packaged Go sources, toolchain or
signing policy does not, even if the version string stayed the same.

On an exact match with a warm main cache, the packaging job uses a Mac
runner to verify the cached signatures and package the same executables.
Each cached file is looked up by the SHA-256 of the corresponding unsigned
binary. The job uses `--reuse` without match credentials, a signing key or
a cache write. Changed inputs and cache misses keep the ordinary preview
helpers. A cache hit that fails verification stops the build.

## Mac helper identity

For a Mac host, a signed release installs a regular executable at
`~/.monkeyssh/bin/monkeymux/current/<platform>/monkeymux`. The platform is
`darwin-arm64` or `darwin-amd64`. The managed `~/.local/bin/monkeymux` launcher
points there. Local builds and previews without a matching signed helper
use separate versioned paths.
Both kinds of install update the launcher under the same host lock as
promotion. A preview rechecks the signed default before changing a link.
Custom launchers are preserved.

An approved install verifies the upload and keeps it as an immutable archive
under `signed-<version>-<sha256>/<platform>/`. The installer locks the
install root, checks the active helper's signature and version, and
promotes a newer release by copying the archive and renaming the copy over
`current`. A verified upload can also repair a damaged default after
approval. Equal-version rebuilds coexist by hash.
A newer signed helper can serve an older client when both support the same
CLI, control and ACP protocol generation. Otherwise the client uses its exact
archive. Keep `mac-info` and `mac-select` compatible across releases and bump
`macClientProtocol` and the matching Dart request for breaking changes.

Each SSH connection pins the selected archive. For a foreground `attach`
with a signed Mac helper starting at 0.1.312,
MonkeySSH uses the Mac's `/bin/zsh` to take a shared lock on the install
root and compare the two files just before launch. It executes `current`
only when it holds the same bytes as that archive. The helper inherits
the lock across exec, checks the selected version and digest, and releases
the lock after pinning its archive. Upgrades and rollbacks can proceed
while the terminal stays open. Older helpers, a changed default, or an
unavailable lock cause MonkeySSH to launch the pinned archive directly.

Workspace servers and ACP bridges make the same file comparison and hold
the shared lock through daemon startup. The daemon remembers its archive
for future subprocesses. The [downgrade command](../remote/monkeymux/README.md#downgrade-the-signed-mac-helper)
uses the same exclusive lock as promotion and requires explicit confirmation.

macOS files a privacy grant under the path and signing requirement of the
responsible program. For an agent in a workspace, that can be the workspace
server or ACP bridge instead of the agent, so `current` must be a separate
file. Before 0.1.342 it was a hard link to the archive. macOS then reported
the archive's name for a process launched through `current`, and each update
asked for access again. Now a server launched through `current` keeps that
path, even after an update replaces the file under it. A rollback to a helper
before 0.1.342 still creates a hard link, because those helpers refuse to
attach through a copy.

macOS asks once more:

- on the first use of a server launched from a copied `current`
- when switching from an unsigned or ad hoc build
- for a build that is not the default, such as a second build of the same
  version, because it runs from its archive

A server that started before the update to 0.1.342 keeps its versioned path
until it restarts. Grant only the access you need, and only if macOS
identifies the helper as the responsible process. No installer step changes
privacy settings. A timeout in a child process alone does not establish a
privacy denial.

### Enable Developer ID signing

1. Use the existing encrypted Fastlane match repository. The Apple Account
   Holder can [create a Developer ID Application certificate](https://developer.apple.com/help/account/certificates/create-developer-id-certificates)
   for team `43AWMS3YJX` if the team has no usable one. The iOS distribution
   certificate and Developer ID Installer certificate cannot sign this helper.
2. On a trusted Mac with write access to match, use the team's usual
   `MATCH_GIT_URL`, `MATCH_PASSWORD` and Git authentication. If the certificate
   is missing from `certs/developer_id_application`, run
   `cd ios` and `bundle exec fastlane match import --type developer_id --platform macos`.
   Supply the certificate and matching private key in
   [match's import format](https://docs.fastlane.tools/actions/match/#importing-existing-certificates).
   Leave the provisioning profile blank. Keep key material out of the app
   repository. Check the import with `bundle exec fastlane setup_monkeymux_signing`
   and `security find-identity -v -p codesigning`.
3. Set the MonkeySSH Actions repository variable `MONKEYMUX_DEVELOPER_ID` to
   `true` before the next main build or release. While unset, builds emit a
   warning and keep the original packaging. Once enabled, missing credentials
   on a cache miss or a failed signature check stops distribution.

The private and production workflows share `monkeymux-release-assets.yml`.
On a cache miss, the Fastlane lane uses read-only match in the runner's
temporary keychain. The packager signs both Mac targets with a secure
timestamp, hardened runtime, and the same identifier. It checks the Apple
certificate chain, team and identifier on every build, including cache hits,
before updating the manifest sizes and SHA-256 digests. The separate signed
cache preserves timestamped bytes across app-only updates. Only main pushes
write it. Changing the signer script invalidates the cache.

### Check an upgrade

After approving the install, start a new workspace. An already running server
with the same helper version retains its original identity until restarted.
Check the actual executable on the Mac, substituting `darwin-amd64` on Intel.

```sh
helper="$HOME/.monkeyssh/bin/monkeymux/current/darwin-arm64/monkeymux"
codesign --verify --strict "$helper"
codesign --display --verbose=2 -r- "$helper"
"$helper" version
```

Repeat after a second signed release. Check that `Identifier` stays
`xyz.depollsoft.monkeyssh.monkeymux`, `TeamIdentifier` stays `43AWMS3YJX`
and the [designated requirement](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements/)
stays compatible. Test the same protected operation in a new workspace for
each version. The path macOS files the request under must end in
`current/<platform>/monkeymux`:

```sh
/usr/bin/log show --last 10m --style compact \
  --predicate 'process == "tccd" AND eventMessage CONTAINS "AUTHREQ_SUBJECT"' |
  grep monkeymux
```

## Cleanup on SSH hosts

After verifying an install or reuse and updating the managed launcher,
MonkeySSH queues cleanup as a low-priority SSH command. Attaching does
not wait for cleanup. A failed or interrupted pass can retry on a later
connection. Custom launchers skip cleanup.

For each platform and architecture the installer keeps the current build,
the two previous distinct versions, and any build installed or used in the
last seven days. It also protects the build selected for this connection
and versions newer than the default, so reconnecting an older device or
rolling back does not remove a newer release. Rebuilds of a retained
previous version share a rollback slot. These exceptions can leave more
than three files on disk.

On macOS and Linux the helper checks executable metadata before unlinking
anything. It skips linked paths, other platforms and unrecognized files.
Workspace servers and ACP bridges hold a shared lock on their build for
their lifetime. The helper checks running executables by device and inode
for older processes that predate the lock. If it cannot determine what is
running, it leaves the files alone. A Mac with a signed default gives
signed rollback targets priority over previews. Cleanup rechecks the
launcher and default under the same lock used for Mac upgrades and downgrades.

Windows installs builds side by side under
`~/.monkeyssh/bin/monkeymux/<version>/<platform>/<sha256>/monkeymux.exe`.
The cleanup command also recognizes the legacy layout without the hash.
It checks the managed launcher pointer again before deleting, skips reparse
points and leaves locked or running executables for a later connection.

All platforms record reuse in `.last-used` files. Only managed executables,
their markers and empty directories are removed.

## Windows helper signing

With `MONKEYMUX_WINDOWS_SIGNING` set, `sign-windows-monkeymux.yml` signs
`windows-amd64` and `windows-arm64` with Azure Artifact Signing before the
manifest records their size and SHA-256. A signature does not guarantee that
Defender never flags a build. It gives every version the same publisher, so
reputation can carry over.

| Build | Signing |
|-------|---------|
| `main` | Automatic |
| Release tag, started by a maintainer | Automatic |
| PR preview or `/deploy`, PR opened by a maintainer | Automatic |
| Anything else in this repository, including bot PRs | Waits for approval |
| Fork PR | No preview, never signed |

A maintainer has the admin or maintain role. GitHub decides this from the PR's
author, not from who pushed the last commit or added `ready-for-ci`. Android and
iOS previews are separate runs, so a helper change can need two approvals. A
rejected or failed signing run stops the build instead of shipping unsigned
helpers.

The jobs are split so that PR code never runs next to the certificate. One job
picks the environment, one builds, one signs without a checkout, and one
verifies on Windows. Verification runs on every build, cached or not. It
requires a valid Windows trust chain, the expected publisher, a timestamp, and
contents identical to the unsigned build apart from the signature.

Signed files are cached by the unsigned bytes and the signing identity, so an
unchanged helper keeps its signature and SHA-256. Previews can read the copies
from `main`. Only pushes to `main` write that cache, and a PR's own cache is
visible only to that PR.

The approval rule lives in the workflow files, so it does not hold against
someone with write access who edits them on a branch. They can already reach
the other repository secrets the same way. Before giving write access to
someone who should not sign, restrict the Azure credential to a workflow on `main`.

### Enable Windows signing

[Artifact Signing](https://azure.microsoft.com/en-us/pricing/details/artifact-signing/)
Basic cost $9.99 a month for 5,000 signatures in December 2026. It needs a paid
Azure subscription and is open to individuals in the US and Canada and to
[organizations in more countries](https://learn.microsoft.com/en-us/azure/artifact-signing/quickstart).

1. In the Azure portal, register the `Microsoft.CodeSigning` provider and create
   an Artifact Signing account. Billing starts when the account is created.
   Give yourself the **Artifact Signing Identity Verifier** role on it; an
   Owner cannot submit a validation without that role. Then complete a
   **Public** identity validation, which Microsoft says takes 1 to 30 business
   days for organizations. An individual's name and address come from the
   billing account's **Sold-to** details and must match a government ID. A
   submitted request cannot be edited, so correct them first under **Cost
   Management + Billing > Properties**. Then create a **Public Trust**
   certificate profile. Keep the profile: its replacement would be a new
   signing identity.
2. Create an Entra app registration with a service principal and no secret. On
   the signing account, give it only the **Artifact Signing Certificate Profile
   Signer** role. Add two federated credentials with issuer
   `https://token.actions.githubusercontent.com`, audience
   `api://AzureADTokenExchange` and these subjects:
   - `repo:depollsoft/MonkeySSH:environment:windows-signing`
   - `repo:depollsoft/MonkeySSH:environment:windows-signing-review`
3. Create both environments under **Settings > Environments**. Add yourself as a
   required reviewer on `windows-signing-review`, and leave **Prevent
   self-review** off if you are the only reviewer. Leave `windows-signing`
   without reviewers. Signing fails if the review environment has no reviewer.
4. Set these Actions repository variables. None of them is a secret.

   | Variable | Value |
   |----------|-------|
   | `WINDOWS_SIGNING_ENDPOINT` | Regional endpoint, such as `https://eus.codesigning.azure.net` |
   | `WINDOWS_SIGNING_ACCOUNT` | Signing account name |
   | `WINDOWS_SIGNING_PROFILE` | Certificate profile name |
   | `WINDOWS_SIGNING_PUBLISHER` | Common name (CN) on the certificate, exactly |
   | `WINDOWS_SIGNING_CLIENT_ID` | App registration's client ID |
   | `WINDOWS_SIGNING_TENANT_ID` | Entra tenant ID |

5. Set `MONKEYMUX_WINDOWS_SIGNING` to `true`. While it is unset, builds warn and
   ship unsigned helpers. Once it is set, any signing or verification failure
   stops distribution. PR branches from before this support need `main` merged
   in. Rebuild open previews before using `/deploy`, which can otherwise reuse
   an iOS preview built with unsigned helpers.
6. On Windows with Defender on, install a signed build, start a workspace and
   leave it running for several minutes. The 0.1.334 verdict arrived about seven
   seconds after install, so a clean scan is not enough. Check the installed file:

   ```powershell
   Get-ChildItem "$HOME\.monkeyssh\bin\monkeymux" -Recurse -Filter monkeymux.exe |
     Get-AuthenticodeSignature | Format-List Path, Status, SignerCertificate, TimeStamperCertificate
   ```

## Windows antivirus false positives

Local builds and any build made before [signing](#windows-helper-signing) is
enabled have no Authenticode signature, and a signature lowers the risk without
removing it. Microsoft Defender can flag a new build with a machine-learning
verdict such as
`Trojan:Win32/Bearfoos.B!ml`. The verdict can arrive seconds after the helper
starts, so a clean upload or scan does not rule it out. 0.1.334 was installed
and running before Defender quarantined it and stopped its workspace server.
Later uploads of the same bytes are blocked at once, and MonkeySSH reports that
Windows blocked or removed the helper.

1. Find the file and threat name in Windows Security's Protection history or
   with `Get-MpThreatDetection`.
2. Build the same commit with `scripts/build_monkeymux_assets.sh` on Linux or
   macOS, unpack the Windows payload, and scan it on Windows with
   `MpCmdRun.exe -Scan -ScanType 3 -File <path> -DisableRemediation`. A local
   build is unsigned, so its SHA-256 differs from a signed release. If the
   clean build is not flagged, treat the original file as suspect and stop here.
   A match shows that our own build triggers the verdict, not that the original
   file was intact. For that, compare the clean build's SHA-256 with a digest
   taken from the file itself, such as the installer's check just before the
   detection (`upload_complete` in the diagnostics log). The folder name only records the
   expected digest. Without such a digest, leave the question open. If the
   original file is signed and you still have it, `Get-AuthenticodeSignature`
   reporting `Valid` with our publisher shows that it is intact.
3. Report the false positive to
   [Microsoft](https://www.microsoft.com/wdsi/filesubmission).
4. Bump `monkeyMuxVersion`. The verdict covers the exact file, so the new build
   is judged afresh. Run it on Windows for several minutes before release.

Do not turn off Defender or ask users to add an exclusion.

## One-time Git history cleanup

Removing the generated files in an ordinary commit stops future repository
growth but does not remove their existing blobs. After this change is merged,
an administrator can reclaim that space with a coordinated history rewrite.
Announce a maintenance window first: every rewritten commit gets a new ID,
open branches must be rebased or recreated, and existing clones should be
replaced afterward.

From a disposable mirror clone with `git-filter-repo` installed:

```bash
git clone --mirror https://github.com/depollsoft/MonkeySSH.git MonkeySSH-rewrite.git
cd MonkeySSH-rewrite.git
git filter-repo \
  --path-glob 'assets/monkeymux/bin/**' \
  --path assets/monkeymux/manifest.json \
  --invert-paths
git remote add origin https://github.com/depollsoft/MonkeySSH.git
git push --force --all origin
git push --force --tags origin
```

Before pushing, inspect the rewritten refs and verify that
`remote/monkeymux/conpty/` is still present. Branch protection may need a
temporary administrative exception. Do not use `git push --mirror` against
GitHub because mirror clones can contain server-owned pull-request refs that
GitHub rejects. GitHub can retain unreachable objects for a grace period, so
the hosted size may not fall immediately.
