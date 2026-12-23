# shellcheck shell=bash
# Packages on rpm/dnf systems (Fedora): the same contract as lib/packages.sh
# (bundle first, mirrors second, never aborts), loaded by an OS layer after
# it, so these definitions replace the apt ones. Callers keep using Debian's
# package names; dnf_name translates them.

installed() { rpm -q --quiet "$1" 2>/dev/null; }

# dnf_name NAME: this family's name for a Debian package name ("" = nothing
# to install: part of another package here).
dnf_name() {
  case $1 in
    dnsmasq-base) echo dnsmasq ;;
    bind9-dnsutils|dnsutils) echo bind-utils ;;
    python3-venv) echo "" ;;            # venv is part of python3 here
    firefox-esr) echo firefox ;;
    network-manager-openvpn) echo NetworkManager-openvpn ;;
    *) echo "$1" ;;
  esac
}

# The bundle is a dnf repository: rpms/ with its repodata.
find_bundle() {
  local name="${GK_OS_ID}${GK_OS_VERSION}-${GK_ARCH}" d sub
  GK_BUNDLE=""
  for d in "${GK_BUNDLE_ARG:-}" "$KIT/bundle/$name" "$KIT/../tsfw-kit-bundle-$name" \
           /media/*/*/tsfw-kit-bundle-"$name" /run/media/*/*/tsfw-kit-bundle-"$name" /mnt/tsfw-kit-bundle-"$name"; do
    [ -n "$d" ] && [ -f "$d/rpms/repodata/repomd.xml" ] && { GK_BUNDLE=$(cd "$d" && pwd); break; }
    for sub in "$name" "tsfw-kit-bundle-$name"; do
      [ -n "$d" ] && [ -f "$d/$sub/rpms/repodata/repomd.xml" ] && { GK_BUNDLE=$(cd "$d/$sub" && pwd); break 2; }
    done
  done
  export GK_BUNDLE
}

pkg_pick() {
  local alt n
  for alt in ${1//|/ }; do
    n=$(dnf_name "$alt"); [ -n "$n" ] && installed "$n" && { echo "$n"; return; }
  done
  dnf_name "${1%%|*}"
}

# _dnf_bundle ARGS...: dnf with only the bundle as a repository.
_dnf_bundle() {
  dnf -y -q --setopt=install_weak_deps=False --repofrompath="tsfw-kit-bundle,file://$GK_BUNDLE/rpms" \
    --repo=tsfw-kit-bundle --setopt=tsfw-kit-bundle.gpgcheck=0 "$@"
}

# ffmpeg: Fedora's own ffmpeg-free can't decode HEVC (or H.264 without
# Cisco's library), so nsfw-guard would leave most videos unchecked. RPM
# Fusion Free's full ffmpeg replaces it.
_ensure_ffmpeg() {
  installed ffmpeg && return 0
  local rf="rpmfusion-free-release"
  if ! installed "$rf"; then
    if [ -n "$GK_BUNDLE" ] && ls "$GK_BUNDLE"/rpms/$rf-*.rpm >/dev/null 2>&1; then
      _dnf_bundle install "$rf" || true
    elif online; then
      dnf -y -q install "https://mirrors.rpmfusion.org/free/fedora/$rf-$GK_OS_VERSION.noarch.rpm" || true
    fi
  fi
  if [ -n "$GK_BUNDLE" ]; then
    if installed ffmpeg-free; then _dnf_bundle swap ffmpeg-free ffmpeg --allowerasing || true
    else _dnf_bundle install ffmpeg --allowerasing || true; fi
  fi
  if ! installed ffmpeg && online && installed "$rf"; then
    if installed ffmpeg-free; then dnf -y -q swap ffmpeg-free ffmpeg --allowerasing || true
    else dnf -y -q install ffmpeg --allowerasing || true; fi
  fi
  installed ffmpeg || warn "ffmpeg from RPM Fusion could not be installed: nsfw-guard can't read HEVC or H.264 videos"
}

pkg_ensure() {
  local spec want=() missing=() p n ff=0
  for spec; do
    [ "${spec%%|*}" = ffmpeg ] && { ff=1; continue; }
    n=$(pkg_pick "$spec"); [ -n "$n" ] && want+=("$n")
  done
  for p in "${want[@]}"; do installed "$p" || missing+=("$p"); done
  if [ ${#missing[@]} -gt 0 ]; then
    say "  needed: ${missing[*]}"
    if [ -n "$GK_BUNDLE" ]; then
      say "  installing from the offline bundle ($GK_BUNDLE)"
      _dnf_bundle install "${missing[@]}" || for p in "${missing[@]}"; do _dnf_bundle install "$p" || true; done
    fi
    missing=(); for p in "${want[@]}"; do installed "$p" || missing+=("$p"); done
    if [ ${#missing[@]} -gt 0 ] && online; then
      say "  installing from the ${GK_OS_NAME} mirrors: ${missing[*]}"
      for p in "${missing[@]}"; do dnf -y -q --setopt=install_weak_deps=False install "$p" || true; done
    fi
    for p in "${want[@]}"; do installed "$p" || warn "package $p could not be installed (no bundle for this OS, or offline)"; done
  fi
  [ $ff = 0 ] || _ensure_ffmpeg
  return 0
}
