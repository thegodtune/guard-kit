# shellcheck shell=bash
# The install steps. Each runs inside `step` (subshell, errexit): a failure is
# recorded and the next step still runs. Order matters only where noted.

# --- packages -----------------------------------------------------------------
mod_packages() {
  pkg_ensure nftables dnsmasq-base "bind9-dnsutils|dnsutils" python3 python3-venv e2fsprogs ca-certificates
  # A browser the policies manage, if the machine has none at all.
  if ! installed firefox-esr && ! installed firefox && ! installed chromium; then
    pkg_ensure firefox-esr
  fi
  have python3 || { warn "python3 missing: most guards cannot run"; return 1; }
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

# --- apt pin: unfiltered browsers and Tor can't be installed ----------------------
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
B, E = "# >>> guard-kit", "# <<< guard-kit"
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
  python3 -m venv "$dest/venv"
  local pip=("$dest/venv/bin/pip" install -q --disable-pip-version-check)
  local py; py=$(python3 -c 'import sys;print("%d%d"%sys.version_info[:2])')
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
  for f in dnsmasq.conf extra-block.txt allow.txt; do put "$c/$f" "/etc/dns-guard/$f"; done
  for f in dns-guard.service dns-guard-update.service dns-guard-update.timer; do put "$c/$f" "/etc/systemd/system/$f"; done
  # Seed the lists (used when offline, replaced by the daily refresh online).
  install -d -m 755 /var/lib/dns-guard
  for f in ut1 doh-domains doh-ips; do
    [ -s "/var/lib/dns-guard/source-$f.txt" ] || cp "$KIT/data/dns-guard-$f.txt" "/var/lib/dns-guard/source-$f.txt"
  done
  # A stock dnsmasq service would take port 53 on every address.
  systemctl disable --now dnsmasq 2>/dev/null || true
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
  put "$a/guard-kit-check" /usr/local/sbin/guard-kit-check 755
  put "$a/99guard-kit" /etc/apt/apt.conf.d/99guard-kit
  put "$a/guard-kit-check.service" /etc/systemd/system/guard-kit-check.service
  put "$a/guard-kit-check.timer" /etc/systemd/system/guard-kit-check.timer
  systemctl daemon-reload
  systemctl enable --now guard-kit-check.timer >/dev/null 2>&1
  config_add_component autocheck
}

# --- optional: Claude standing request ------------------------------------------
mod_claude() {
  local tpl="$KIT/claude/standing-request.md" f
  for f in /etc/claude-code/CLAUDE.md "$GK_HOME/.claude/CLAUDE.md"; do
    install -d "$(dirname "$f")"
    unlock "$f"
    if [ -s "$f" ] && ! grep -q '^# Standing request' "$f"; then
      { echo; cat "$tpl"; } >> "$f"           # keep whatever else is there
    elif ! cmp -s "$tpl" "$f"; then
      install -m 644 "$tpl" "$f"
    fi
    [[ "$f" == "$GK_HOME"/* ]] && chown "$GK_USER:$GK_USER" "$f" "$(dirname "$f")"
    lock "$f"
  done
  config_set claude true
  config_add_component claude
}

# --- the installed copy the self-check compares against ------------------------
mod_install_copy() {
  [ -d "$GK_OPT" ] && find "$GK_OPT" ! -type l -exec chattr -i {} + 2>/dev/null || true
  rm -rf "$GK_OPT"; mkdir -p "$GK_OPT"
  tar -C "$KIT" --exclude=.git --exclude=bundle --exclude=__pycache__ -cf - . | tar -C "$GK_OPT" -xf -
  chown -R root:root "$GK_OPT"; chmod -R go-w "$GK_OPT"
  find "$GK_OPT" ! -type l -exec chattr +i {} + 2>/dev/null || true
}
