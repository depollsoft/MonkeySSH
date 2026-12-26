#!/usr/bin/env bash
# Put zsh on an Ubuntu runner from the packages in DIR, downloading them first
# when DIR has none. Usage: ci_install_zsh.sh [--download-only] DIR
set -euo pipefail

download_only=false
if [ "${1:-}" = --download-only ]; then
  download_only=true
  shift
fi
packages="$1"

download() {
  # Read Ubuntu's own archive only. The image also lists vendor archives, and
  # one that is down would fail the update.
  local apt_options=(-o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 -o Acquire::Retries=3
    -o Dir::Etc::sourcelist=/etc/apt/sources.list.d/ubuntu.sources -o Dir::Etc::sourceparts=-)
  # Skip translations and desktop/search indexes in this update only.
  sudo apt-get "${apt_options[@]}" update -qq \
    -o Acquire::Languages=none -o Acquire::PDiffs=false \
    -o Acquire::IndexTargets::deb::DEP-11::DefaultEnabled=false \
    -o Acquire::IndexTargets::deb::CNF::DefaultEnabled=false || return 1
  mkdir -p "$packages" || return 1
  rm -f "$packages"/*.deb || return 1
  (cd "$packages" && apt-get "${apt_options[@]}" download zsh zsh-common)
}

# Without dpkg, which needs 10 seconds or more to read its package database
# while the Flutter SDK is being restored to the same disk.
unpack() {
  for package in "$packages"/*.deb; do
    dpkg-deb --fsys-tarfile "$package" |
      sudo tar --extract --directory / --no-overwrite-dir --keep-directory-symlink || return 1
  done
  /bin/zsh -c 'zmodload zsh/zpty'
}

compgen -G "$packages/*.deb" >/dev/null || download
if [ "$download_only" = true ]; then
  exit 0
fi
# Cached packages from an older Ubuntu release may not run on this one.
unpack || { download && unpack; }
