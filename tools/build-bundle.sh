#!/bin/bash
# Builds the offline bundles, one per OS version, in clean containers:
#   tools/build-bundle.sh [12 13 14 ubuntu-22.04 ubuntu-24.04 ubuntu-26.04 fedora-44 fedora-45]
#     -> dist/tsfw-kit-bundle-debianN-amd64.tar, dist/tsfw-kit-bundle-ubuntuNN.NN-amd64.tar,
#        dist/tsfw-kit-bundle-fedoraNN-amd64.tar
# Each holds every .deb the installer may need (with the dependencies a minimal
# system lacks) and the Python wheels for nsfw-guard on that version's Python.
# (Ubuntu's browsers are snaps, which a bundle can't carry.) Fedora's is a dnf
# repository (rpms/), with RPM Fusion's ffmpeg and its release package.
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"; OUT="$KIT/dist"; mkdir -p "$OUT"
BASE="nftables dnsmasq-base unbound bind9-dnsutils python3 python3-venv e2fsprogs ca-certificates ffmpeg"
[ $# -gt 0 ] || set -- 12 13 14 ubuntu-22.04 ubuntu-24.04 ubuntu-26.04 fedora-44 fedora-45

fedora_bundle() {
  local n=${1#fedora-} id=fedora${1#fedora-}
  echo "== $1 (fedora:$n)"
  docker run --rm -e N="$n" -e ID="$id" -e V="$1" -v "$OUT:/out" -v "$KIT/components/nsfw-guard/requirements.txt:/req.txt:ro" "fedora:$n" bash -ec '
    dnf -y -q install python3 tar createrepo_c "https://mirrors.rpmfusion.org/free/fedora/rpmfusion-free-release-$N.noarch.rpm" >/dev/null
    PKGS="nftables dnsmasq unbound bind-utils python3 e2fsprogs ca-certificates ffmpeg firefox libdnf5-plugin-actions rpmfusion-free-release policycoreutils-python-utils"
    # nsfw-guard runs on Python 3.14 where the default is newer (no onnxruntime wheels yet).
    py=python3; python3 -c "import sys; sys.exit(sys.version_info < (3, 15))" && { PKGS="$PKGS python3.14"; py=python3.14; }
    mkdir -p /b/rpms /b/wheels
    # Every dependency, installed in this image or not (as for Debian).
    dnf -q download --resolve --alldeps --destdir /b/rpms $PKGS >/dev/null
    [ $py = python3 ] || dnf -y -q install $py >/dev/null
    createrepo_c -q /b/rpms
    $py -m venv /v
    /v/bin/pip download -q -d /b/wheels -r /req.txt 2>/dev/null || /v/bin/pip download -q -d /b/wheels nudenet==3.4.2
    $py -c "import json,platform; json.dump({\"os\": \"$V\", \"python\": platform.python_version()}, open(\"/b/meta.json\",\"w\"))"
    tar -cf /out/tsfw-kit-bundle-$ID-amd64.tar -C /b .
    chown $(stat -c %u:%g /out) /out/tsfw-kit-bundle-$ID-amd64.tar
    echo "   $(ls /b/rpms/*.rpm | wc -l) rpms, $(ls /b/wheels | wc -l) wheels, python $($py -V)"'
  ls -la "$OUT/tsfw-kit-bundle-$id-amd64.tar"
}

for v in "$@"; do
  case $v in fedora-*) fedora_bundle "$v"; continue ;; esac
  case $v in
    12) img=debian:bookworm; id=debian12 ;; 13) img=debian:trixie; id=debian13 ;; 14) img=debian:forky; id=debian14 ;;
    ubuntu-*) img=ubuntu:${v#ubuntu-}; id=ubuntu${v#ubuntu-} ;;
    *) echo "unknown $v"; exit 1 ;;
  esac
  case $v in ubuntu-*) PKGS="$BASE" ;; *) PKGS="$BASE firefox-esr" ;; esac
  echo "== $v ($img)"
  docker run --rm -e PKGS="$PKGS" -e V="$v" -e ID="$id" -v "$OUT:/out" -v "$KIT/components/nsfw-guard/requirements.txt:/req.txt:ro" "$img" bash -ec '
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    # Download first, on the untouched image, so the closure is complete.
    apt-get install -y -qq --download-only --no-install-recommends $PKGS >/dev/null
    mkdir -p /b/debs /b/wheels && cp /var/cache/apt/archives/*.deb /b/debs/
    # Plus the newest version of every dependency, installed in this image or
    # not: the machine may sit at another patch level than the image (Ubuntu
    # 22.04 cloud vs container: gcc-12-base ...4 vs ...5), and then needs it.
    cd /b/debs
    for p in $(apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks \
               --no-replaces --no-enhances $PKGS | grep "^[a-z0-9]" | sort -u); do
      apt-get download -qq "$p" >/dev/null 2>&1 || true   # (virtual names have nothing to download)
    done
    cd /
    apt-get install -y -qq --no-install-recommends dpkg-dev python3 python3-venv >/dev/null
    (cd /b/debs && dpkg-scanpackages -m . > Packages 2>/dev/null)
    python3 -m venv /v
    /v/bin/pip download -q -d /b/wheels -r /req.txt 2>/dev/null || /v/bin/pip download -q -d /b/wheels nudenet==3.4.2
    python3 -c "import json,sys,platform; json.dump({\"os\": \"$V\", \"python\": platform.python_version()}, open(\"/b/meta.json\",\"w\"))"
    tar -cf /out/tsfw-kit-bundle-$ID-amd64.tar -C /b .
    chown $(stat -c %u:%g /out) /out/tsfw-kit-bundle-$ID-amd64.tar
    echo "   $(ls /b/debs/*.deb | wc -l) debs, $(ls /b/wheels | wc -l) wheels, python $(python3 -V)"'
  ls -la "$OUT/tsfw-kit-bundle-$id-amd64.tar"
done
