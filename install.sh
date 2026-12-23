#!/bin/bash
# tsfw-kit installer: blocks pornography on a Linux machine, at every layer.
#
#   sudo ./install.sh [--yes] [--bundle DIR] [--block-social] [--user NAME] [--force]
#
#   --yes          don't ask for confirmation
#   --bundle DIR   offline bundle to install packages from (found automatically
#                  next to the kit or on a mounted USB drive)
#   --block-social block, whole, all the social media that allows adult
#                  content (Reddit, X, Bluesky, Tumblr, Telegram...) without
#                  asking. Without it you're asked (unless --yes). Once a site
#                  is blocked it stays blocked on every later re-run.
#   --social-allow LIST
#                  with --block-social: leave these unblocked, e.g. "Telegram,X"
#   --agents-request FILE
#                  your own wording for the standing request AI agents get
#                  (kept for later re-runs; default: agents/standing-request.md)
#   --user NAME    the person this machine's notifications go to (default: the
#                  account that ran sudo)
#   --force        try anyway on an OS this kit hasn't been tested on
#   --extension-guard-password PW
#                  ExtensionGuard's uninstall password (otherwise you're asked;
#                  with --yes and no terminal, a random one nobody knows)
#   --company-vpn HOST:PORT/PROTO,...
#                  company-issued machines only, FIRST install only: allow
#                  OpenVPN to these servers (e.g. vpn.example.com:1194/udp).
#                  A re-run can never add or widen it. DNS stays filtered.
#   --company-dns IP,...  --company-domains DOMAIN,...
#                  with --company-vpn: the company's DNS server (through the
#                  VPN) answers these internal domains, and nothing else
#   --remove-company-vpn
#                  take a company VPN allowance away again
#
# Safe to re-run. Works offline with a bundle. Never stops halfway: a step that
# can't be done is reported, the rest still install, and DNS always ends up
# filtered.
set -uo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
for f in common detect packages dns modules company-vpn; do
  # shellcheck disable=SC1090
  . "$KIT/lib/$f.sh"
done

GK_CV_SERVERS= GK_CV_DNS= GK_CV_DOMAINS= GK_CV_REMOVE=0
YES=0 FORCE=0 GK_SOCIAL=0 GK_SOCIAL_ALLOW= GK_BUNDLE_ARG="" GK_USER="${SUDO_USER:-}" GK_EG_PASSWORD="${GK_EG_PASSWORD:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1 ;;
    --block-social) GK_SOCIAL=1 ;;
    --social-allow) GK_SOCIAL_ALLOW=$2; shift ;;
    --with-claude) ;;   # older option: AI agents now always get the request
    --agents-request) GK_AGENTS_REQUEST=$(realpath -e "$2") || exit 64; export GK_AGENTS_REQUEST; shift ;;
    --force) FORCE=1 ;;
    --bundle) GK_BUNDLE_ARG=$2; shift ;;
    --user) GK_USER=$2; shift ;;
    --extension-guard-password) GK_EG_PASSWORD=$2; shift ;;
    --company-vpn) GK_CV_SERVERS=$2; shift ;;
    --company-dns) GK_CV_DNS=$2; shift ;;
    --company-domains) GK_CV_DOMAINS=$2; shift ;;
    --remove-company-vpn) GK_CV_REMOVE=1 ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    *) echo "unknown option: $1"; exit 64 ;;
  esac
  shift
done
GK_YES=$YES
export GK_BUNDLE_ARG KIT GK_YES GK_EG_PASSWORD GK_CV_REMOVE

[ "$(id -u)" = 0 ] || { echo "Run with sudo: sudo $0 $*"; exit 1; }
[ "$GK_USER" = root ] && GK_USER=""
if [ -n "$GK_USER" ] && ! id "$GK_USER" >/dev/null 2>&1; then echo "No such user: $GK_USER"; exit 1; fi
GK_HOME=""; [ -n "$GK_USER" ] && GK_HOME=$(getent passwd "$GK_USER" | cut -d: -f6)
export GK_USER GK_HOME

detect_os
load_os_layer
if ! os_supported; then
  echo "This kit is tested on Debian 12, 13 and 14, Ubuntu 22.04, 24.04 and 26.04, Fedora 44 and 45, and Arch Linux; this is ${GK_OS_ID} ${GK_OS_VERSION}."
  [ $FORCE = 1 ] || { echo "Nothing was changed. Use --force to try anyway."; exit 1; }
fi

# Social media that allows adult content: which to block. Asked once; a re-run
# keeps every earlier choice and can only add to it.
choose_social() {
  local all prev chosen="" ans i n sel
  mapfile -t all < <(social_groups)
  prev=$(cat "$GK_ETC/social-groups" 2>/dev/null || cat /etc/guard-kit/social-groups 2>/dev/null)
  if [ $GK_SOCIAL = 1 ]; then
    for i in "${all[@]}"; do
      [[ ",${GK_SOCIAL_ALLOW// /}," == *",$i,"* ]] || chosen+="$i"$'\n'
    done
  elif [ -z "$prev" ] && [ $YES = 0 ] && [ -r /dev/tty ]; then
    echo
    echo "Social media that allows adult content: $(printf '%s, ' "${all[@]}" | sed 's/, $//')."
    printf 'Block all of them? [Y/n] '; read -r ans < /dev/tty
    if [[ ! "$ans" =~ ^[Nn] ]]; then
      chosen=$(printf '%s\n' "${all[@]}")
    elif have whiptail; then
      local items=(); for i in "${all[@]}"; do items+=("$i" "$(social_domains "$i" | head -1)" ON); done
      # Cancelled = nothing unticked: all blocked.
      sel=$(whiptail --title "tsfw-kit: social media" --checklist \
        "All of these will be blocked. Untick (space) the ones you DON'T want blocked, then press Enter." \
        20 72 ${#all[@]} "${items[@]}" 3>&1 1>/dev/tty 2>&3 < /dev/tty) || sel=$(printf '"%s" ' "${all[@]}")
      for i in "${all[@]}"; do [[ "$sel" == *"\"$i\""* ]] && chosen+="$i"$'\n'; done
    else
      n=0; for i in "${all[@]}"; do n=$((n+1)); echo "  $n) $i"; done
      printf "Numbers of the ones you DON'T want blocked (e.g. 1 5), or Enter to block all: "; read -r ans < /dev/tty
      n=0; for i in "${all[@]}"; do n=$((n+1)); [[ " $ans " == *" $n "* ]] || chosen+="$i"$'\n'; done
    fi
  fi
  # Never fewer than before, in the list's own order.
  GK_SOCIAL_GROUPS=$(for i in "${all[@]}"; do printf '%s\n%s\n' "$chosen" "$prev" | grep -qxF "$i" && echo "$i"; done)
  export GK_SOCIAL_GROUPS
}
choose_social
# Checked now, before anything changes: refused outright unless this is the first install.
if [ $GK_CV_REMOVE = 1 ] && [ -n "$GK_CV_SERVERS" ]; then echo "--company-vpn and --remove-company-vpn: pick one."; exit 64; fi
company_vpn_parse

cat <<EOF

tsfw-kit will set this machine up so pornography can't be reached:

  - browsers: Chromium, Firefox and Zen get enforced policies (BlockNSFW and
    Sieve extensions, no private windows, filtered DNS). Any other browser
    (Brave, Chrome, Tor Browser, Flatpaks, AppImages...) is stopped and removed.
  - DNS: everything goes through Cloudflare Families plus a block on ~124,000
    proxy, VPN, cloud-browser and encrypted-DNS sites. VPN and DNS-bypass ports are
    blocked. Docker containers get the same filtering.
  - Tor is blocked at every level; explicit videos on disk are deleted.
  - Settings are locked (chattr +i) and services restart themselves.
$( [ -n "$GK_SOCIAL_GROUPS" ] && echo "  - Social media blocked whole: $(printf '%s\n' "$GK_SOCIAL_GROUPS" | paste -sd, | sed 's/,/, /g').
    This can't be switched off later." )
  - AI agents (Claude Code, Codex, Gemini CLI, Copilot CLI and others) get a
    locked standing request to decline helping weaken or get around any of this.
$(company_vpn_summary)

It is meant for your own computer, or one you look after with its user's
knowledge (for example a child's). There is deliberately no uninstaller.

EOF
if [ $YES = 0 ]; then
  if [ ! -r /dev/tty ]; then echo "No terminal to confirm on; re-run with --yes."; exit 1; fi
  printf 'Type YES to continue: '; read -r answer < /dev/tty
  [ "$answer" = YES ] || { echo "Nothing was changed."; exit 1; }
fi

migrate_guard_kit   # a machine set up before the rename
install -d -m 755 "$GK_ETC" "$GK_STATE"
: > "$GK_STATUS"
find_bundle
say ""
say "OS: ${GK_OS_NAME:-$GK_OS_ID} $GK_OS_VERSION ($GK_ARCH)  |  network: $(online && echo online || echo offline)  |  bundle: ${GK_BUNDLE:-none}"

step "packages"                         mod_packages
step "detect browsers"                  mod_detect
step "${GK_PIN_STEP:-apt pin}"            mod_apt_pin
step "browser policies"                 mod_policies
step "DNS lock (Cloudflare Families)"   mod_dns_lock
step "egress-guard"                     mod_egress_guard
step "hosts blocklist"                  mod_hosts
step "ExtensionGuard"                   mod_extension_guard
step "nsfw-guard"                       mod_nsfw_guard
step "Docker"                           mod_docker
step "tor-guard"                        mod_tor_guard
step "dns-guard"                        mod_dns_guard
step "company VPN"                      mod_company_vpn
step "after-update check"               mod_autocheck
step "installed copy"                   mod_install_copy
step "AI agents' standing request"      mod_agents
step "retire guard-kit (old name)"      mod_retire_guard_kit

say ""
say "######## self-test"
/usr/local/sbin/tsfw-kit-check --no-notify || true

say ""
say "######## summary"
failed=$(grep -c '^FAILED|' "$GK_STATUS"); degraded=$(grep -c '^degraded|' "$GK_STATUS")
grep -E '^(FAILED|degraded)\|' "$GK_STATUS" | while IFS='|' read -r st name note; do say "  $st: $name ${note:+- $note}"; done
# Say plainly whether DNS, the layer everything else leans on, is filtered.
if grep -qE '^ok\|(dns-guard|DNS lock)' "$GK_STATUS" || [ -f "$GK_ETC/dns-guard-active" ]; then dns_ok=1; else dns_ok=0; fi
if [ "$failed" = 0 ] && [ "$degraded" = 0 ]; then
  say "  Everything installed. You're protected."
elif [ $dns_ok = 1 ]; then
  say "  Installed with the issues above. DNS is filtered and every step not listed is active."
  say "  Re-run this installer once they're fixed (for example when online, or with the offline bundle)."
else
  say "  NOT PROTECTED YET: DNS filtering could not be set up (see above)."
  say "  Re-run this installer with the offline bundle (--bundle DIR) or while online."
fi
say "  Full log of each step: $GK_STATUS"
[ "$failed" = 0 ] || exit 2
