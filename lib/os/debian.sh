# shellcheck shell=bash
# OS layer: Debian. What differs from one distro to the next lives in one file
# per distro (lib/os/*.sh); the installer loads the one for this machine
# (load_os_layer in detect.sh). Everything else is shared.

GK_OS_NAME="Debian"
GK_OS_VERSIONS="12 13 14"
# Snap browsers the policies manage (NAME=executable inside the snap): none here,
# so tor-guard removes any browser snap.
GK_MANAGED_SNAPS=""
# Chromium policy folders besides /etc/chromium/policies/managed.
GK_EXTRA_CHROMIUM_POLICY_DIRS=""

# os_ensure_browser: a browser the policies manage, if the machine has none.
os_ensure_browser() {
  if ! installed firefox-esr && ! installed firefox && ! installed chromium; then
    pkg_ensure firefox-esr
  fi
}
