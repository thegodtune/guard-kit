#!/bin/bash
# tsfw-kit one-line installer:
#   curl -fsSL https://github.com/thegodtune/tsfw-kit/releases/latest/download/get.sh -o get.sh && sudo bash get.sh
#
# Downloads the latest release and the offline bundle for this OS version,
# checks both against the release's SHA256SUMS, then runs the installer.
# Any options are passed on to install.sh (for example --block-social).
set -euo pipefail
REPO=thegodtune/tsfw-kit
BASE="https://github.com/$REPO/releases/latest/download"
# Offline bundles (.debs + Python wheels) change rarely, so they live in their
# own release; the kit release's SHA256SUMS still covers them.
BUNDLES="https://github.com/$REPO/releases/download/bundles-3"
[ "$(id -u)" = 0 ] || { echo "Run with sudo: sudo bash $0 $*"; exit 1; }
. /etc/os-release
ver=${VERSION_ID:-}
[ -n "$ver" ] || case "${VERSION_CODENAME:-}" in forky) ver=14 ;; trixie) ver=13 ;; bookworm) ver=12 ;; esac
arch=$(dpkg --print-architecture 2>/dev/null || uname -m | sed 's/^x86_64$/amd64/; s/^aarch64$/arm64/')
dir=/var/cache/tsfw-kit; mkdir -p "$dir"; cd "$dir"

fetch() { curl -fL --retry 3 -o "$1" "${2:-$BASE}/$1"; }
fetch SHA256SUMS
fetch tsfw-kit.tar.gz
bundle="tsfw-kit-bundle-${ID}${ver}-${arch}.tar"
if grep -q " $bundle\$" SHA256SUMS && fetch "$bundle" "$BUNDLES"; then :; else bundle=""; echo "(no offline bundle for $ID $ver/$arch; packages will come from the $ID mirrors)"; fi
grep -E " (tsfw-kit.tar.gz${bundle:+|$bundle})\$" SHA256SUMS | sha256sum -c - || { echo "Checksum mismatch: not installing."; exit 1; }

rm -rf kit && mkdir kit && tar -xzf tsfw-kit.tar.gz -C kit
args=()
[ -n "$bundle" ] && { rm -rf bundle && mkdir bundle && tar -xf "$bundle" -C bundle; args+=(--bundle "$dir/bundle"); }
exec bash kit/install.sh "${args[@]}" "$@"
