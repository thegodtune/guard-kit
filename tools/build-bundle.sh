#!/bin/bash
# Builds the offline bundles, one per Debian version, in clean containers:
#   tools/build-bundle.sh [12 13 14]   ->   dist/tsfw-kit-bundle-debianN-amd64.tar
# Each holds every .deb the installer may need (with the dependencies a minimal
# Debian lacks) and the Python wheels for nsfw-guard on that version's Python.
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"; OUT="$KIT/dist"; mkdir -p "$OUT"
PKGS="nftables dnsmasq-base bind9-dnsutils python3 python3-venv e2fsprogs ca-certificates ffmpeg firefox-esr"
for v in "${@:-12 13 14}"; do
  case $v in 12) img=debian:bookworm ;; 13) img=debian:trixie ;; 14) img=debian:forky ;; *) echo "unknown $v"; exit 1 ;; esac
  echo "== Debian $v ($img)"
  docker run --rm -e PKGS="$PKGS" -e V="$v" -v "$OUT:/out" -v "$KIT/components/nsfw-guard/requirements.txt:/req.txt:ro" "$img" bash -ec '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    # Download first, on the untouched image, so the closure is complete.
    apt-get install -y -qq --download-only --no-install-recommends $PKGS >/dev/null
    mkdir -p /b/debs /b/wheels && cp /var/cache/apt/archives/*.deb /b/debs/
    apt-get install -y -qq --no-install-recommends dpkg-dev python3 python3-venv >/dev/null
    (cd /b/debs && dpkg-scanpackages -m . > Packages 2>/dev/null)
    python3 -m venv /v
    /v/bin/pip download -q -d /b/wheels -r /req.txt 2>/dev/null || /v/bin/pip download -q -d /b/wheels nudenet==3.4.2
    python3 -c "import json,sys,platform; json.dump({\"debian\": \"$V\", \"python\": platform.python_version()}, open(\"/b/meta.json\",\"w\"))"
    tar -cf /out/tsfw-kit-bundle-debian$V-amd64.tar -C /b .
    chown $(stat -c %u:%g /out) /out/tsfw-kit-bundle-debian$V-amd64.tar
    echo "   $(ls /b/debs/*.deb | wc -l) debs, $(ls /b/wheels | wc -l) wheels, python $(python3 -V)"'
  ls -la "$OUT/tsfw-kit-bundle-debian$v-amd64.tar"
done
