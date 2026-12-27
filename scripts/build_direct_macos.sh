#!/usr/bin/env bash
# Only the direct release uses this build. The Store archive uses Fastlane.
set -euo pipefail
version="${1:?usage: build_direct_macos.sh x.y.z build-number}"
number="${2:?missing build number}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$number" =~ ^[1-9][0-9]*$ ]] || exit 1

mkdir -p build/direct
# The Go helper is separate from the remote MonkeyMux payload.
(
  cd desktop/updater
  export CGO_ENABLED=0
  go test -mod=readonly ./...
  for cpu in arm64 amd64; do
    GOARCH="$cpu" go build -mod=readonly -trimpath -ldflags "-s -w -X main.current=$version" \
      -o "../../build/direct/updater-$cpu" .
  done
)

# Build without a store profile. The signing job uses the direct entitlements.
export FLUTTER_XCODE_CODE_SIGNING_ALLOWED=NO
export FLUTTER_XCODE_ONLY_ACTIVE_ARCH=NO
export FLUTTER_XCODE_ARCHS="arm64 x86_64"
# Let Flutter regenerate the release registrant without development plugins.
flutter build macos --release --no-tree-shake-icons \
  --build-name="$version" --build-number="$number" \
  --dart-define=MONKEYSSH_DIRECT_MAC=true \
  --dart-define=MONKEYSSH_DESKTOP_UPDATES=true

app="build/direct/MonkeySSH Direct.app"
ditto build/macos/Build/Products/Release/MonkeySSH.app "$app"
plist="$app/Contents/Info.plist"
plutil -replace CFBundleIdentifier -string xyz.depollsoft.monkeyssh.direct "$plist"
plutil -replace CFBundleDisplayName -string "MonkeySSH Direct" "$plist"
plutil -replace CFBundleName -string "MonkeySSH Direct" "$plist"
mkdir -p "$app/Contents/Helpers"
lipo -create build/direct/updater-arm64 build/direct/updater-amd64 \
  -output "$app/Contents/Helpers/monkeyssh-update"
chmod 755 "$app/Contents/Helpers/monkeyssh-update"
# Uploading the directory itself loses symlinks and executable permissions.
ditto -c -k --keepParent "$app" build/direct/unsigned.zip
