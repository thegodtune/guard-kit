# tsfw-kit

Blocks pornography on Linux at every layer: browsers, DNS, network, Tor and
files on disk. Supported today: Debian, Ubuntu, Fedora and Arch, with more
distributions on the way ([Supported](#supported)).

It is built so that switching it off takes deliberate, slow effort: settings
are locked, services restart themselves, the ways around a DNS filter (VPNs,
encrypted DNS, other browsers, Tor, proxy sites) are closed, and there is no
uninstaller.

It's for your own computer, or one you look after with its user's knowledge
(for example a child's).

*tsfw-kit*: "totally safe for work". It was called guard-kit until 1.2.0;
re-running the installer on a guard-kit machine moves it over, keeping every
setting and choice, with the old checker retired only once the new one runs.

## Install

```bash
curl -fsSL https://github.com/thegodtune/tsfw-kit/releases/latest/download/get.sh -o get.sh
sudo bash get.sh
```

`get.sh` downloads the latest release and the offline bundle for your OS
version (where there is one), checks both against the release's `SHA256SUMS`, and runs the
installer, which explains what it will do and asks you to type `YES`.

Options (pass them to `get.sh` or `install.sh`):

| Option | |
|---|---|
| `--block-social` | Block, whole, all the social media that allows adult content, without asking: Reddit, X/Twitter, Bluesky, Tumblr, Telegram, Pixiv, DeviantArt and adult-leaning Mastodon instances ([list](components/dns-guard/social-block.txt)). A DNS filter can't tell a safe post from an explicit one on the same site. Without this option the installer asks: block all, or untick the ones to leave alone. Once a site is blocked it stays blocked. |
| `--social-allow LIST` | With `--block-social`: leave these unblocked, e.g. `"Telegram,X"`. |
| `--agents-request FILE` | Your own wording for the standing request AI agents get (default: [`agents/standing-request.md`](agents/standing-request.md)). Kept for later re-runs. |
| `--extension-guard-password PW` | ExtensionGuard's uninstall password. Otherwise you're asked for one; with `--yes` and no terminal it gets a random one nobody knows. Giving it to someone you trust makes it a real lock. |
| `--yes` | Don't ask for confirmation. |
| `--user NAME` | Who gets the desktop notifications (default: the account that ran `sudo`). |
| `--company-vpn HOST:PORT/PROTO,...` | Company-issued machines only, and only at the first install: allow OpenVPN to these servers. See [Company-issued machines](#company-issued-machines-vpn). |
| `--company-dns IP,...` `--company-domains DOMAIN,...` | With `--company-vpn`: the company's DNS server, reached through the VPN, answers these internal domains (and only these). |
| `--remove-company-vpn` | Take a company VPN allowance away again. |

### Offline

Download `tsfw-kit.tar.gz` and `SHA256SUMS` from the latest release, and the
bundle for your version (`tsfw-kit-bundle-debian13-amd64.tar`, `tsfw-kit-bundle-ubuntu24.04-amd64.tar` and so on) from
the [bundles release](https://github.com/thegodtune/tsfw-kit/releases/tag/bundles-3),
for example onto a USB drive. On the offline machine:

```bash
sha256sum -c --ignore-missing SHA256SUMS
mkdir tsfw-kit && tar -xzf tsfw-kit.tar.gz -C tsfw-kit
mkdir bundle && tar -xf tsfw-kit-bundle-debian13-amd64.tar -C bundle
sudo tsfw-kit/install.sh --bundle bundle
```

The installer also finds a bundle by itself next to the kit or on a mounted
drive. Everything installs without a network: packages and Python wheels come
from the bundle, and the blocklists start from the snapshots in `data/`
(refreshed automatically once the machine is online).

## Supported

| OS | Versions | Notes |
|---|---|---|
| Debian | 12, 13, 14 | Offline bundles available. |
| Ubuntu | 22.04, 24.04, 26.04 LTS | Firefox and Chromium are snaps there: they get the policies and are kept (only from the Snap Store; a sideloaded copy is removed). Offline bundles available; a snap can't go in a bundle, so a machine without Firefox needs a connection to get it. |
| Fedora | 44, 45 | Packages come with dnf. nsfw-guard's ffmpeg comes from [RPM Fusion](https://rpmfusion.org/) Free, which the installer enables: Fedora's own ffmpeg-free can't decode HEVC (or H.264 without Cisco's library), so most videos would go unchecked. SELinux stays enforcing. Offline bundles available. |
| Arch Linux | rolling | Packages come with pacman. No offline bundle: Arch doesn't support installing packages older or newer than the rest of the system, so the install needs a connection (the guards themselves work offline). If the machine's package lists are out of date, the installer updates the system first (`pacman -Syu`), as Arch requires. |

amd64; other architectures work without ExtensionGuard and need to be online
for packages. Other distributions are refused unless you pass `--force`.
More are on the way, each added only once it passes the tests below.

## How it's tested

Every change runs on GitHub Actions in real virtual machines (KVM) booted from
each OS's official cloud image: a normal user runs the installer with `sudo`,
exactly as you would, and then:

- **Browsers, for real.** Chromium and Firefox (Debian's ESR, Ubuntu's snaps, Fedora's and Arch's)
  load real sites: adult, proxy and Tor sites must be blocked, a normal site
  must load. Firefox is driven through its remote protocol and must report the
  kit's policies as active.
- **A desktop session** on a virtual screen: the managed browsers open real
  windows and must stay open; Firefox downloaded from mozilla.org and run from
  the home folder must be stopped and removed.
- **nsfw-guard end to end**, with generated clean videos: a new video must be
  noticed, checked and kept; a player opening an unchecked video must be paused,
  checked, and let play. (No explicit material is used in testing.)
- **AI agents' standing request** in place, locked, without losing anyone's own
  notes, and safe against symlink tricks.
- **Social media** blocked exactly as chosen.
- **VPNs nobody named**: real OpenVPN servers on TCP and UDP 443 and a
  WireGuard server on another port must connect before the install and be
  blocked after it, also from Tailscale's port (let through only once
  Tailscale is installed).
- **DNS over TLS**: dns-guard must ask Families over TLS; on a network that
  blocks it, fall back to plain DNS to Families (adult sites still blocked),
  then go back to TLS.
- Then a **reboot**, everything again, and a **re-install** on the protected
  machine. Also: a fully **offline** install from the bundle, a **company
  laptop** with `--company-vpn` against a real OpenVPN server, an **upgrade** from
  guard-kit 1.1.0, and, for each release, a fresh VM installing it with the
  one-line `get.sh`.

On Fedora, the VMs run with SELinux enforcing, and any denial fails the test.
On Arch, pacman must refuse Tor and unfiltered browsers (also with its hook
folder swapped), and Tor installed around the hook must be removed by tor-guard.

"Supported" means it passes all of this in VMs. What VMs can't show (real
laptops, Wi-Fi, your own desktop's quirks) hasn't been tested on hardware;
if something behaves differently on your machine, please open an issue.

## What it installs

| Layer | What it does |
|---|---|
| Browser policies | Chromium, Firefox (ESR on Debian) and Zen: BlockNSFW and Sieve force-installed, no private or guest windows, no VPN/proxy extensions, Tor/Tails sites blocked, the browser's own encrypted DNS locked off so it uses dns-guard. |
| ExtensionGuard | Keeps those extensions installed and un-removable, and re-applies the policy if it's tampered with. |
| dns-guard (`127.0.0.2`) | The DNS for every app: Cloudflare Families (blocks adult sites, forces Google/Bing SafeSearch) plus ~124,000 web proxies, VPN services, cloud browsers and encrypted-DNS services, subdomains included ([UT1](https://dsi.ut-capitole.fr/blacklists/) and [HaGeZi](https://github.com/hagezi/dns-blocklists) lists). Lists refresh daily. It asks Families over TLS (DNS-over-TLS, certificate checked), so no network, router or VPN tunnel in between can read or change the answers; on a network that blocks TLS DNS it asks Families' plain addresses instead, and goes back to TLS as soon as it can. |
| egress-guard | DNS can only leave the machine to the filtered servers; DNS-over-TLS to anyone but Families and common VPN ports are blocked. OpenVPN and WireGuard are also stopped on any port, 443 included, by the shape of their first packets, in either direction (also when the other end starts the connection) (Tailscale's WireGuard port is let through only on machines that have Tailscale). Containers and VMs can't use other DNS either. Its one exception is a company VPN given at the first install ([below](#company-issued-machines-vpn)). |
| hosts blocklist | ~8,400 adult domains in `/etc/hosts`. |
| tor-guard | Stops and removes Tor, Tor Browser, Tor bridges, and any browser that isn't one of the managed ones, however it got there (Flatpak, Snap, AppImage, tarball, renamed). Blocks Flathub browser and Tor apps, and drops traffic to every Tor relay. |
| apt pin / dnf exclude / pacman hook | Brave, Chrome, Edge, Vivaldi, Opera, LibreWolf, Tor and similar can't be installed with apt, dnf or pacman, the AUR included (and tor-guard removes any installed another way). |
| nsfw-guard | Checks every video on the machine with an offline classifier; explicit ones are blocked and deleted. |
| Docker | Containers use Cloudflare Families. |
| AI agents | A locked standing request, asking any AI assistant to decline helping weaken or get around these blocks, wherever common coding agents read their global instructions: Claude Code, Codex CLI, Gemini CLI, Qwen Code, GitHub Copilot CLI, opencode, Amp, Goose, Windsurf, Cline and Kiro. It goes to every login account and `/etc/skel`, and `AGENTS.md`, `CLAUDE.md`, `GEMINI.md` and `QWEN.md` copies go in the kit's own folders. Anything else in those files is kept. |
| tsfw-kit-check | After every `apt`, `dnf` or `pacman` run and daily, checks that every block still works and hasn't been changed, and notifies you if not. |

## How it adapts

The installer doesn't assume the machine looks like the one it was written on:

- Each distro has a small layer (`lib/os/debian.sh`, `lib/os/ubuntu.sh`,
  `lib/os/fedora.sh`, `lib/os/arch.sh`) holding only what differs there (Fedora's
  packages come through `lib/dnf.sh`, Arch's through `lib/pacman.sh`); the installer reads `/etc/os-release` and
  loads the matching one. Everything else is shared.
- It finds where this OS actually puts each browser and which policy folders
  it reads, and writes `/etc/tsfw-kit/browsers.json`.
- It configures DNS through whatever manages it here (NetworkManager,
  systemd-resolved, Tailscale, or a plain `/etc/resolv.conf`), then checks
  the result end to end. If dns-guard can't run, DNS stays on Cloudflare
  Families, which still blocks adult sites. It never leaves DNS unfiltered.
- Each step is check → apply → verify. A step that can't be done is reported
  and the rest still install; the summary lists what's degraded and why.
- Missing packages come from the offline bundle first, the OS's mirrors
  second; Python packages from the bundle's wheels for this Python version,
  PyPI second.

Re-run the installer any time (after an OS upgrade, or when the check
reports a problem); every step replaces its previous copy.

Headless browsers (Playwright, Puppeteer, CI) are allowed. A test browser
with a window, run from `node_modules` or `~/.cache/ms-playwright`, is
stopped (not deleted); point headed tests at the system Chromium instead.

## Company-issued machines (VPN)

VPNs are blocked: they're the easiest way around a DNS filter. A
company-issued laptop may need one to reach the company's network, so there
is one narrow exception, for OpenVPN to the company's own servers:

```bash
sudo ./install.sh --company-vpn vpn.example.com:1194/udp \
  --company-dns 10.0.0.53 --company-domains corp.example.com
```

- **Only at the first install.** The company's IT gives it when setting the
  machine up. A later re-run can't add it, add a server or change one: it keeps
  the allowance as given, or takes it away with `--remove-company-vpn`. A
  re-run also removes any allowance that wasn't given at the first install.
- **Only the named servers**, by hostname, on the named port and protocol.
  A server on the kit's block lists (VPN services, proxies) is refused, and the
  names are looked up through dns-guard.
- **Traffic through the tunnel stays filtered.** DNS still goes through
  dns-guard to Cloudflare Families, over TLS, so the company's network can't
  change the answers even in a full tunnel; the DNS server the VPN pushes is
  ignored.
  The company's DNS answers only `--company-domains`, and only dns-guard can
  ask it: no browser or other program can reach it on port 53.
- **Checked.** tsfw-kit-check reports any accept rule in egress-guard that
  isn't this allowance, and the VM tests run a real OpenVPN server and try
  the ways around it (an unnamed server, another protocol, asking the
  company's DNS directly, re-running the installer to add a server).

What it can't cover: the company's own network. A web proxy or other service
there that relays traffic to the internet, reached through the tunnel, isn't
filtered by this machine beyond DNS. That's for the company's network to
filter. The internal domains are answered by the company's DNS, not filtered.
And whoever runs the first install chooses the servers, which is why this is
for machines a company sets up, never your own.

VPNs that look exactly like ordinary HTTPS (OpenConnect, SSTP and some proxy
tools) can't be told apart from web traffic by their packets. They're
covered by dns-guard's VPN-service lists, the browser policies (no VPN or
proxy extensions) and tor-guard (no unmanaged browsers), not by egress-guard.

## A wrongly blocked site

The proxy list is large and occasionally includes something harmless (a
developer tool's website, say). Add it to `components/dns-guard/allow.txt`
with the reason, and re-run the installer. Check first that it isn't a proxy,
cloud browser, VPN, encrypted-DNS service or adult site.

## Building the offline bundles

```bash
tools/build-bundle.sh 12 13 14     # needs Docker; writes dist/
tools/test.sh 13 offline           # install in a throwaway container
```

## Not covered

- Other devices (phones, tablets) need their own setup.
- Anyone with root on the machine can, with effort, undo all of this.
- The AI agents' standing request is a request, not a lock: it works with agents
  that read their instruction files, not with chat assistants in a browser or an
  agent run with its instructions turned off.

## License

MIT. `components/extension-guard` is Extension Guard, MIT licensed by its
authors.
