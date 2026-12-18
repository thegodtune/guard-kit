#!/bin/bash
# guard-kit one-line installer:
#   curl -fsSL https://github.com/thegodtune/guard-kit/releases/latest/download/get.sh -o get.sh && sudo bash get.sh
#
# Downloads the latest release and the offline bundle for this Debian version,
# checks both against the release's SHA256SUMS, then runs the installer.
# Any options are passed on to install.sh (for example --with-claude).
set -euo pipefail
REPO=thegodtune/guard-kit
BASE="https://github.com/$REPO/releases/latest/download"
# Offline bundles (.debs + Python wheels) change rarely, so they live in their
# own release; the kit release's SHA256SUMS still covers them.
BUNDLES="https://github.com/$REPO/releases/download/bundles-1"
[ "$(id -u)" = 0 ] || { echo "Run with sudo: sudo bash $0 $*"; exit 1; }
. /etc/os-release
ver=${VERSION_ID:-}
[ -n "$ver" ] || case "${VERSION_CODENAME:-}" in forky) ver=14 ;; trixie) ver=13 ;; bookworm) ver=12 ;; esac
arch=$(dpkg --print-architecture)
dir=/var/cache/guard-kit; mkdir -p "$dir"; cd "$dir"

fetch() { curl -fL --retry 3 -o "$1" "${2:-$BASE}/$1"; }
fetch SHA256SUMS
fetch guard-kit.tar.gz
bundle="guard-kit-bundle-debian${ver}-${arch}.tar"
if grep -q " $bundle\$" SHA256SUMS && fetch "$bundle" "$BUNDLES"; then :; else bundle=""; echo "(no offline bundle for Debian $ver/$arch; packages will come from the Debian mirrors)"; fi
grep -E " (guard-kit.tar.gz${bundle:+|$bundle})\$" SHA256SUMS | sha256sum -c - || { echo "Checksum mismatch: not installing."; exit 1; }

rm -rf kit && mkdir kit && tar -xzf guard-kit.tar.gz -C kit
args=()
[ -n "$bundle" ] && { rm -rf bundle && mkdir bundle && tar -xf "$bundle" -C bundle; args+=(--bundle "$dir/bundle"); }
exec bash kit/install.sh "${args[@]}" "$@"
