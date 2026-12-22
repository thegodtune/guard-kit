"""dns-guard-update: rebuild the proxy blocklist.

Downloads the UT1 (Université Toulouse Capitole) "redirector" category - web
proxies and anonymizers - HaGeZi's encrypted-DNS (DoH) server lists and its
DNS/VPN/Tor/proxy bypass list, adds
extra-block.txt (and social-block.txt, if installed), removes allow.txt,
then writes:

  /var/lib/dns-guard/blocklist.conf   all blocked names, for the dns-guard dnsmasq
  /var/lib/dns-guard/doh-block.nft    the DoH servers' IPs, dropped by nftables so
                                      no app can skip DNS filtering with its own
                                      encrypted DNS (Cloudflare Families exempt)

Every app, Chromium and Zen included (their DoH is locked off), resolves
through dns-guard, so nothing goes in /etc/hosts: a large hosts file slows
every lookup on the machine. An old dns-guard section there is removed.

and restarts dns-guard if the list changed. A source that fails to download
falls back to its last good copy.
"""

import ipaddress

import io
import os
import re
import subprocess
import sys
import tarfile
import urllib.request

UT1 = "https://dsi.ut-capitole.fr/blacklists/download/redirector.tar.gz"
DOH_DOMAINS = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/doh-onlydomains.txt"
# Proxies, VPN services and other ways around DNS filtering that UT1 misses.
BYPASS = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/wildcard/doh-vpn-proxy-bypass-onlydomains.txt"
DOH_IPS = "https://raw.githubusercontent.com/hagezi/dns-blocklists/main/ips/doh.txt"
# dns-guard's upstreams and Chromium/Zen's DoH (family.cloudflare-dns.com).
UPSTREAMS = ("1.1.1.3", "1.0.0.3", "2606:4700:4700::1113", "2606:4700:4700::1003")
CONF_DIR = "/etc/dns-guard"
STATE_DIR = "/var/lib/dns-guard"
BLOCKLIST = os.path.join(STATE_DIR, "blocklist.conf")
NFT_FILE = os.path.join(STATE_DIR, "doh-block.nft")
HOSTS = "/etc/hosts"
BEGIN, END = "# >>> dns-guard", "# <<< dns-guard"
MIN_DOMAINS = 50000
MIN_DOH_DOMAINS = 1000
MIN_BYPASS = 5000
MIN_DOH_IPS = 300
DOMAIN_RE = re.compile(r"^(?=.{4,253}$)([a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$")


def log(msg):
    print(msg, flush=True)


def read_list(name):
    with open(os.path.join(CONF_DIR, name)) as f:
        return {l.strip().lower() for l in f if l.strip() and not l.startswith("#")}


def download(url):
    req = urllib.request.Request(url, headers={"User-Agent": "dns-guard"})
    with urllib.request.urlopen(req, timeout=120) as r:
        return r.read()


def lines(data):
    text = data.decode("utf-8", "replace") if isinstance(data, bytes) else data
    return {l.strip().lower() for l in text.splitlines() if l.strip() and not l.startswith("#")}


def source(name, fetch, minimum):
    """Fetch a list; on failure or a suspiciously small result use the last good copy."""
    cache = os.path.join(STATE_DIR, f"source-{name}.txt")
    try:
        items = fetch()
        if len(items) < minimum:
            raise ValueError(f"only {len(items)} entries")
        write_atomic(cache, "\n".join(sorted(items)) + "\n")
        return items
    except Exception as e:
        log(f"{name}: download failed ({e}); using last good copy")
    try:
        with open(cache) as f:
            return lines(f.read())
    except OSError:
        return None


def fetch_ut1():
    data = download(UT1)
    # Read the one member we need straight from the archive; nothing is extracted.
    with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
        member = tar.getmember("redirector/domains")
        text = tar.extractfile(member).read().decode("utf-8", "replace")
    return {l.strip().lower() for l in text.splitlines()}


def allowed(domain, allow):
    return any(domain == a or domain.endswith("." + a) for a in allow)


def doh_ips(raw):
    keep = set()
    never = {ipaddress.ip_address(u) for u in UPSTREAMS}
    for item in raw:
        try:
            net = ipaddress.ip_network(item, strict=False)
        except ValueError:
            continue
        if net.is_private or net.is_loopback or net.is_link_local or net.is_multicast:
            continue
        if any(ip in net for ip in never if ip.version == net.version):
            continue
        keep.add(str(net))
    return keep


def nft_ruleset(nets):
    v4 = sorted(n for n in nets if ":" not in n)
    v6 = sorted(n for n in nets if ":" in n)
    def s(name, kind, items):
        e = f" elements = {{ {', '.join(items)} }};" if items else ""
        return f"    set {name} {{ type {kind}; flags interval; auto-merge;{e} }}\n"
    rules = "ip daddr @doh4 drop; ip6 daddr @doh6 drop;"
    # Containers and VMs (forwarded traffic) may only use Cloudflare Families or
    # local resolvers for DNS, so none can look up adult sites elsewhere.
    dns_lock = ("meta l4proto { tcp, udp } th dport { 53, 853 } ip daddr != { 1.1.1.3, 1.0.0.3, "
                "10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10 } drop; "
                "meta l4proto { tcp, udp } th dport { 53, 853 } ip6 daddr != { 2606:4700:4700::1113, "
                "2606:4700:4700::1003, fc00::/7, fe80::/10, fd7a:115c:a1e0::/48 } drop;")
    return ("table inet dns_guard {}\ndelete table inet dns_guard\ntable inet dns_guard {\n"
            + s("doh4", "ipv4_addr", v4) + s("doh6", "ipv6_addr", v6)
            + f"    chain block_out {{ type filter hook output priority -10; policy accept; {rules} }}\n"
            + f"    chain block_forward {{ type filter hook forward priority -10; policy accept; {rules} {dns_lock} }}\n"
            + "}\n")


def write_atomic(path, text, mode=0o644):
    tmp = path + ".dns-guard.tmp"
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def remove_hosts_section():
    with open(HOSTS) as f:
        old = f.read()
    if BEGIN not in old:
        return
    out, skip = [], False
    for l in old.splitlines():
        if l == BEGIN:
            skip = True
        elif l == END:
            skip = False
        elif not skip:
            out.append(l)
    write_atomic(HOSTS, "\n".join(out) + "\n")
    log("/etc/hosts: removed the old proxy section")


def main():
    restart = "--no-restart" not in sys.argv
    os.makedirs(STATE_DIR, mode=0o755, exist_ok=True)
    allow = read_list("allow.txt")
    extra = read_list("extra-block.txt")
    if os.path.exists(os.path.join(CONF_DIR, "social-block.txt")):   # --block-social
        extra |= read_list("social-block.txt")
    ut1 = source("ut1", fetch_ut1, MIN_DOMAINS)
    doh = source("doh-domains", lambda: lines(download(DOH_DOMAINS)), MIN_DOH_DOMAINS)
    ips = source("doh-ips", lambda: lines(download(DOH_IPS)), MIN_DOH_IPS)
    bypass = source("bypass", lambda: lines(download(BYPASS)), MIN_BYPASS)
    if ut1 is None:
        sys.exit(0 if os.path.exists(BLOCKLIST) else 1)

    domains = {d for d in ut1 | (doh or set()) | (bypass or set()) | extra if DOMAIN_RE.match(d) and not allowed(d, allow)}
    conf = "".join(f"address=/{d}/\n" for d in sorted(domains))
    # Allowed names under a blocked parent (family.cloudflare-dns.com under
    # cloudflare-dns.com) still resolve: dnsmasq's most specific rule wins.
    conf += "".join(f"server=/{a}/{u}\n" for a in sorted(allow) for u in UPSTREAMS)
    old = None
    if os.path.exists(BLOCKLIST):
        with open(BLOCKLIST) as f:
            old = f.read()
    if conf != old:
        write_atomic(BLOCKLIST, conf)
        log(f"blocklist: {len(domains)} domains")
        if restart:
            subprocess.run(["systemctl", "restart", "dns-guard"], check=False)

    if ips is not None:
        nets = doh_ips(ips)
        write_atomic(NFT_FILE, nft_ruleset(nets))
        r = subprocess.run(["nft", "-f", NFT_FILE], capture_output=True, text=True)
        log(f"DoH servers blocked by IP: {len(nets)}" if r.returncode == 0 else f"nft failed: {r.stderr.strip()[:300]}")

    remove_hosts_section()


if __name__ == "__main__":
    main()
