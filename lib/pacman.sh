# shellcheck shell=bash
# Packages on pacman systems (Arch): the same contract as lib/packages.sh
# (never aborts; whatever can't be installed is reported), loaded by an OS
# layer after it, so these definitions replace the apt ones. Callers keep
# using Debian's package names; pacman_name translates them.
#
# No offline bundle here: Arch is a rolling release, and packages from a
# bundle older or newer than the machine would be a partial upgrade, which
# Arch doesn't support. The install needs a connection; the guards don't.

installed() { pacman -Q "$1" >/dev/null 2>&1; }

# pacman_name NAME: Arch's name for a Debian package name ("" = nothing to
# install: part of another package here).
pacman_name() {
  case $1 in
    dnsmasq-base) echo dnsmasq ;;
    bind9-dnsutils|dnsutils) echo bind ;;
    python3) echo python ;;
    python3-venv) echo "" ;;            # venv is part of python here
    firefox-esr) echo firefox ;;
    network-manager-openvpn) echo networkmanager-openvpn ;;
    *) echo "$1" ;;
  esac
}

find_bundle() { GK_BUNDLE=""; export GK_BUNDLE; }

pkg_pick() {
  local alt n
  for alt in ${1//|/ }; do
    n=$(pacman_name "$alt"); [ -n "$n" ] && installed "$n" && { echo "$n"; return; }
  done
  for alt in ${1//|/ }; do
    n=$(pacman_name "$alt"); [ -n "$n" ] && pacman -Si "$n" >/dev/null 2>&1 && { echo "$n"; return; }
  done
  pacman_name "${1%%|*}"
}

pkg_ensure() {
  local spec want=() missing=() p n
  for spec; do n=$(pkg_pick "$spec"); [ -n "$n" ] && want+=("$n"); done
  for p in "${want[@]}"; do installed "$p" || missing+=("$p"); done
  [ ${#missing[@]} -eq 0 ] && return 0
  say "  needed: ${missing[*]}"
  if online; then
    say "  installing from the ${GK_OS_NAME} mirrors: ${missing[*]}"
    # From the package lists the machine has. If they're out of date (the
    # files are gone from the mirrors), the whole system is brought up to
    # date with them: Arch doesn't support installing on a stale system.
    if ! pacman -S --needed --noconfirm "${missing[@]}" >/dev/null 2>&1; then
      say "  updating the system first (pacman -Syu), as Arch requires"
      pacman -Syu --needed --noconfirm "${missing[@]}" >/dev/null || true
    fi
  fi
  for p in "${want[@]}"; do installed "$p" || warn "package $p could not be installed (Arch needs a connection to install)"; done
  return 0
}
