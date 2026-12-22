# shellcheck shell=bash
# OS layer: Fedora. See lib/os/debian.sh for what a layer holds. Packages
# come from dnf (lib/dnf.sh), and Fedora enforces SELinux.

GK_OS_NAME="Fedora"
GK_OS_VERSIONS="44 45"
GK_MANAGED_SNAPS=""
GK_EXTRA_CHROMIUM_POLICY_DIRS=""
# What blocks unfiltered browsers and Tor at the package manager.
GK_PIN_STEP="dnf exclude"

# shellcheck disable=SC1091
. "$KIT/lib/dnf.sh"

os_ensure_browser() {
  installed firefox || installed chromium || pkg_ensure firefox
}

# The apt pin's counterpart: dnf refuses these packages.
mod_apt_pin() {
  put "$KIT/system/dnf-exclude.conf" /etc/dnf/libdnf5.conf.d/90-tsfw-kit.conf
  config_add_component dnf-exclude
}

# The apt hook's counterpart: the self-check after every dnf transaction.
os_pkg_hook() {
  pkg_ensure libdnf5-plugin-actions
  put "$KIT/autoupdate/tsfw-kit.actions" /etc/dnf/libdnf5-plugins/actions.d/tsfw-kit.actions
}

# nsfw-guard's Python: onnxruntime has no wheels yet for the newest Python
# (3.15 on Fedora 45), so use 3.14 there, installed alongside it.
os_nsfw_python() {
  if python3 -c 'import sys; sys.exit(sys.version_info < (3, 15))' 2>/dev/null; then
    pkg_ensure python3.14 >&2
    have python3.14 && { echo python3.14; return; }
  fi
  echo python3
}

# os_label DIR TYPE: SELinux type for a folder and everything in it, kept
# across relabels (semanage), and checked.
os_label() {
  [ "$(getenforce 2>/dev/null)" = Disabled ] && return 0
  have semanage || pkg_ensure policycoreutils-python-utils >/dev/null
  if have semanage; then
    semanage fcontext -a -t "$2" "$1(/.*)?" 2>/dev/null || semanage fcontext -m -t "$2" "$1(/.*)?" || true
    restorecon -R "$1" || true
  else
    chcon -R -t "$2" "$1" || true
  fi
  [[ "$(stat -c %C "$1" 2>/dev/null)" == *":$2:"* ]] || warn "SELinux label $2 not set on $1"
}
