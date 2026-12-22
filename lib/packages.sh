# shellcheck shell=bash
# Packages: from the offline bundle first, apt (online) second. Never aborts:
# whatever can't be installed is reported and the steps that need it degrade.

# find_bundle: sets GK_BUNDLE to the offline bundle for this OS, if one exists.
# Looked for in --bundle DIR, next to the kit, and on mounted drives.
find_bundle() {
  local name="${GK_OS_ID}${GK_OS_VERSION}-${GK_ARCH}" d
  GK_BUNDLE=""
  # (guard-kit-bundle-*: the same bundles from before the rename)
  for d in "${GK_BUNDLE_ARG:-}" "$KIT/bundle/$name" "$KIT/../tsfw-kit-bundle-$name" "$KIT/../guard-kit-bundle-$name" \
           /media/*/*/{tsfw,guard}-kit-bundle-"$name" /run/media/*/*/{tsfw,guard}-kit-bundle-"$name" /mnt/{tsfw,guard}-kit-bundle-"$name"; do
    [ -n "$d" ] && [ -f "$d/debs/Packages" ] && { GK_BUNDLE=$(cd "$d" && pwd); break; }
    # --bundle may point at the folder holding the per-OS bundles
    local sub; for sub in "$name" "tsfw-kit-bundle-$name" "guard-kit-bundle-$name"; do
      [ -n "$d" ] && [ -f "$d/$sub/debs/Packages" ] && { GK_BUNDLE=$(cd "$d/$sub" && pwd); break 2; }
    done
  done
  export GK_BUNDLE
}

# pkg_pick NAME|ALT|ALT: the first name apt (or the bundle) knows about.
pkg_pick() {
  local alt
  for alt in ${1//|/ }; do
    installed "$alt" && { echo "$alt"; return; }
  done
  for alt in ${1//|/ }; do
    if [ -n "$GK_BUNDLE" ] && grep -q "^Package: $alt\$" "$GK_BUNDLE/debs/Packages"; then echo "$alt"; return; fi
    apt-cache show "$alt" >/dev/null 2>&1 && { echo "$alt"; return; }
  done
  echo "${1%%|*}"
}

# pkg_ensure SPEC...: each SPEC is a package name or alternatives "a|b".
# Returns 0 even if some are missing; check with `installed` afterwards.
pkg_ensure() {
  local spec want=() missing=() p
  for spec; do want+=("$(pkg_pick "$spec")"); done
  for p in "${want[@]}"; do installed "$p" || missing+=("$p"); done
  [ ${#missing[@]} -eq 0 ] && return 0
  say "  needed: ${missing[*]}"
  export DEBIAN_FRONTEND=noninteractive

  if [ -n "$GK_BUNDLE" ]; then
    say "  installing from the offline bundle ($GK_BUNDLE)"
    local lists src
    lists=$(mktemp -d); src=$(mktemp); mkdir -p "$lists/partial"
    echo "deb [trusted=yes] file:$GK_BUNDLE/debs ./" > "$src"
    local o=(-o "Dir::Etc::SourceList=$src" -o "Dir::Etc::SourceParts=/nonexistent" -o "Dir::State::Lists=$lists"
             -o "APT::Get::List-Cleanup=0")
    apt-get "${o[@]}" update -qq >/dev/null 2>&1 || true
    local avail=()
    for p in "${missing[@]}"; do grep -q "^Package: $p\$" "$GK_BUNDLE/debs/Packages" && avail+=("$p"); done
    [ ${#avail[@]} -gt 0 ] && apt-get "${o[@]}" install -y -q --no-install-recommends "${avail[@]}" || true
    rm -rf "$lists" "$src"
  fi

  missing=(); for p in "${want[@]}"; do installed "$p" || missing+=("$p"); done
  if [ ${#missing[@]} -gt 0 ] && online; then
    say "  installing from the ${GK_OS_NAME:-Debian} mirrors: ${missing[*]}"
    apt-get update -qq || true
    for p in "${missing[@]}"; do apt-get install -y -q --no-install-recommends "$p" || true; done
  fi

  for p in "${want[@]}"; do installed "$p" || warn "package $p could not be installed (no bundle for this OS, or offline)"; done
  return 0
}
