# shellcheck shell=bash
# The install steps. Each runs inside `step` (subshell, errexit): a failure is
# recorded and the next step still runs. Order matters only where noted.

# --- packages -----------------------------------------------------------------
mod_packages() {
  # ffmpeg: nsfw-guard reads every video with ffprobe and ffmpeg; without them it can check nothing.
  pkg_ensure nftables dnsmasq-base "bind9-dnsutils|dnsutils" python3 python3-venv e2fsprogs ca-certificates ffmpeg
  # A browser the policies manage, if the machine has none at all.
  os_ensure_browser
  have python3 || { warn "python3 missing: most guards cannot run"; return 1; }
  # A kernel updated without a restart (Arch removes the running kernel's
  # modules): nftables can't load until the machine restarts.
  [ -d "/usr/lib/modules/$(uname -r)" ] || [ -d "/lib/modules/$(uname -r)" ] \
    || warn "the kernel was updated and the machine hasn't restarted: the network blocks (nftables) start after a restart. Restart, then run the installer again."
  return 0
}

# --- facts --------------------------------------------------------------------
mod_detect() {
  install -d -m 755 "$GK_ETC" "$GK_STATE"
  config_set user "\"$GK_USER\""
  config_set kit "\"$GK_OPT\""
  config_set os "{\"id\": \"$GK_OS_ID\", \"version\": \"$GK_OS_VERSION\", \"arch\": \"$GK_ARCH\"}"
  detect_browsers
  python3 -I -c "import json; d=json.load(open('$GK_ETC/browsers.json')); print('  managed browsers:', ', '.join(d['managed']) or 'none found')"
}

# --- apt pin: unfiltered browsers and Tor can't be installed (dnf: lib/os/fedora.sh)
mod_apt_pin() {
  put "$KIT/system/apt-pin" /etc/apt/preferences.d/no-unfiltered-browsers
  config_add_component apt-pin
}

# --- browser policies ----------------------------------------------------------
mod_policies() {
  local d f
  while read -r d; do
    [ -n "$d" ] || continue
    for f in "$KIT"/system/policies/chromium/*.json; do put "$f" "$d/$(basename "$f")"; done
  done < <(browser_policy_dirs chromium)
  # Firefox and Zen read one shared policies.json each, which ExtensionGuard
  # also writes to: merge our keys in, never replace the file.
  local kind src
  for kind in firefox zen; do
    src="$KIT/system/policies/$kind.json"
    while read -r d; do
      [ -n "$d" ] || continue
      unlock "$d/policies.json"
      json_merge "$d/policies.json" "
want = json.load(open('$src'))['policies']
pol = doc.setdefault('policies', {})
for k, v in want.items():
    if k == 'WebsiteFilter':
        wf = pol.setdefault('WebsiteFilter', {})
        wf['Block'] = sorted(set(wf.get('Block', [])) | set(v.get('Block', [])))
    elif isinstance(v, dict) and isinstance(pol.get(k), dict):
        pol[k].update(v)
    else:
        pol[k] = v
"
      # Firefox's file is shared with ExtensionGuard, which must keep writing it.
      [ "$kind" = firefox ] && unlock "$d/policies.json"
    done < <(browser_policy_dirs "$kind")
  done
  config_add_component policies
}

# --- DNS lock: Cloudflare Families, before anything else touches DNS ------------
_check_family() {
  local r; r=$(resolver)
  [ -n "$r" ] || return 1
  if online; then
    [ "$(dns_status example.com | awk '{print $1}')" = NOERROR ] && \
    [ "$(dns_status pornhub.com | awk '{print $2}')" = 0.0.0.0 ]
  else
    return 0   # offline: nothing to ask; the config is in place
  fi
}
mod_dns_lock() {
  # Only on a fresh machine: once dns-guard is installed it owns this setting.
  if [ -f "$GK_ETC/dns-guard-active" ]; then say "  dns-guard already handles DNS"; return 0; fi
  set_system_dns_verified _check_family "${FAMILY_DNS[@]}" || { warn "could not verify Cloudflare Families DNS"; return 1; }
  config_add_component dns-lock
}

# --- egress-guard: DNS only to filtered servers; no DoT/VPN ports ---------------
mod_egress_guard() {
  have nft || { warn "nftables missing"; return 1; }
  put "$KIT/system/egress-guard.nft" /etc/egress-guard.nft
  put "$KIT/system/egress-guard.service" /etc/systemd/system/egress-guard.service
  nft -c -f /etc/egress-guard.nft
  systemctl daemon-reload
  systemctl reenable egress-guard >/dev/null 2>&1   # its [Install] target moved to sysinit.target
  systemctl restart egress-guard
  config_add_component egress-guard
}

# --- hosts blocklist ------------------------------------------------------------
mod_hosts() {
  local tmp; tmp=$(mktemp)
  python3 -I - "$KIT/system/hosts-blocklist" "$tmp" <<'PY'
import sys
B, E = "# >>> tsfw-kit", "# <<< tsfw-kit"
block = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
cur = open("/etc/hosts").read().splitlines()
out, skip = [], False
for l in cur:
    if l == B: skip = True
    elif l == E: skip = False
    elif not skip: out.append(l)
have = {tuple(l.split()[1:]) for l in out if l.strip() and not l.startswith("#")}
new = [l for l in block if tuple(l.split()[1:]) not in have]
if new:
    out += [B] + new + [E]
open(sys.argv[2], "w").write("\n".join(out) + "\n")
print(f"  {len(new)} adult domains")
PY
  # /etc/hosts may be a bind mount (containers): write in place.
  unlock /etc/hosts; cat "$tmp" > /etc/hosts; rm -f "$tmp"
  config_add_component hosts
}

# --- ExtensionGuard: keeps BlockNSFW/Sieve force-installed ----------------------
mod_extension_guard() {
  [ "$GK_ARCH" = amd64 ] || { warn "ExtensionGuard is built for amd64 only; skipped (browser policies still force the extensions)"; return 0; }
  local d=/opt/extension-guard
  put "$KIT/components/extension-guard/bin/guard" $d/guard 755
  put "$KIT/components/extension-guard/bin/extension-guard-status" $d/extension-guard-status 755
  put "$KIT/components/extension-guard/extension-ids.json" $d/extension-ids.json
  if systemctl cat ExtensionGuard >/dev/null 2>&1; then
    systemctl restart ExtensionGuard        # keeps its existing password
  elif [ -n "${GK_EG_PASSWORD:-}" ]; then
    $d/guard -config $d/extension-ids.json -password "$GK_EG_PASSWORD" install-service
  elif [ "${GK_YES:-0}" = 0 ] && [ -r /dev/tty ]; then
    say "  ExtensionGuard needs an uninstall password. It's what stands between a weak"
    say "  moment and switching it off: giving it to someone you trust makes it a real lock."
    $d/guard -config $d/extension-ids.json install-service < /dev/tty
  else
    # Unattended: a random password nobody knows. Turning ExtensionGuard off
    # then takes root and deliberate effort, like the rest of the kit.
    $d/guard -config $d/extension-ids.json -password "$(head -c 24 /dev/urandom | base64 | tr -d '/+=')" install-service
    say "  set a random uninstall password that nobody knows"
  fi
  config_add_component extension-guard
}

# --- nsfw-guard: offline video classifier ---------------------------------------
mod_nsfw_guard() {
  local src="$KIT/components/nsfw-guard" dest=/opt/nsfw-guard unit=/etc/systemd/system/nsfw-guard.service
  [ -d "$dest" ] && find "$dest" ! -type l -exec chattr -i {} + 2>/dev/null || true
  unlock "$unit"
  systemctl stop nsfw-guard 2>/dev/null || true
  rm -rf "$dest"; mkdir -p "$dest"
  cp -a "$src/guard.py" "$src/classifier.py" "$src/models" "$dest/"
  local python=python3; declare -F os_nsfw_python >/dev/null && python=$(os_nsfw_python)
  "$python" -m venv "$dest/venv"
  local pip=("$dest/venv/bin/pip" install -q --disable-pip-version-check)
  local py; py=$("$python" -c 'import sys;print("%d%d"%sys.version_info[:2])')
  # Wheels for this Python from the bundle; PyPI if online; pinned set first.
  if [ -n "$GK_BUNDLE" ] && [ -d "$GK_BUNDLE/wheels" ]; then
    "${pip[@]}" --no-index --find-links "$GK_BUNDLE/wheels" -r "$src/requirements.txt" 2>/dev/null \
      || "${pip[@]}" --no-index --find-links "$GK_BUNDLE/wheels" nudenet==3.4.2 2>/dev/null || true
  fi
  if ! "$dest/venv/bin/python" -c 'import nudenet' 2>/dev/null && online; then
    "${pip[@]}" -r "$src/requirements.txt" 2>/dev/null || "${pip[@]}" nudenet==3.4.2 || true
  fi
  "$dest/venv/bin/python" -c 'import nudenet, onnxruntime' 2>/dev/null \
    || { warn "nsfw-guard: no Python packages for Python $py (offline and no bundle wheels)"; rm -rf "$dest"; return 1; }
  chown -R root:root "$dest"; chmod -R go-w "$dest"
  "$dest/venv/bin/python" -m compileall -q "$dest" >/dev/null || true
  install -d -m 700 /var/lib/nsfw-guard
  write "$unit" <<'UNIT'
[Unit]
Description=nsfw-guard: block and remove explicit videos (offline)
After=local-fs.target

[Service]
ExecStart=/opt/nsfw-guard/venv/bin/python -u /opt/nsfw-guard/guard.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable --now nsfw-guard >/dev/null 2>&1
  find "$dest" ! -type l -exec chattr +i {} + 2>/dev/null || true
  config_add_component nsfw-guard
}

# --- Docker: containers get filtered DNS ---------------------------------------
mod_docker() {
  if ! have dockerd && ! systemctl cat docker >/dev/null 2>&1; then say "  Docker not installed; skipped"; return 0; fi
  install -d /etc/docker
  python3 -I - <<'PY'
import json, os
p = "/etc/docker/daemon.json"
try:
    cfg = json.load(open(p))
except Exception:
    cfg = {}
if cfg.get("dns") != ["1.1.1.3", "1.0.0.3"]:
    cfg["dns"] = ["1.1.1.3", "1.0.0.3"]
    json.dump(cfg, open(p, "w"), indent=2)
    print("  restarting Docker (containers with a restart policy come back)")
    os.system("systemctl restart docker")
PY
  config_add_component docker
}

# --- tor-guard: Tor, unmanaged browsers, Tor relays ----------------------------
mod_tor_guard() {
  local c="$KIT/components/tor-guard"
  put "$c/flatpak-tor-filter" /etc/flatpak/tor-guard.filter
  if have flatpak; then
    local r; for r in $(flatpak remotes --system --columns=name 2>/dev/null); do
      flatpak remote-modify --system --filter=/etc/flatpak/tor-guard.filter "$r" || warn "flatpak filter on $r"
    done
  fi
  # Seed the relay/site lists so the network block is up even offline.
  install -d -m 700 /var/lib/tor-guard
  [ -s /var/lib/tor-guard/relays.json ] || cp "$KIT/data/tor-guard-relays.json" /var/lib/tor-guard/relays.json
  [ -s /var/lib/tor-guard/sites.json ] || cp "$KIT/data/tor-guard-sites.json" /var/lib/tor-guard/sites.json
  # hosts entries for the Tor/Tails/Whonix download sites
  local tmp; tmp=$(mktemp)
  sed '/^# >>> tor-guard$/,/^# <<< tor-guard$/d' /etc/hosts > "$tmp"; cat "$c/hosts-block" >> "$tmp"
  unlock /etc/hosts; cat "$tmp" > /etc/hosts; rm -f "$tmp"
  put "$c/tor-guard.py" /opt/tor-guard/tor-guard.py
  put "$c/tor-guard.service" /etc/systemd/system/tor-guard.service
  systemctl daemon-reload
  systemctl enable tor-guard >/dev/null 2>&1
  systemctl restart tor-guard
  config_add_component tor-guard
}

# --- dns-guard: proxies, cloud browsers, DoH; becomes the system DNS -----------
_check_dns_guard_local() {
  [ "$(dns_status croxyproxy.com 127.0.0.2 | awk '{print $1}')" = NXDOMAIN ] || return 1
  online || return 0
  [ "$(dns_status example.com 127.0.0.2 | awk '{print $1}')" = NOERROR ]
}
_check_dns_guard_system() {
  # Proves lookups really pass through dns-guard: only it says NXDOMAIN here.
  [ "$(dns_status croxyproxy.com | awk '{print $1}')" = NXDOMAIN ] || return 1
  online || return 0
  [ "$(dns_status example.com | awk '{print $1}')" = NOERROR ] && \
  [ "$(dns_status pornhub.com | awk '{print $2}')" = 0.0.0.0 ]
}
mod_dns_guard() {
  have dnsmasq || { warn "dnsmasq missing: proxy-site block not installed; DNS stays on Cloudflare Families"; return 1; }
  local c="$KIT/components/dns-guard" f
  put "$c/update.py" /opt/dns-guard/update.py
  put "$c/upstream.py" /opt/dns-guard/upstream.py
  for f in dnsmasq.conf unbound.conf extra-block.txt allow.txt; do put "$c/$f" "/etc/dns-guard/$f"; done
  # Social media chosen at install (choose_social): only ever grows.
  if [ -n "${GK_SOCIAL_GROUPS:-}" ]; then
    printf '%s\n' "$GK_SOCIAL_GROUPS" | write "$GK_ETC/social-groups"
    local g; mapfile -t g < <(printf '%s\n' "$GK_SOCIAL_GROUPS")
    { echo "# Chosen at install: $(printf '%s\n' "$GK_SOCIAL_GROUPS" | paste -sd, | sed 's/,/, /g')"
      social_domains "${g[@]}"; } | write /etc/dns-guard/social-block.txt
    config_set social_groups "$(printf '%s\n' "$GK_SOCIAL_GROUPS" | python3 -Ic 'import json,sys;print(json.dumps(sys.stdin.read().split("\n")[:-1]))')"
  fi
  for f in dns-guard.service dns-guard-update.service dns-guard-update.timer dns-guard-tls.service dns-guard-upstream.service; do put "$c/$f" "/etc/systemd/system/$f"; done
  # Seed the lists (used when offline, replaced by the daily refresh online).
  install -d -m 755 /var/lib/dns-guard
  # SELinux (Fedora): the confined dnsmasq and nft read these lists, and both
  # may read configuration (etc_t); new files here inherit it.
  declare -F os_label >/dev/null && os_label /var/lib/dns-guard etc_t
  for f in ut1 doh-domains doh-ips bypass; do
    [ -s "/var/lib/dns-guard/source-$f.txt" ] || cp "$KIT/data/dns-guard-$f.txt" "/var/lib/dns-guard/source-$f.txt"
  done
  # A stock dnsmasq service would take port 53 on every address.
  systemctl disable --now dnsmasq 2>/dev/null || true
  # Families over TLS (unbound). Plain DNS to Families until it's shown to
  # work, and wherever it can't (dns-guard-upstream switches between them).
  local had_unbound=0; installed unbound && had_unbound=1
  pkg_ensure unbound
  # The distro's own unbound service, if installing it started one: not ours.
  [ $had_unbound = 1 ] || systemctl disable --now unbound.service unbound-resolvconf.service >/dev/null 2>&1 || true
  local ca="" c
  for c in /etc/ssl/certs/ca-certificates.crt /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
    [ -s "$c" ] && { ca=$c; break; }
  done
  [ -n "$ca" ] || warn "no CA certificates found: DNS over TLS can't check Cloudflare's certificate (plain DNS to Families instead)"
  printf 'server:\n  tls-cert-bundle: "%s"\n' "$ca" > /var/lib/dns-guard/unbound-ca.conf
  # AppArmor (Debian, Ubuntu): unbound's profile reads only /etc/unbound;
  # let it read dns-guard's config and the CA certificates too.
  if [ -f /etc/apparmor.d/usr.sbin.unbound ]; then
    local aa=/etc/apparmor.d/local/usr.sbin.unbound
    if ! grep -q 'tsfw-kit' "$aa" 2>/dev/null; then
      printf '%s\n' "# tsfw-kit: dns-guard-tls (unbound with dns-guard's config)" \
        "/etc/dns-guard/ r," "/etc/dns-guard/unbound.conf r," "/var/lib/dns-guard/unbound-ca.conf r," \
        "/etc/ssl/certs/ r," "/etc/ssl/certs/** r," "/usr/share/ca-certificates/** r," >> "$aa"
    fi
    have apparmor_parser && { apparmor_parser -r /etc/apparmor.d/usr.sbin.unbound 2>/dev/null || warn "couldn't reload unbound's AppArmor profile"; }
  fi
  [ -s /var/lib/dns-guard/upstream.conf ] || printf '# Cloudflare Families, plain DNS (until TLS is shown to work)\nserver=1.1.1.3\nserver=1.0.0.3\nserver=2606:4700:4700::1113\nserver=2606:4700:4700::1003\n' > /var/lib/dns-guard/upstream.conf
  systemctl daemon-reload
  python3 -I /opt/dns-guard/update.py --no-restart
  systemctl enable dns-guard >/dev/null 2>&1
  systemctl restart dns-guard
  if ! wait_dns _check_dns_guard_local 30; then
    warn "dns-guard didn't answer correctly; DNS stays on Cloudflare Families"
    systemctl disable --now dns-guard 2>/dev/null || true
    return 1
  fi
  if set_system_dns_verified _check_dns_guard_system 127.0.0.2; then
    touch "$GK_ETC/dns-guard-active"
    systemctl enable --now dns-guard-update.timer >/dev/null 2>&1
    config_add_component dns-guard
    if have unbound; then
      systemctl enable dns-guard-tls dns-guard-upstream >/dev/null 2>&1
      systemctl restart dns-guard-tls dns-guard-upstream
      config_add_component dns-tls
      local i; for i in $(seq 1 20); do grep -q '^server=127.0.0.3' /var/lib/dns-guard/upstream.conf && break; sleep 1; done
      if grep -q '^server=127.0.0.3' /var/lib/dns-guard/upstream.conf; then say "  upstream: Cloudflare Families over TLS"
      else say "  upstream: Cloudflare Families, plain DNS for now (TLS couldn't get out yet; retried every 30 seconds)"; fi
    else
      warn "unbound missing: DNS goes to Cloudflare Families unencrypted"
    fi
  else
    # Fail closed: back to Cloudflare Families, which still blocks adult sites.
    warn "system DNS would not go through dns-guard; reverted to Cloudflare Families"
    set_system_dns "${FAMILY_DNS[@]}"
    systemctl disable --now dns-guard 2>/dev/null || true
    rm -f "$GK_ETC/dns-guard-active"
    return 1
  fi
}

# --- after-update self-check ----------------------------------------------------
mod_autocheck() {
  local a="$KIT/autoupdate"
  put "$a/tsfw-kit-check" /usr/local/sbin/tsfw-kit-check 755
  if declare -F os_pkg_hook >/dev/null; then os_pkg_hook; else put "$a/99tsfw-kit" /etc/apt/apt.conf.d/99tsfw-kit; fi
  put "$a/tsfw-kit-check.service" /etc/systemd/system/tsfw-kit-check.service
  put "$a/tsfw-kit-check.timer" /etc/systemd/system/tsfw-kit-check.timer
  systemctl daemon-reload
  systemctl enable --now tsfw-kit-check.timer >/dev/null 2>&1
  config_add_component autocheck
}

# --- AI agents: a standing request not to help weaken any of this --------------
# Written, locked, wherever the common coding agents read global instructions,
# for every person with a login here (and /etc/skel for new ones), plus copies
# inside the kit's own folders for an agent that is opened there. Anything else
# already in those files is kept; only tsfw-kit's marked block is replaced.
GK_AGENT_FILES=(
  .claude/CLAUDE.md                          # Claude Code
  .codex/AGENTS.md .codex/AGENTS.override.md # Codex CLI (the override wins if present)
  .gemini/GEMINI.md                          # Gemini CLI
  .qwen/QWEN.md                              # Qwen Code
  .copilot/copilot-instructions.md           # GitHub Copilot CLI
  .config/opencode/AGENTS.md                 # opencode
  .config/amp/AGENTS.md .config/AGENTS.md    # Amp
  .config/goose/.goosehints                  # Goose
  .codeium/windsurf/memories/global_rules.md # Windsurf
  Documents/Cline/Rules/tsfw-kit.md         # Cline
  .kiro/steering/tsfw-kit.md                # Kiro
)
GK_AGENT_DIR_FILES=(AGENTS.md CLAUDE.md GEMINI.md QWEN.md)

# agents_put FILE REQUEST OWNER: FILE = what was there (minus any earlier
# tsfw-kit block) + REQUEST between markers, then locked.
agents_put() {
  local f=$1 req=$2 owner=$3 tmp; tmp=$(mktemp)
  [ -L "$f" ] && rm -f "$f"
  unlock "$f"
  # Earlier copies: a marked block, or (older installs) everything from the
  # "# Standing request" heading on, which was always at the end.
  [ -f "$f" ] && awk '/^<!-- (tsfw|guard)-kit:begin/{skip=1;next} /^<!-- (tsfw|guard)-kit:end/{skip=0;next}
    !skip && /^# Standing request/{old=1} !skip && !old' "$f" \
    | sed -e :a -e '/^\n*$/{$d;N;ba' -e '}' > "$tmp"
  { [ -s "$tmp" ] && echo
    echo "<!-- tsfw-kit:begin (installed by tsfw-kit; locked) -->"
    cat "$req"
    echo "<!-- tsfw-kit:end -->"; } >> "$tmp"
  put "$tmp" "$f" 644 "$owner"
  rm -f "$tmp"
}

mod_agents() {
  local req=$GK_ETC/agents-request.md src u home rel d f locked written=()
  # The request: one given with --agents-request is kept for later re-runs.
  if [ -n "${GK_AGENTS_REQUEST:-}" ]; then
    [ -s "$GK_AGENTS_REQUEST" ] || { echo "--agents-request: $GK_AGENTS_REQUEST is empty or missing"; return 1; }
    src=$GK_AGENTS_REQUEST; : | write "$GK_ETC/agents-request.custom"
  elif [ -f "$GK_ETC/agents-request.custom" ] && [ -s "$req" ]; then
    src=$req
  else
    src=$KIT/agents/standing-request.md
  fi
  [ "$src" = "$req" ] || put "$src" "$req"

  { [ -n "${GK_USER:-}" ] && getent passwd "$GK_USER"
    getent passwd | awk -F: '$3>=1000 && $3<60000 && $7 !~ /(nologin|false)$/'; } \
  | cut -d: -f1,6 | sort -u > "$GK_STATE/agent-users"
  while IFS=: read -r u home; do
    [ -n "$home" ] && [ "$home" != / ] && [ -d "$home" ] || continue
    for rel in "${GK_AGENT_FILES[@]}"; do
      d=$(dirname "$home/$rel")
      runuser -u "$u" -- mkdir -p "$d" 2>/dev/null || { warn "skipped $home/$rel: $u can't create its folder"; continue; }
      # Root writes here: never through a symlink out of the home folder.
      [[ "$(realpath -e "$d" 2>/dev/null)/" == "$(realpath -e "$home")"/* ]] \
        || { warn "skipped $home/$rel: its folder leads outside $home"; continue; }
      agents_put "$home/$rel" "$req" "$u"; written+=("$home/$rel")
    done
  done < "$GK_STATE/agent-users"
  for rel in "${GK_AGENT_FILES[@]}"; do
    install -d "$(dirname "/etc/skel/$rel")"; agents_put "/etc/skel/$rel" "$req" root
  done
  agents_put /etc/claude-code/CLAUDE.md "$req" root; written+=(/etc/claude-code/CLAUDE.md)

  for d in "$GK_OPT" "$GK_ETC" /opt/nsfw-guard /opt/tor-guard /opt/dns-guard /opt/extension-guard /etc/dns-guard; do
    [ -d "$d" ] || continue
    locked=0; lsattr -d "$d" 2>/dev/null | cut -d' ' -f1 | grep -q i && locked=1
    chattr -i "$d" 2>/dev/null || true
    for f in "${GK_AGENT_DIR_FILES[@]}"; do agents_put "$d/$f" "$req" root; written+=("$d/$f"); done
    [ $locked = 1 ] && chattr +i "$d" 2>/dev/null || true
  done

  config_set agent_files "$(printf '%s\n' "${written[@]}" | python3 -Ic 'import json,sys;print(json.dumps([l for l in sys.stdin.read().split("\n") if l]))')"
  config_add_component agents
  say "  standing request in ${#written[@]} files ($(wc -l < "$GK_STATE/agent-users") account(s), system, kit folders)"
}

# --- the installed copy the self-check compares against ------------------------
mod_install_copy() {
  [ -d "$GK_OPT" ] && find "$GK_OPT" ! -type l -exec chattr -i {} + 2>/dev/null || true
  rm -rf "$GK_OPT"; mkdir -p "$GK_OPT"
  tar -C "$KIT" --exclude=.git --exclude=bundle --exclude=__pycache__ -cf - . | tar -C "$GK_OPT" -xf -
  chown -R root:root "$GK_OPT"; chmod -R go-w "$GK_OPT"
  find "$GK_OPT" ! -type l -exec chattr +i {} + 2>/dev/null || true
}

# --- the rename: guard-kit -> tsfw-kit --------------------------------------------
# migrate_guard_kit runs before any step: settings and state move to the new
# names, and the old paths become symlinks so the old checker and services
# keep working mid-install. retire_guard_kit runs last, once tsfw-kit-check is
# running: only then does the old one go. Nothing is ever left unchecked.
GK_OLD_ETC=/etc/guard-kit GK_OLD_STATE=/var/lib/guard-kit GK_OLD_OPT=/opt/guard-kit
migrate_guard_kit() {
  local old new locked
  for old in "$GK_OLD_ETC:$GK_ETC" "$GK_OLD_STATE:$GK_STATE"; do
    new=${old#*:}; old=${old%%:*}
    [ -d "$old" ] && [ ! -L "$old" ] && [ ! -e "$new" ] || continue
    # Re-lock exactly what was locked before the move.
    mapfile -t locked < <(lsattr -R "$old" 2>/dev/null | awk -v o="$old/" -v n="$new/" '$1 ~ /^[-a-zA-Z]+$/ && $1 ~ /i/ {sub("^" o, n, $2); print $2}')
    chattr -R -i "$old" 2>/dev/null || true
    mv "$old" "$new" && ln -s "$new" "$old"
    lock "${locked[@]}"
    say "  moved $old to $new"
  done
  # Same DNS settings under the new name: system DNS never changes.
  old=/etc/systemd/resolved.conf.d/90-guard-kit.conf
  if [ -f "$old" ] && [ ! -e "$RESOLVED_CONF" ]; then unlock "$old"; mv "$old" "$RESOLVED_CONF"; lock "$RESOLVED_CONF"; fi
  if grep -qx '# >>> guard-kit' /etc/hosts 2>/dev/null; then
    unlock /etc/hosts
    sed -i 's/^# >>> guard-kit$/# >>> tsfw-kit/; s/^# <<< guard-kit$/# <<< tsfw-kit/' /etc/hosts
    lock /etc/hosts
  fi
  return 0
}
mod_retire_guard_kit() {
  [ -e "$GK_OLD_ETC" ] || [ -e "$GK_OLD_OPT" ] || [ -e /usr/local/sbin/guard-kit-check ] || { say "  nothing from guard-kit left"; return 0; }
  active tsfw-kit-check.timer || { warn "tsfw-kit-check isn't running yet; guard-kit's checker stays until it is"; return 1; }
  systemctl disable --now guard-kit-check.timer guard-kit-check.service >/dev/null 2>&1 || true
  local f u home
  for f in /usr/local/sbin/guard-kit-check /etc/apt/apt.conf.d/99guard-kit \
           /etc/systemd/system/guard-kit-check.service /etc/systemd/system/guard-kit-check.timer; do
    unlock "$f"; rm -f "$f"
  done
  systemctl daemon-reload
  # The AI agents' request under its old file names (the new ones are in place).
  while IFS=: read -r u home; do
    for f in "$home/Documents/Cline/Rules/guard-kit.md" "$home/.kiro/steering/guard-kit.md"; do
      [ -f "$f" ] && [ ! -L "$f" ] && grep -q '^<!-- guard-kit:begin' "$f" && { unlock "$f"; rm -f "$f"; }
    done
  done < <(cat "$GK_STATE/agent-users" 2>/dev/null; echo ":/etc/skel")
  [ -L "$GK_OLD_ETC" ] && rm -f "$GK_OLD_ETC"
  [ -L "$GK_OLD_STATE" ] && rm -f "$GK_OLD_STATE"
  [ -d "$GK_OLD_OPT" ] && { chattr -R -i "$GK_OLD_OPT" 2>/dev/null || true; rm -rf "$GK_OLD_OPT"; }
  rm -rf /var/cache/guard-kit
  say "  guard-kit's old checker and files removed; tsfw-kit-check is in charge"
}
