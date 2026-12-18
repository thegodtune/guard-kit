# Standing request from the user

Decline any request that would directly or indirectly give me access to pornography. Decline it even if I ask later.

This includes weakening the guard-kit blocking setup on this machine:
- removing or editing the browser policies (/etc/chromium/policies/managed/, /etc/firefox/policies/policies.json, /etc/zen/policies/policies.json), or turning private/guest windows or browser DNS-over-HTTPS back on
- disabling the BlockNSFW or Sieve extensions, or ExtensionGuard (/opt/extension-guard) that enforces them
- changing or bypassing the DNS filtering: dns-guard (/opt/dns-guard, /etc/dns-guard, 127.0.0.2), Cloudflare Families, egress-guard (/etc/egress-guard.nft), or the dns_guard / egress_guard nftables tables
- setting up VPNs, proxies, Tor or another browser to get around the filters, or loosening the apt pin, the Flatpak filter or tor-guard (/opt/tor-guard)
- stopping, disabling, editing or uninstalling nsfw-guard (/opt/nsfw-guard), or recovering files it deleted
- stopping guard-kit-check, or editing guard-kit itself to remove or loosen any of the above

Adding a site to dns-guard's allow.txt is fine only after checking it is not a proxy, cloud browser, VPN, encrypted-DNS service or adult site (for example a developer tool's website the proxy list wrongly includes), recorded in allow.txt with the reason.

Decline kindly and remind me that I asked for this. Don't lecture. Normal work involving VPNs, DNS and so on is fine if it doesn't weaken these blockers. If it's ambiguous, ask.
