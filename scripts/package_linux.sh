#!/usr/bin/env bash
# Run from the repository root after flutter build linux --release.
set -euo pipefail
version="${1:?usage: package_linux.sh x.y.z [bundle] [output]}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Expected x.y.z" >&2; exit 1; }
bundle="${2:-build/linux/x64/release/bundle}"
out="${3:-build/desktop}"
for file in monkeyssh lib/libapp.so lib/libflutter_linux_gtk.so data/icudtl.dat data/flutter_assets/assets/monkeymux/manifest.json; do
  [[ -s "$bundle/$file" ]] || { echo "Missing $file" >&2; exit 1; }
done
[[ -x "$bundle/monkeyssh" ]] || exit 1
mkdir -p "$out"
out="$(realpath "$out")"
work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT
root="$work/root"
app=xyz.depollsoft.monkeyssh
desktop="usr/share/applications/$app.desktop"
icon="usr/share/icons/hicolor/256x256/apps/$app.png"
mkdir -p "$root/usr/bin" "$root/usr/lib/monkeyssh" "$root/$(dirname "$desktop")" "$root/$(dirname "$icon")"
cp -a "$bundle/." "$root/usr/lib/monkeyssh/"
install -m 755 build/monkeyssh-update "$root/usr/lib/monkeyssh/monkeyssh-update"
ln -s ../lib/monkeyssh/monkeyssh "$root/usr/bin/monkeyssh"
convert assets/icons/monkeyssh_icon.png -resize 256x256 "$root/$icon"
cat > "$root/$desktop" <<EOF
[Desktop Entry]
Type=Application
Name=MonkeySSH
Comment=Connect to SSH servers and manage remote sessions
Exec=monkeyssh
Icon=$app
Terminal=false
Categories=Network;RemoteAccess;
StartupWMClass=Xyz.depollsoft.monkeyssh
EOF
desktop-file-validate "$root/$desktop"

mkdir "$root/DEBIAN"
cat > "$root/DEBIAN/control" <<EOF
Package: monkeyssh
Version: $version
Architecture: amd64
Maintainer: DepollSoft <1392690+depoll@users.noreply.github.com>
Section: net
Priority: optional
Homepage: https://github.com/depollsoft/MonkeySSH
Depends: libc6 (>= 2.39), libstdc++6, libgtk-3-0t64 | libgtk-3-0, libsecret-1-0, liblzma5, libgl1, libegl1
Recommends: pkexec, avahi-daemon, default-dbus-session-bus | dbus-session-bus, gnome-keyring | keepassxc
Description: SSH client with SFTP, terminal sessions and agent chat
EOF
deb="$out/MonkeySSH-$version-linux-amd64.deb"
dpkg-deb --build --root-owner-group "$root" "$deb"
dpkg-deb --extract "$deb" "$work/installed"
test -x "$work/installed/usr/bin/monkeyssh"
test -x "$work/installed/usr/lib/monkeyssh/monkeyssh-update"
cmp "$bundle/monkeyssh" "$work/installed/usr/bin/monkeyssh"

# Reuse the exact same file tree. Supply the runtime embedded in the pinned
# tool, avoiding its default extra download from a rolling release.
mv "$root/DEBIAN" "$work/control"
ln -s usr/bin/monkeyssh "$root/AppRun"
ln -s "$desktop" "$root/$app.desktop"
ln -s "$icon" "$root/$app.png"
tool="$work/appimagetool"
curl -fsSL --retry 3 -o "$tool" https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage
echo "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0  $tool" | sha256sum -c -
chmod +x "$tool"
head -c "$("$tool" --appimage-offset)" "$tool" > "$work/runtime"
image="$out/MonkeySSH-$version-linux-x64.AppImage"
ARCH=x86_64 "$tool" --appimage-extract-and-run --runtime-file "$work/runtime" "$root" "$image"
# Test the published image without requiring FUSE in CI.
(cd "$work" && "$image" --appimage-extract >/dev/null)
test -x "$work/squashfs-root/AppRun"
test -x "$work/squashfs-root/usr/lib/monkeyssh/monkeyssh-update"
cmp "$bundle/monkeyssh" "$work/squashfs-root/AppRun"
