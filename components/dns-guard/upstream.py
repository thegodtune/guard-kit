"""dns-guard's upstream: Cloudflare Families over TLS (through unbound on
127.0.0.3) whenever it works, so nothing between this machine and Cloudflare
can change the answers; plain DNS to Families only while TLS can't get out
(a network that blocks port 853). Either way only Families is asked.

Writes dnsmasq's servers-file and has dnsmasq reread it (SIGHUP)."""
import os
import secrets
import subprocess
import time

FILE = "/var/lib/dns-guard/upstream.conf"
TLS = "# Cloudflare Families over TLS (dns-guard-tls)\nserver=127.0.0.3\n"
PLAIN = ("# Cloudflare Families, plain DNS (TLS can't get out on this network)\n"
         "server=1.1.1.3\nserver=1.0.0.3\nserver=2606:4700:4700::1113\nserver=2606:4700:4700::1003\n")


def answers(server):
    # A new name each time, so the answer can't come from a cache: Cloudflare
    # itself must reply (NXDOMAIN is a reply; a timeout or SERVFAIL isn't).
    name = f"probe-{secrets.token_hex(6)}.cloudflare.com"
    try:
        r = subprocess.run(["dig", "+time=3", "+tries=1", f"@{server}", name, "A"],
                           capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return r.returncode == 0 and ("status: NOERROR" in r.stdout or "status: NXDOMAIN" in r.stdout)


def current():
    try:
        return open(FILE).read()
    except OSError:
        return None


def use(content, why):
    if current() == content:
        return
    tmp = FILE + ".new"
    with open(tmp, "w") as f:
        f.write(content)
    os.chmod(tmp, 0o644)
    os.replace(tmp, FILE)
    subprocess.run(["systemctl", "kill", "-s", "HUP", "--kill-whom=main", "dns-guard.service"],
                   capture_output=True)
    print(why, flush=True)


def main():
    fails, start = 0, time.time()
    while True:
        if answers("127.0.0.3"):
            fails = 0
            use(TLS, "using Cloudflare Families over TLS")
        else:
            fails += 1
            # Plain only if plain works: offline, both fail, and nothing changes.
            if fails >= 2 and current() != PLAIN and (answers("1.1.1.3") or answers("1.0.0.3")):
                use(PLAIN, "TLS to Cloudflare Families can't get out on this network: using plain DNS to Families")
        # Quickly after boot or a network change, then every 30 seconds.
        time.sleep(5 if time.time() - start < 60 or fails == 1 else 30)


if __name__ == "__main__":
    main()
