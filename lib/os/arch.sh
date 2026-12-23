# shellcheck shell=bash
# OS layer: Arch Linux (rolling). See lib/os/debian.sh for what a layer holds.
# Packages come from pacman (lib/pacman.sh); there's no offline bundle.

GK_OS_NAME="Arch Linux"
GK_OS_VERSIONS="rolling"
GK_MANAGED_SNAPS=""
GK_EXTRA_CHROMIUM_POLICY_DIRS=""
# What blocks unfiltered browsers and Tor at the package manager.
GK_PIN_STEP="pacman hook"

# shellcheck disable=SC1091
. "$KIT/lib/pacman.sh"

os_ensure_browser() {
  installed firefox || installed chromium || pkg_ensure firefox
}

# The apt pin's counterpart: a hook that makes pacman refuse these packages.
# In libalpm's own hook folder, which `pacman --hookdir` doesn't replace.
mod_apt_pin() {
  put "$KIT/system/pacman-block.hook" /usr/share/libalpm/hooks/00-tsfw-kit-block.hook
  config_add_component pacman-hook
}

# The apt hook's counterpart: the self-check after every pacman transaction.
os_pkg_hook() {
  put "$KIT/autoupdate/tsfw-kit.hook" /etc/pacman.d/hooks/zz-tsfw-kit-check.hook
}
