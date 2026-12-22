# shellcheck shell=bash
# OS layer: Ubuntu (LTS). See lib/os/debian.sh for what a layer holds.

GK_OS_NAME="Ubuntu"
GK_OS_VERSIONS="22.04 24.04 26.04"
# Ubuntu's Firefox and Chromium are snaps (the apt packages only install the
# snap). They read the policies, so they're managed: tor-guard lets them run
# and keeps them, as long as they came from the store.
GK_MANAGED_SNAPS="firefox=usr/lib/firefox/firefox chromium=usr/lib/chromium-browser/chrome"
# The Chromium snap reads its policies here.
GK_EXTRA_CHROMIUM_POLICY_DIRS="/etc/chromium-browser/policies/managed"

os_ensure_browser() {
  [ -d /snap/firefox ] || [ -d /snap/chromium ] || installed firefox-esr && return 0
  have snap || pkg_ensure snapd
  if have snap && online; then
    say "  installing Firefox (snap)"
    snap install firefox >/dev/null || warn "Firefox snap could not be installed"
  else
    warn "no browser installed, and Firefox (a snap here) needs a connection"
  fi
}
