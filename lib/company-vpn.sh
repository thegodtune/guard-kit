# shellcheck shell=bash
# The company VPN allowance (--company-vpn), for company-issued machines only.
#
# VPNs stay blocked. The one exception: OpenVPN to the servers the company's
# admin names, given at the FIRST install and never added later (a re-run
# keeps it or, with --remove-company-vpn, takes it away; it can't add or
# change it). Traffic through the tunnel stays filtered: DNS still goes through
# dns-guard, the DNS the VPN pushes is ignored, and the company's own DNS
# server answers only the internal domains the admin names, asked by dns-guard
# alone (no other program can reach it on port 53).
#
# Machines without it get no file of it at all: egress-guard.nft and dns-guard's
# dnsmasq.conf stay byte-for-byte the same, and the allowance lives in
# drop-ins and add-on files that a re-run removes if they weren't given at
# the first install.

CV_JSON="$GK_ETC/company-vpn.json"
CV_NFT="$GK_ETC/company-vpn.nft"
CV_IPS="$GK_ETC/company-vpn-ips.nft"
CV_DNSMASQ="$GK_ETC/company-dns.conf"
CV_EGRESS_DROPIN=/etc/systemd/system/egress-guard.service.d/company-vpn.conf
CV_DNS_DROPIN=/etc/systemd/system/dns-guard.service.d/company-vpn.conf
CV_UNITS="tsfw-company-vpn.service tsfw-company-vpn.timer"
CV_REFRESH=/usr/local/sbin/tsfw-company-vpn-refresh

# first_install: true only on a machine no version of this kit has touched.
first_install() {
  [ ! -e "$GK_ETC" ] && [ ! -e /etc/guard-kit ] && [ ! -e "$GK_OPT" ] && [ ! -e /opt/guard-kit ] &&
    [ ! -e /etc/egress-guard.nft ] && ! nft list table inet egress_guard >/dev/null 2>&1
}

# _cv_blocked NAME: true if NAME or a domain it's under is on one of the kit's
# block lists (the snapshots here, and the live list once dns-guard runs).
_cv_blocked() {
  local name=${1,,} s lists=("$KIT"/data/dns-guard-{ut1,bypass,doh-domains}.txt "$KIT/components/dns-guard/extra-block.txt" "$KIT/components/dns-guard/social-block.txt")
  local suffixes=() d=$name
  while [[ $d == *.* ]]; do suffixes+=("$d"); d=${d#*.}; done
  for s in "${suffixes[@]}"; do
    grep -qxF "$s" "${lists[@]}" 2>/dev/null && return 0
    grep -qxF "address=/$s/" /var/lib/dns-guard/blocklist.conf 2>/dev/null && return 0
  done
  # Cloudflare Families blocks it (adult content): 0.0.0.0.
  if have dig && online; then
    [ "$(dig +short +time=2 +tries=2 @1.1.1.3 "$name" A 2>/dev/null | grep -E '^[0-9.]+$' | head -1)" = 0.0.0.0 ] && return 0
  fi
  return 1
}

# (Checked before packages are installed: plain bash, no python3 yet.)
# _cv_ip ADDR: an IPv4 or IPv6 address that isn't loopback, unspecified or multicast.
_cv_ip() {
  local a=${1,,} o
  # (no leading zeros: some tools read them as octal)
  if [[ $a =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]]; then
    for o in "${BASH_REMATCH[@]:1}"; do [ $((10#$o)) -le 255 ] || return 1; done
    o=$((10#${BASH_REMATCH[1]}))
    [ $o != 0 ] && [ $o != 127 ] && [ $o -lt 224 ]
  elif [[ $a == *:*:* && $a =~ ^[0-9a-f:]+$ && $a != *:::* && $(grep -o '::' <<<"$a" | wc -l) -le 1 ]]; then
    [[ $a != ::1 && $a != :: && $a != ff* ]]
  else
    return 1
  fi
}
_cv_host() { [[ $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]$ ]] && ! _cv_ip "$1"; }

# company_vpn_parse: check --company-vpn, --company-dns and --company-domains
# before anything is changed, and turn them into GK_CV_JSON. Exits on any
# problem: nothing is half-allowed.
company_vpn_parse() {
  [ -n "${GK_CV_SERVERS:-}${GK_CV_DNS:-}${GK_CV_DOMAINS:-}" ] || return 0
  local bad=0 s host port proto d
  _cv_err() { echo "--company-vpn: $*"; bad=1; }
  [ -n "${GK_CV_SERVERS:-}" ] || _cv_err "--company-dns and --company-domains need --company-vpn"
  if ! first_install; then
    echo "--company-vpn can only be given at the first install on a machine; this one already has"
    echo "tsfw-kit (or guard-kit). A re-run can't add a VPN. Nothing was changed."
    exit 1
  fi
  local servers=() domains=() dnss=()
  IFS=, read -ra servers <<<"${GK_CV_SERVERS// /}"
  IFS=, read -ra dnss <<<"${GK_CV_DNS// /}"
  IFS=, read -ra domains <<<"${GK_CV_DOMAINS// /}"
  [ ${#servers[@]} -le 8 ] || _cv_err "at most 8 servers"
  for s in "${servers[@]}"; do
    s=${s,,}
    if [[ $s =~ ^([^:/]+):([0-9]{1,5})/(udp|tcp)$ ]]; then
      host=${BASH_REMATCH[1]} port=${BASH_REMATCH[2]} proto=${BASH_REMATCH[3]}
      _cv_host "$host" || _cv_err "$host: name the server by its hostname (not an IP address), e.g. vpn.example.com:1194/udp"
      { [ "$port" -ge 1 ] && [ "$port" -le 65535 ] && [ "$port" != 53 ] && [ "$port" != 853 ]; } || _cv_err "$s: port must be 1-65535, and not a DNS port (53, 853)"
      _cv_host "$host" && _cv_blocked "$host" && _cv_err "$host is on a block list (a VPN service, proxy or adult site): not allowed"
    else
      _cv_err "$s: expected HOST:PORT/udp or HOST:PORT/tcp"
    fi
  done
  [ ${#domains[@]} -eq 0 ] || [ ${#dnss[@]} -gt 0 ] || _cv_err "--company-domains needs --company-dns (the company's DNS server, reached through the VPN)"
  [ ${#dnss[@]} -eq 0 ] || [ ${#domains[@]} -gt 0 ] || _cv_err "--company-dns needs --company-domains (only those names are asked there)"
  [ ${#dnss[@]} -le 2 ] || _cv_err "at most 2 DNS servers"
  for d in "${dnss[@]}"; do _cv_ip "$d" || _cv_err "$d: --company-dns takes IP addresses"; done
  for d in "${domains[@]}"; do
    d=${d,,}; d=${d#.}
    _cv_host "$d" || _cv_err "$d: an internal domain must have at least two labels (corp.example.com, not com)"
    _cv_host "$d" && _cv_blocked "$d" && _cv_err "$d is on a block list: it can't be sent to the company's DNS"
  done
  [ $bad = 0 ] || { echo "Nothing was changed."; exit 1; }
  # Every value is checked above (hostnames, numbers, addresses): safe in JSON as is.
  local js=() jd=() jm=() sum=()
  for s in "${servers[@]}"; do
    s=${s,,}; [[ $s =~ ^([^:/]+):([0-9]+)/(udp|tcp)$ ]]
    sum+=("${BASH_REMATCH[1]}:$((10#${BASH_REMATCH[2]}))/${BASH_REMATCH[3]}")
    js+=("{\"host\": \"${BASH_REMATCH[1]}\", \"port\": $((10#${BASH_REMATCH[2]})), \"proto\": \"${BASH_REMATCH[3]}\"}")
  done
  for d in "${dnss[@]}"; do jd+=("\"${d,,}\""); done
  local dm=(); for d in "${domains[@]}"; do d=${d,,}; dm+=("${d#.}"); jm+=("\"${d#.}\""); done
  GK_CV_JSON=$(printf '{"servers": [%s], "dns": [%s], "domains": [%s]}' \
    "$(IFS=,; echo "${js[*]}" | sed 's/},{/}, {/g')" "$(IFS=,; echo "${jd[*]}" | sed 's/","/", "/g')" "$(IFS=,; echo "${jm[*]}" | sed 's/","/", "/g')")
  GK_CV_SUMMARY=$(printf '%s, ' "${sum[@]}" | sed 's/, $//')
  GK_CV_SUMMARY_DNS=$( [ ${#dm[@]} -eq 0 ] || echo "$(printf '%s, ' "${dm[@]}" | sed 's/, $//') go to the company DNS ($(IFS=,; echo "${dnss[*],,}" | sed 's/,/, /g'))")
  export GK_CV_JSON
}

# company_vpn_summary: one line for the installer's "what it will do".
company_vpn_summary() {
  [ -n "${GK_CV_JSON:-}" ] || return 0
  echo "  - Company VPN (OpenVPN) allowed to: $GK_CV_SUMMARY. Only these servers."
  echo "    DNS stays filtered${GK_CV_SUMMARY_DNS:+; $GK_CV_SUMMARY_DNS}."
  echo "    Given only now, at the first install: it can never be added or widened later."
}

_cv_remove() {
  local f
  systemctl disable --now $CV_UNITS >/dev/null 2>&1 || true
  for f in "$CV_JSON" "$CV_NFT" "$CV_IPS" "$CV_DNSMASQ" "$CV_EGRESS_DROPIN" "$CV_DNS_DROPIN" \
           /etc/systemd/system/tsfw-company-vpn.service /etc/systemd/system/tsfw-company-vpn.timer "$CV_REFRESH"; do
    [ -e "$f" ] && { unlock "$f"; rm -f "$f"; }
  done
  rmdir /etc/systemd/system/egress-guard.service.d /etc/systemd/system/dns-guard.service.d 2>/dev/null || true
  systemctl daemon-reload
  systemctl restart egress-guard 2>/dev/null || true
  active dns-guard && systemctl restart dns-guard
  config_set company_vpn false
}

# --- the step (after egress-guard and dns-guard) ----------------------------------
mod_company_vpn() {
  local c="$KIT/components/company-vpn"
  if [ "${GK_CV_REMOVE:-0}" = 1 ]; then
    _cv_remove; say "  company VPN allowance removed"; return 0
  fi
  if [ -n "${GK_CV_JSON:-}" ]; then
    printf '%s\n' "$GK_CV_JSON" | write "$CV_JSON"
  elif [ ! -f "$CV_JSON" ]; then
    # No allowance was given at the first install: none may exist. Anything
    # left by hand (a drop-in, an add-on ruleset) is removed.
    if [ -e "$CV_EGRESS_DROPIN" ] || [ -e "$CV_DNS_DROPIN" ] || [ -e "$CV_NFT" ] || [ -e "$CV_DNSMASQ" ]; then
      warn "found a company VPN allowance that wasn't given at the first install; removed it"
      _cv_remove
    fi
    say "  none (VPNs blocked)"; return 0
  fi
  have nft || { warn "nftables missing"; return 1; }
  # The names are checked again against the live block lists.
  local h; for h in $(python3 -Ic 'import json,sys; c=json.load(open(sys.argv[1])); print(" ".join([s["host"] for s in c["servers"]] + c["domains"]))' "$CV_JSON"); do
    if _cv_blocked "$h"; then
      warn "$h is on a block list: company VPN allowance not set up"
      _cv_remove; return 1
    fi
  done

  # OpenVPN itself, and NetworkManager's plugin where NetworkManager runs.
  pkg_ensure openvpn
  have nmcli && pkg_ensure network-manager-openvpn
  have openvpn || warn "openvpn isn't installed (offline?); re-run online to get it"

  # egress-guard: accept rules inserted at the top of its own chain (an accept
  # in a separate table couldn't override its drops), filled with the servers'
  # addresses by the refresher.
  local uid; uid=$(id -u dnsmasq)
  python3 -I - "$CV_JSON" "$uid" <<'PY' | write "$CV_NFT"
import ipaddress, json, sys
c = json.load(open(sys.argv[1])); uid = sys.argv[2]
print("# tsfw-kit: the company VPN allowance, given at the first install (--company-vpn).")
print("# Loaded by egress-guard after /etc/egress-guard.nft; the addresses come from")
print("# company-vpn-ips.nft, written by tsfw-company-vpn-refresh.")
for fam, t in (("4", "ipv4_addr"), ("6", "ipv6_addr")):
    print(f"add set inet egress_guard company_vpn{fam} {{ type {t} . inet_proto . inet_service; }}")
for fam, ip in (("4", "ip"), ("6", "ip6")):
    print(f'insert rule inet egress_guard out {ip} daddr . meta l4proto . th dport @company_vpn{fam} accept comment "tsfw-kit company VPN: named servers"')
for d in c["dns"]:
    ip = "ip" if ipaddress.ip_address(d).version == 4 else "ip6"
    print(f'insert rule inet egress_guard out meta skuid {uid} {ip} daddr {d} meta l4proto {{ tcp, udp }} th dport 53 accept comment "tsfw-kit company VPN: internal names, dns-guard only"')
PY
  [ -f "$CV_IPS" ] || : | write "$CV_IPS"
  write "$CV_EGRESS_DROPIN" <<EOF
# tsfw-kit: the company VPN allowance (--company-vpn at the first install).
[Service]
ExecStart=/usr/sbin/nft -f $CV_NFT
ExecStart=-/usr/sbin/nft -f $CV_IPS
ExecStartPost=-/usr/bin/systemctl --no-block start tsfw-company-vpn.service
EOF

  # dns-guard: the internal domains go to the company's DNS, everything else as before.
  if python3 -Ic 'import json,sys; sys.exit(not json.load(open(sys.argv[1]))["domains"])' "$CV_JSON"; then
    python3 -I - "$CV_JSON" <<'PY' | write "$CV_DNSMASQ"
import json, sys
c = json.load(open(sys.argv[1]))
print("# tsfw-kit: dns-guard plus the company's internal names (--company-domains),")
print("# answered by the company's DNS through the VPN.")
print("conf-file=/etc/dns-guard/dnsmasq.conf")
for d in c["domains"]:
    for s in c["dns"]:
        print(f"server=/{d}/{s}")
PY
    sed -n 's|^ExecStart=\(.*\)--conf-file=/etc/dns-guard/dnsmasq.conf\(.*\)$|ExecStart=\1--conf-file='"$CV_DNSMASQ"'\2|p' \
      "$KIT/components/dns-guard/dns-guard.service" > "$GK_STATE/cv-exec"
    [ -s "$GK_STATE/cv-exec" ] || { warn "couldn't read dns-guard's command line"; rm -f "$GK_STATE/cv-exec"; return 1; }
    { echo "# tsfw-kit: the company VPN's internal names (--company-domains at the first install)."
      echo "[Service]"; echo "ExecStart="; cat "$GK_STATE/cv-exec"; } | write "$CV_DNS_DROPIN"
    rm -f "$GK_STATE/cv-exec"
  else
    [ -e "$CV_DNS_DROPIN" ] && { unlock "$CV_DNS_DROPIN" "$CV_DNSMASQ"; rm -f "$CV_DNS_DROPIN" "$CV_DNSMASQ"; }
  fi

  put "$c/tsfw-company-vpn-refresh" "$CV_REFRESH" 755
  put "$c/tsfw-company-vpn.service" /etc/systemd/system/tsfw-company-vpn.service
  put "$c/tsfw-company-vpn.timer" /etc/systemd/system/tsfw-company-vpn.timer
  systemctl daemon-reload
  systemctl restart egress-guard
  active dns-guard && systemctl restart dns-guard
  systemctl enable --now tsfw-company-vpn.timer >/dev/null 2>&1
  "$CV_REFRESH" || warn "couldn't look up the VPN servers yet (offline?); retried every 10 minutes"
  config_set company_vpn true
  say "  allowed: $(python3 -Ic 'import json,sys; print(", ".join("%s:%s/%s" % (s["host"], s["port"], s["proto"]) for s in json.load(open(sys.argv[1]))["servers"]))' "$CV_JSON")"
}
