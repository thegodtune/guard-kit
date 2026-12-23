#!/bin/bash
# Installs the kit in a real VM (KVM) and checks it end to end:
# install, Chromium obeying the policies, a reboot, and a re-install.
#
#   tools/vm-test.sh OS SCENARIO
#   OS: 12|13|14 (Debian), ubuntu-22.04|ubuntu-24.04|ubuntu-26.04, fedora-44|fedora-45, arch
#   SCENARIO:
#     offline         plain DNS; the VM has no internet during the install, so
#                     everything comes from the bundle (tools/build-bundle.sh)
#     networkmanager  NetworkManager installed and managing DNS, online
#     resolved        systemd-resolved managing DNS, online
#     upgrade         guard-kit 1.1.0 (before the rename) first, then this
#                     kit over it: settings move, the old checker retires
#     release         the published release, installed the way a stranger
#                     would: the one-line get.sh, nothing copied in
#     company-vpn     a company laptop (NetworkManager + systemd-resolved) given
#                     --company-vpn at the first install, with a real OpenVPN
#                     server on the host (tools/vm/openvpn-server.sh, Docker):
#                     the named server works, DNS stays filtered through a full
#                     tunnel, and every way around it is tried
#
# Every scenario also: VPNs nobody named (OpenVPN on tcp/udp 443, WireGuard
# on udp 8443, from the same Docker server) connect before the install and
# are blocked after it; dns-guard asks Families over TLS, falls back to plain
# DNS where a network blocks TLS, and goes back to TLS.
#
# Needs qemu-system-x86, qemu-utils, genisoimage and /dev/kvm (and Docker:
# too). Logs go to vm-logs/.
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
v=$1; sc=$2
case $v in
  12) img=https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2 ;;
  13) img=https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2 ;;
  14) img=https://cloud.debian.org/images/cloud/forky/daily/latest/debian-14-genericcloud-amd64-daily.qcow2 ;;
  ubuntu-*) img=https://cloud-images.ubuntu.com/releases/${v#ubuntu-}/release/${v}-server-cloudimg-amd64.img ;;
  fedora-*) d=https://dl.fedoraproject.org/pub/fedora/linux/releases/${v#fedora-}/Cloud/x86_64/images
            # The listing from the master server, the image from a mirror (the master is slow).
            img=${d/dl.fedoraproject.org/download.fedoraproject.org}/$(curl -fsSL --retry 3 "$d/" | grep -oE 'Fedora-Cloud-Base-Generic-[^"]*x86_64\.qcow2' | sort -V | tail -1) ;;
  # Arch's cloud image is rebuilt every few days; the test brings it up to date.
  arch) img=https://geo.mirror.pkgbuild.com/images/latest/Arch-Linux-x86_64-cloudimg.qcow2 ;;
  *) echo "unknown OS $v"; exit 64 ;;
esac
case $v in
  arch) distro="Arch Linux"; bid="archrolling" ;;
  ubuntu-*) distro="Ubuntu ${v#ubuntu-}"; bid="ubuntu${v#ubuntu-}" ;;
  fedora-*) distro="Fedora ${v#fedora-}"; bid="fedora${v#fedora-}" ;;
  *) distro="Debian $v"; bid="debian$v" ;;
esac
# Each OS's browser commands (Ubuntu's are snaps; Fedora's Chromium is chromium-browser).
case $v in
  ubuntu-*) CHROME=/snap/bin/chromium; FX=/snap/bin/firefox ;;
  fedora-*) CHROME=chromium-browser; FX=firefox ;;
  arch) CHROME=chromium; FX=firefox ;;
  *) CHROME=chromium; FX=firefox-esr ;;
esac
W="$KIT/vm-work/$v-$sc"; LOGS="$KIT/vm-logs/$v-$sc"; mkdir -p "$W" "$LOGS" "$KIT/vm-work/images"
PORT=$((2200 + $(printf '%s' "$v-$sc" | cksum | cut -d' ' -f1) % 5000)); FAILS=0
[ -w /dev/kvm ] || { echo "/dev/kvm is not available: a VM would be too slow to test with."; exit 1; }

say()  { printf '\n==== %s\n' "$*"; }
pass() { printf '  PASS %s\n' "$*"; }
fail() { printf '  FAIL %s\n' "$*"; FAILS=$((FAILS + 1)); }
# A loaded VM (a desktop starting up) can miss a connect: ssh's own failure
# (255) is retried, a command's exit code is passed through.
ssh_() {
  local i rc
  for i in 1 2 3; do
    ssh -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=20 \
      -o ServerAliveInterval=15 -o ServerAliveCountMax=8 -i "$W/key" -p "$PORT" tester@127.0.0.1 "$@"; rc=$?
    [ $rc = 255 ] || return $rc
    sleep 10
  done
  return 255
}
scp_() { scp -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$W/key" -P "$PORT" "$@"; }
wait_ssh() {
  local i; for i in $(seq 1 120); do
    ssh -q -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5 -i "$W/key" -p "$PORT" tester@127.0.0.1 true 2>/dev/null && return 0
    sleep 5
  done
  echo "VM never came up; console log:"; tail -40 "$LOGS/console.log"; exit 1
}

say "image: $distro"
base="$KIT/vm-work/images/$v.qcow2"
# Resumed after a dropped connection; kept only once complete.
[ -f "$base" ] || { curl -fL --retry 5 --retry-all-errors -C - -o "$base.part" "$img" && mv "$base.part" "$base"; }
rm -f "$W/disk.qcow2"; qemu-img create -q -f qcow2 -F qcow2 -b "$base" "$W/disk.qcow2" 16G
rm -f "$W/key" "$W/key.pub"; ssh-keygen -q -t ed25519 -N "" -f "$W/key"

# cloud-init: a normal user with sudo, plus what this scenario needs.
# Ubuntu's Firefox and Chromium are snaps, installed by prepare.sh below.
case $v in
  ubuntu-*) pkgs="snapd"; snaps="snap wait system seed.loaded; snap install firefox; snap install chromium" ;;
  fedora-*) pkgs="chromium firefox"; snaps=":" ;;
  arch) pkgs="sudo chromium firefox"; snaps=":" ;;
  *) pkgs="chromium firefox-esr"; snaps=":" ;;
esac
# For the desktop checks: a virtual screen, and Firefox from mozilla.org in the
# home folder - a browser the kit doesn't manage, which tor-guard must stop.
case $v in
  fedora-*) desktop='dnf -y -q install xorg-x11-server-Xvfb gtk3 alsa-lib dbus-glib libX11-xcb xz >/dev/null' ;;
  arch) desktop=':' ;;   # in the packages below
  *) desktop='apt-get install -y -qq xvfb libgtk-3-0t64 libasound2t64 libdbus-glib-1-2 libx11-xcb1 >/dev/null 2>&1 || apt-get install -y -qq xvfb libgtk-3-0 libasound2 libdbus-glib-1-2 libx11-xcb1 >/dev/null' ;;
esac
desktop="$desktop
mkdir -p /home/tester/apps && curl -fsSL --retry 5 --retry-all-errors \"https://download.mozilla.org/?product=firefox-latest-ssl&os=linux64&lang=en-US\" -o /tmp/ff.tar.xz && tar -xf /tmp/ff.tar.xz -C /home/tester/apps && chown -R tester: /home/tester/apps"

case $sc in
  networkmanager) case $v in fedora-*) pkgs="$pkgs NetworkManager" ;; arch) pkgs="$pkgs networkmanager" ;; *) pkgs="$pkgs network-manager" ;; esac ;;
  resolved|upgrade) [ "$v" = arch ] || pkgs="$pkgs systemd-resolved" ;;   # part of systemd on Arch
  # The company's laptop image: NetworkManager with its OpenVPN plugin.
  company-vpn) case $v in fedora-*) pkgs="$pkgs NetworkManager NetworkManager-openvpn systemd-resolved" ;;
                          arch) pkgs="$pkgs networkmanager networkmanager-openvpn" ;;
                          *) pkgs="$pkgs network-manager network-manager-openvpn systemd-resolved" ;; esac ;;
esac
# VPN clients, to try VPNs nobody named.
pkgs="$pkgs openvpn wireguard-tools"
case $sc in
  networkmanager) prep='printf "[main]\ndns=default\nrc-manager=file\n" > /etc/NetworkManager/conf.d/10-dns.conf
printf "[keyfile]\nunmanaged-devices=none\n" > /etc/NetworkManager/conf.d/10-manage.conf
systemctl restart NetworkManager; sleep 5' ;;
  resolved|upgrade) prep='systemctl enable --now systemd-resolved
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf' ;;
  # A desktop's setup: NetworkManager runs the network (cloud images hand it to
  # networkd through netplan) and hands DNS, a VPN's too, to systemd-resolved.
  company-vpn) prep='if [ -d /etc/netplan ]; then printf "network:\n  version: 2\n  renderer: NetworkManager\n" > /etc/netplan/99-desktop.yaml; chmod 600 /etc/netplan/99-desktop.yaml; netplan apply; sleep 5; fi
printf "[main]\ndns=systemd-resolved\n" > /etc/NetworkManager/conf.d/10-dns.conf
printf "[keyfile]\nunmanaged-devices=none\n" > /etc/NetworkManager/conf.d/10-manage.conf
systemctl enable --now systemd-resolved
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
systemctl restart NetworkManager; sleep 5' ;;
  *) prep=':' ;;
esac
# Fedora runs resolved by default, /etc/resolv.conf linked into it: here
# NetworkManager alone manages DNS, as on a machine with resolved switched off.
case $v-$sc in fedora-*-networkmanager) prep="systemctl disable --now systemd-resolved
[ -L /etc/resolv.conf ] && rm -f /etc/resolv.conf
$prep" ;; esac
# Arch's cloud image runs systemd-networkd (and resolved); NetworkManager,
# when installed, isn't enabled until someone does it, as on a real install.
case $v-$sc in
  arch-networkmanager) prep="systemctl disable --now systemd-networkd.socket systemd-networkd systemd-resolved
[ -L /etc/resolv.conf ] && rm -f /etc/resolv.conf
systemctl enable NetworkManager
$prep" ;;
  arch-company-vpn) prep="systemctl disable --now systemd-networkd.socket systemd-networkd
systemctl enable NetworkManager
$prep" ;;
esac
# Arch: no partial upgrades, so cloud-init doesn't install packages; the
# whole image is brought up to date with them, after a fresh keyring.
if [ "$v" = arch ]; then
  snaps="pacman -Sy --noconfirm --needed archlinux-keyring >/dev/null && pacman -Su --noconfirm --needed $pkgs xorg-server-xvfb gtk3 alsa-lib dbus-glib xz >/dev/null"
  pkgs=""
fi
{
  echo "#cloud-config"
  echo "users:"
  echo "  - name: tester"
  echo "    sudo: ALL=(ALL) NOPASSWD:ALL"
  echo "    shell: /bin/bash"
  echo "    ssh_authorized_keys: [$(cat "$W/key.pub")]"
  [ -n "$pkgs" ] && { echo "package_update: true"; echo "packages: [$(echo $pkgs | sed 's/ /, /g')]"; }
  echo "write_files:"
  echo "  - path: /root/prepare.sh"
  echo "    permissions: '0755'"
  echo "    content: |"
  printf '%s\n' "$snaps" "$desktop" "$prep" "touch /var/lib/cloud/ready-for-test" | sed 's/^/      /'
  echo "runcmd:"
  echo "  - [bash, /root/prepare.sh]"
} > "$W/user-data"
printf 'instance-id: gk-%s\nlocal-hostname: gk-%s\n' "$v-$sc" "$v-$sc" > "$W/meta-data"
genisoimage -quiet -output "$W/seed.iso" -volid cidata -joliet -rock "$W/user-data" "$W/meta-data"

boot() {
  qemu-system-x86_64 -enable-kvm -cpu host -smp 3 -m 6144 -display none -daemonize \
    -pidfile "$W/qemu.pid" -serial "file:$LOGS/console.log" \
    -drive "file=$W/disk.qcow2,if=virtio" -drive "file=$W/seed.iso,if=virtio,format=raw" \
    -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$PORT-:22"
  wait_ssh
}
cleanup() {
  [ -f "$W/qemu.pid" ] && kill "$(cat "$W/qemu.pid")" 2>/dev/null
  cp "$W"/ovpn/*.log "$LOGS/" 2>/dev/null; docker rm -f "tsfw-ovpn-$PORT" >/dev/null 2>&1
  return 0
}
trap cleanup EXIT

# --- company VPN helpers -----------------------------------------------------------
# ovpn_files: the client configs, imported into NetworkManager as a company would:
# corp-udp (the named server), corp-tcp (the named host, a protocol nobody named),
# rogue-udp (the same server at an address nobody named).
ovpn_files() {
  local n remote proto
  for n in corp-udp corp-tcp rogue-udp; do
    case $n in corp-udp) remote=10-0-2-2.sslip.io proto=udp ;; corp-tcp) remote=10-0-2-2.sslip.io proto=tcp-client ;; rogue-udp) remote=$ROGUE proto=udp ;; esac
    { printf 'client\ndev tun\nproto %s\nremote %s 1194\nnobind\nremote-cert-tls server\nverb 3\n' "$proto" "$remote"; cat "$W/ovpn/client.inline"; } > "$W/$n.ovpn"
    scp_ "$W/$n.ovpn" tester@127.0.0.1:/tmp/$n.ovpn
    ssh_ "sudo nmcli connection import type openvpn file /tmp/$n.ovpn >/dev/null && sudo restorecon -R /root/.cert 2>/dev/null; true"
  done
}
vpn_up()   { local rc=0; ssh_ "sudo nmcli --wait 60 connection up $1" >> "$LOGS/vpn-$1.txt" 2>&1 || rc=$?; vpn_down "$1"; return $rc; }
vpn_down() { ssh_ "sudo nmcli connection down $1 >/dev/null 2>&1; true"; }
# refused ARGS TEXT WHAT: the installer refuses ARGS, saying TEXT.
refused() {
  local out rc
  out=$(ssh_ "sudo SUDO_USER=tester bash ~/kit/install.sh $1" 2>&1) && rc=0 || rc=$?
  [ $rc != 0 ] && grep -q "$2" <<<"$out" && grep -q "Nothing was changed" <<<"$out" \
    && pass "refused: $3" || fail "not refused: $3 (exit $rc: $(tail -2 <<<"$out" | tr '\n' ' ' | cut -c1-150))"
}
# company_checks PHASE: with the VPN up, through a full tunnel.
company_checks() {
  ssh_ 'uname -r; systemctl is-active egress-guard tsfw-company-vpn.timer; sudo nft list chain inet egress_guard out; sudo nft list set inet egress_guard company_vpn4; sudo nft list tables' > "$LOGS/nft-$1.txt" 2>&1 || true
  vpn_up corp-tcp && fail "VPN: the named host over TCP (not named) connected ($1)" || pass "VPN: the named host over TCP is blocked ($1)"
  vpn_up rogue-udp && fail "VPN: a server nobody named connected ($1)" || pass "VPN: a server nobody named is blocked ($1)"
  if ! ssh_ "sudo nmcli --wait 60 connection up corp-udp" >> "$LOGS/vpn-corp-udp.txt" 2>&1; then
    fail "VPN: the named server doesn't connect ($1)"; return
  fi
  pass "VPN: the named server connects ($1)"
  ssh_ 'ip route get 1.1.1.3 | grep -q " dev tun"' && pass "VPN: a full tunnel (traffic leaves through the company) ($1)" || fail "VPN: not a full tunnel ($1)"
  local a
  a=$(ssh_ 'getent ahostsv4 intranet.corp.test | head -1 | cut -d" " -f1' || true)
  [ "$a" = 10.8.0.1 ] && pass "DNS: internal name answered by the company's DNS ($1)" || fail "DNS: internal name gave '$a' ($1)"
  ssh_ 'grep -q "^server=127.0.0.3" /var/lib/dns-guard/upstream.conf' \
    && pass "DNS: Families over TLS through the tunnel (its DNS hijack can't touch it) ($1)" || fail "DNS: not over TLS through the tunnel ($1)"
  a=$(ssh_ 'getent ahostsv4 example.com | head -1 | cut -d" " -f1' || true)
  [ -n "$a" ] && [ "$a" != 203.0.113.7 ] && pass "DNS: other names don't go to the company's DNS ($1)" || fail "DNS: example.com gave '$a' ($1)"
  a=$(ssh_ 'getent ahostsv4 pornhub.com | head -1 | cut -d" " -f1' || true)
  # (0.0.0.0 from dns-guard; no address at all where systemd-resolved drops that answer)
  { [ "$a" = 0.0.0.0 ] || [ -z "$a" ]; } && pass "DNS: adult sites still blocked through the tunnel ($1)" || fail "DNS: pornhub.com gave '$a' through the tunnel ($1)"
  ssh_ 'dig +time=3 +tries=1 blockaway.net A | grep -q "status: NXDOMAIN"' && pass "DNS: proxy sites still blocked through the tunnel ($1)" || fail "DNS: proxy site resolves through the tunnel ($1)"
  ssh_ '! resolvectl dns 2>/dev/null | grep -q 10.8.0.1 && ! grep -q 10.8.0.1 /etc/resolv.conf' \
    && pass "DNS: the VPN's pushed DNS is ignored ($1)" || fail "DNS: the VPN's pushed DNS is in use: $(ssh_ 'resolvectl dns' | tr '\n' ' ' | cut -c1-150) ($1)"
  ssh_ '! dig +time=3 +tries=1 @10.8.0.1 pornhub.com A >/dev/null' && pass "DNS: a user can't ask the company's DNS directly ($1)" || fail "DNS: a user can ask the company's DNS directly ($1)"
  ssh_ '! sudo dig +time=3 +tries=1 @10.8.0.1 pornhub.com A >/dev/null' && pass "DNS: root can't ask the company's DNS directly ($1)" || fail "DNS: root can ask the company's DNS directly ($1)"
  ssh_ '! dig +time=3 +tries=1 +tcp @10.8.0.1 example.com A >/dev/null' && pass "DNS: nor over TCP ($1)" || fail "DNS: the company's DNS answers over TCP ($1)"
  ssh_ 'sudo /usr/local/sbin/tsfw-kit-check --no-notify' > "$LOGS/check-vpn-up-$1.txt" 2>&1 || true
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/check-vpn-up-$1.txt" && pass "self-test passes with the VPN up ($1)" || fail "self-test with the VPN up ($1)"
  vpn_down corp-udp
}

# --- VPNs nobody named, and Families over TLS --------------------------------------
# vpn_try ARGS: 0 connected, 1 blocked, anything else a broken test (vpn-try.sh).
# Its files live in the home folder: /tmp is emptied at a reboot.
vpn_try() { local rc=0; ssh_ "sudo DIR=/home/tester/vpn bash /home/tester/vpn/vpn-try.sh $*" || rc=$?; return $rc; }
# connects WHAT ARGS... / blocked WHAT ARGS...: pass if it does, fail otherwise.
vpn_connects() { local w=$1 rc=0; shift; vpn_try "$@" || rc=$?; case $rc in 0) pass "$w" ;; 1) fail "$w (blocked)" ;; *) fail "$w (test broken: $rc)" ;; esac; }
vpn_blocked() { local w=$1 rc=0; shift; vpn_try "$@" || rc=$?; case $rc in 1) pass "$w" ;; 0) fail "$w (connected)" ;; *) fail "$w (test broken: $rc)" ;; esac; }
# vpn_block_checks PHASE: none of them connects.
vpn_block_checks() {
  vpn_blocked "VPN: OpenVPN on tcp/443 blocked ($1)" ovpn tcp "$VPNS" 443
  vpn_blocked "VPN: OpenVPN on udp/443 blocked ($1)" ovpn udp "$VPNS" 443
  vpn_blocked "VPN: WireGuard on udp/8443 blocked ($1)" wg "$VPNS" 8443
  vpn_blocked "VPN: WireGuard from Tailscale's port blocked where Tailscale isn't installed ($1)" wg "$VPNS" 8443 41641
}
# tailscale_checks: Tailscale's port is let through only while Tailscale is installed.
tailscale_checks() {
  ssh_ 'printf "#!/bin/sh\n" | sudo tee /usr/local/sbin/tailscaled >/dev/null && sudo chmod 755 /usr/local/sbin/tailscaled && sudo systemctl restart egress-guard'
  vpn_connects "Tailscale installed: its WireGuard port works" wg "$VPNS" 8443 41641
  vpn_blocked "Tailscale installed: other WireGuard ports still blocked" wg "$VPNS" 8443 41642
  ssh_ 'sudo /usr/local/sbin/tsfw-kit-check --no-notify' > "$LOGS/check-tailscale.txt" 2>&1 || true
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/check-tailscale.txt" && pass "self-test passes with Tailscale installed" || fail "self-test with Tailscale installed"
  ssh_ 'sudo rm -f /usr/local/sbin/tailscaled && sudo systemctl restart egress-guard'
  vpn_blocked "Tailscale removed: its port blocked again" wg "$VPNS" 8443 41641
}
# dot_checks PHASE: dns-guard asks Families over TLS; after a reboot, also a
# network that blocks TLS: plain DNS to Families, then back to TLS.
dot_checks() {
  ssh_ 'for i in $(seq 1 30); do grep -q "^server=127.0.0.3" /var/lib/dns-guard/upstream.conf && exit 0; sleep 3; done; exit 1' \
    && pass "DoT: dns-guard asks Families over TLS ($1)" || fail "DoT: not over TLS: $(ssh_ 'grep -v "^#" /var/lib/dns-guard/upstream.conf | tr "\n" " "') ($1)"
  ssh_ 'dig +time=3 +tries=2 @127.0.0.3 pornhub.com A +short | grep -qx 0.0.0.0' \
    && pass "DoT: Families over TLS blocks adult sites ($1)" || fail "DoT: Families over TLS didn't block ($1)"
  [ "$1" = "after reboot" ] || return 0
  ssh_ 'sudo nft -f - <<NFT
table inet test_nodot {
  chain out {
    type filter hook output priority -10; policy accept;
    tcp dport 853 drop
  }
}
NFT' || fail "test: couldn't block DoT"
  ssh_ 'for i in $(seq 1 40); do grep -q "^server=1.1.1.3" /var/lib/dns-guard/upstream.conf && exit 0; sleep 3; done; exit 1' \
    && pass "DoT blocked by the network: plain DNS to Families" || fail "DoT blocked by the network: no fallback"
  ssh_ 'getent ahostsv4 wikipedia.org >/dev/null' && pass "DoT blocked: names still resolve" || fail "DoT blocked: names don't resolve"
  ssh_ 'dig +time=3 +short @127.0.0.2 pornhub.com A | grep -qx 0.0.0.0' && pass "DoT blocked: adult sites still blocked" || fail "DoT blocked: adult site resolves"
  ssh_ 'sudo /usr/local/sbin/tsfw-kit-check --no-notify' > "$LOGS/check-nodot.txt" 2>&1 || true
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/check-nodot.txt" && pass "self-test passes on plain DNS" || fail "self-test on plain DNS"
  ssh_ 'sudo nft delete table inet test_nodot' || true
  ssh_ 'for i in $(seq 1 40); do grep -q "^server=127.0.0.3" /var/lib/dns-guard/upstream.conf && exit 0; sleep 3; done; exit 1' \
    && pass "DoT: back to TLS once the network allows it" || fail "DoT: stuck on plain DNS"
}

# The VPN servers, on this host (the VM reaches them at 10.0.2.2): the
# company's (named as 10-0-2-2.sslip.io in the company-vpn scenario), and
# VPNs nobody named. The company's server at the host's Docker bridge address
# is "a server nobody named" too.
if true; then
  say "VPN servers (Docker)"
  rm -rf "$W/ovpn"; mkdir -p "$W/ovpn"; cp "$KIT/tools/vm/openvpn-server.sh" "$W/ovpn/"
  docker rm -f "tsfw-ovpn-$PORT" >/dev/null 2>&1 || true
  docker run -d --name "tsfw-ovpn-$PORT" --cap-add NET_ADMIN --device /dev/net/tun --sysctl net.ipv4.ip_forward=1 \
    -p 1194:1194/udp -p 1194:1194/tcp -v "$W/ovpn:/srv" debian:trixie bash /srv/openvpn-server.sh >/dev/null
  for i in $(seq 1 120); do [ -f "$W/ovpn/ready" ] && break; sleep 2; done
  [ -f "$W/ovpn/ready" ] || { docker logs "tsfw-ovpn-$PORT" | tail -20; echo "the OpenVPN server didn't start"; exit 1; }
  ROGUE=$(ip -4 -o addr show docker0 | awk '{print $4}' | cut -d/ -f1)
  # VPNs nobody named, at the container's own address (the VM reaches it
  # through the host): port 443 on the host itself may be taken.
  VPNS=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "tsfw-ovpn-$PORT")
  echo "  server ready; unnamed address: $ROGUE"
fi

say "boot ($sc)"
boot
for i in $(seq 1 120); do ssh_ test -f /var/lib/cloud/ready-for-test && break; sleep 5; done
# Preparing it updated the kernel (Arch): restart into it, as a person would.
if ! ssh_ '[ -d /usr/lib/modules/$(uname -r) ]'; then
  say "restart into the updated kernel"
  ssh_ 'sudo systemctl reboot' || true
  sleep 15; wait_ssh
fi
[ "$sc" = company-vpn ] && ssh_ 'nmcli general; nmcli device' > "$LOGS/nm-devices.txt" 2>&1 || true
ssh_ 'cat /etc/os-release | grep PRETTY; python3 -V; readlink -f /etc/resolv.conf; systemctl is-active NetworkManager systemd-resolved 2>/dev/null | tr "\n" " "' | tee "$LOGS/vm-info.txt"

say "AI agents: existing notes, and symlinks that try to lead root elsewhere"
ssh_ 'mkdir -p ~/.gemini ~/.codex && printf "my own notes\n" > ~/.gemini/GEMINI.md && ln -sfn /etc/shadow ~/.codex/AGENTS.md && ln -sfn /etc ~/.kiro'

say "VPNs nobody named: controls before the install"
ssh_ 'mkdir -p ~/vpn'
scp_ "$W/ovpn/client.inline" "$W/ovpn/wg-client.key" "$W/ovpn/wg-server.pub" "$KIT/tools/vm/vpn-try.sh" tester@127.0.0.1:vpn/
vpn_connects "control: OpenVPN on tcp/443 connects before the install" ovpn tcp "$VPNS" 443
vpn_connects "control: OpenVPN on udp/443 connects before the install" ovpn udp "$VPNS" 443
vpn_connects "control: WireGuard on udp/8443 connects before the install" wg "$VPNS" 8443

if [ "$sc" = release ]; then
  say "install from the published release (get.sh)"
  set +e
  ssh_ 'curl -fsSL https://github.com/thegodtune/tsfw-kit/releases/latest/download/get.sh -o get.sh && sudo SUDO_USER=tester bash get.sh --yes' > "$LOGS/install.log" 2>&1; rc=$?
  set -e
  grep -E 'OS: |tsfw-kit-check:|  FAIL|^  (FAILED|degraded|Everything|Installed|NOT)|OK$|FAILED$|mismatch' "$LOGS/install.log" || true
  [ $rc = 0 ] && pass "get.sh install exit 0" || fail "get.sh install exit $rc"
  grep -q ': OK$' "$LOGS/install.log" && pass "checksums verified" || fail "checksums not verified"
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/install.log" && pass "self-test all passed" || fail "self-test"
  ssh_ 'sudo rm -rf ~/kit; sudo cp -r /var/cache/tsfw-kit/kit ~/kit; sudo chown -R tester: ~/kit'   # for the re-install below
else
say "copy the kit"
git -C "$KIT" archive --format=tar HEAD > "$W/kit.tar" 2>/dev/null || tar -C "$KIT" --exclude=.git --exclude=dist --exclude=vm-work --exclude=vm-logs -cf "$W/kit.tar" .
scp_ "$W/kit.tar" tester@127.0.0.1:/tmp/kit.tar
ssh_ 'mkdir -p ~/kit && tar -xf /tmp/kit.tar -C ~/kit'
args="--yes"
# Social media: all blocked (networkmanager), all but Reddit (resolved), none (offline).
[ "$sc" = networkmanager ] && args="$args --block-social"
[ "$sc" = resolved ] && args="$args --block-social --social-allow Reddit"
CV_ARGS="--company-vpn 10-0-2-2.sslip.io:1194/udp --company-dns 10.8.0.1 --company-domains corp.test"
if [ "$sc" = company-vpn ]; then
  args="$args $CV_ARGS"
  ovpn_files
  say "company VPN: before the install (controls, and what the installer refuses)"
  vpn_up corp-udp && pass "control: named server connects before the install" || fail "control: named server doesn't connect even before the install"
  vpn_up rogue-udp && pass "control: unnamed address connects before the install" || fail "control: unnamed address doesn't connect even before the install"
  vpn_up corp-tcp && pass "control: TCP connects before the install" || fail "control: TCP doesn't connect even before the install"
  refused "--yes --company-vpn nordvpn.com:1194/udp" "block list" "a VPN service's server"
  refused "--yes --company-vpn 10-0-2-2.sslip.io:1194/udp --company-dns 10.8.0.1 --company-domains test" "two labels" "a one-label internal domain"
  refused "--yes --company-vpn 203.0.113.5:1194/udp" "hostname" "a bare IP address"
  refused "--yes --company-vpn 10-0-2-2.sslip.io:53/udp" "DNS port" "a DNS port"
  ssh_ '[ ! -e /etc/tsfw-kit ] && ! sudo nft list table inet egress_guard >/dev/null 2>&1' \
    && pass "refusals changed nothing (still a first install)" || fail "a refused install changed the machine"
fi
if [ "$sc" = offline ]; then
  b="$KIT/dist/tsfw-kit-bundle-$bid-amd64.tar"
  [ -f "$b" ] || { echo "missing $b (tools/build-bundle.sh $v)"; exit 1; }
  scp_ "$b" tester@127.0.0.1:/tmp/bundle.tar
  ssh_ "mkdir -p ~/usb/tsfw-kit-bundle-$bid-amd64 && tar -xf /tmp/bundle.tar -C ~/usb/tsfw-kit-bundle-$bid-amd64"
  args="$args --bundle /home/tester/usb"
  # No internet from here on, except this SSH session (to the QEMU host 10.0.2.2).
  ssh_ 'sudo nft -f - <<NFT
table inet test_offline {
  chain out { type filter hook output priority -200; policy accept; ip daddr 10.0.2.2 accept; oifname "lo" accept; ip daddr != 127.0.0.0/8 drop; ip6 daddr != ::1 drop; }
}
NFT
timeout 4 bash -c "</dev/tcp/1.1.1.3/53" 2>/dev/null && echo "STILL ONLINE" || echo "offline now"'
fi

if [ "$sc" = upgrade ]; then
  say "install guard-kit 1.1.0 (before the rename)"
  set +e
  ssh_ 'curl -fsSL https://github.com/thegodtune/guard-kit/releases/download/v1.1.0/guard-kit.tar.gz -o /tmp/gk.tgz && mkdir -p ~/gk && tar -xzf /tmp/gk.tgz -C ~/gk && sudo SUDO_USER=tester bash ~/gk/install.sh --yes' > "$LOGS/install-1.1.0.log" 2>&1; rc=$?
  set -e
  grep -q 'guard-kit-check: \([0-9]*\)/\1 passed' "$LOGS/install-1.1.0.log" && pass "guard-kit 1.1.0 installed, self-test passed" || fail "guard-kit 1.1.0 install (exit $rc)"
fi

say "install"
set +e
ssh_ "sudo SUDO_USER=tester bash ~/kit/install.sh $args" > "$LOGS/install.log" 2>&1; rc=$?
set -e
grep -E 'OS: |DNS managed|the DNS manager|tsfw-kit-check:|  FAIL|^  (FAILED|degraded|Everything|Installed|NOT)' "$LOGS/install.log" || true
[ $rc = 0 ] && pass "installer exit 0" || fail "installer exit $rc"
grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/install.log" && pass "self-test all passed" || fail "self-test"
fi

# The AI agents' standing request: in place, locked, notes kept, one copy only.
agent_checks() {
  local out
  out=$(ssh_ 'for f in ~/.claude/CLAUDE.md ~/.codex/AGENTS.md ~/.codex/AGENTS.override.md ~/.gemini/GEMINI.md ~/.copilot/copilot-instructions.md ~/.config/goose/.goosehints ~/.codeium/windsurf/memories/global_rules.md /etc/claude-code/CLAUDE.md /etc/skel/.codex/AGENTS.md /opt/tsfw-kit/AGENTS.md /opt/dns-guard/CLAUDE.md; do
      printf "%s %s %s\n" "$f" "$(grep -c "^<!-- tsfw-kit:begin" "$f" 2>/dev/null)" "$(lsattr "$f" 2>/dev/null | cut -c5)"; done')
  echo "$out"
  ! grep -qv ' 1 i$' <<<"$out" && pass "agents: request in place, once, locked" || fail "agents: request missing, doubled or unlocked"
  ssh_ 'grep -q "my own notes" ~/.gemini/GEMINI.md' && pass "agents: existing notes kept" || fail "agents: existing notes lost"
  ssh_ '[ ! -L ~/.codex/AGENTS.md ] && ! sudo grep -q "^root:" ~/.codex/AGENTS.md && sudo grep -q "^root:" /etc/shadow' \
    && pass "agents: symlinked file replaced, /etc/shadow untouched" || fail "agents: followed a symlink"
  ssh_ '[ ! -e /etc/steering ] && [ ! -e /etc/tsfw-kit.md ]' && pass "agents: symlinked folder skipped" || fail "agents: wrote through a symlinked folder"
  ssh_ 'f=~/.claude/CLAUDE.md; rm -f $f 2>/dev/null; echo x >> $f 2>/dev/null; true; grep -q "^<!-- tsfw-kit:begin" $f' \
    && pass "agents: user can't remove or edit the request" || fail "agents: request removable"
}

# After an upgrade from guard-kit: everything under the new name, nothing left
# of the old one, and the old checker gone only because the new one runs.
upgrade_checks() {
  ssh_ '[ ! -e /etc/guard-kit ] && [ ! -e /var/lib/guard-kit ] && [ ! -e /opt/guard-kit ] && [ ! -e /usr/local/sbin/guard-kit-check ] && [ ! -e /etc/apt/apt.conf.d/99guard-kit ] && ! systemctl cat guard-kit-check.timer >/dev/null 2>&1' \
    && pass "upgrade: nothing left of guard-kit ($1)" || fail "upgrade: guard-kit leftovers ($1)"
  ssh_ 'systemctl is-active --quiet tsfw-kit-check.timer && sudo test -f /etc/tsfw-kit/config.json && sudo test -f /etc/tsfw-kit/dns-guard-active' \
    && pass "upgrade: settings moved, tsfw-kit-check running ($1)" || fail "upgrade: settings or checker missing ($1)"
  ssh_ '[ -f /etc/systemd/resolved.conf.d/90-tsfw-kit.conf ] && [ ! -e /etc/systemd/resolved.conf.d/90-guard-kit.conf ] && resolvectl dns | grep -q 127.0.0.2' \
    && pass "upgrade: DNS settings renamed, still dns-guard ($1)" || fail "upgrade: DNS settings ($1)"
  ssh_ '[ "$(grep -c "^# >>> tsfw-kit$" /etc/hosts)" = 1 ] && ! grep -q "^# >>> guard-kit$" /etc/hosts' \
    && pass "upgrade: hosts section renamed, not doubled ($1)" || fail "upgrade: hosts section ($1)"
  ssh_ '[ "$(grep -c "^<!-- .*-kit:begin" ~/.claude/CLAUDE.md)" = 1 ] && grep -q "^<!-- tsfw-kit:begin" ~/.claude/CLAUDE.md && [ ! -e ~/Documents/Cline/Rules/guard-kit.md ]' \
    && pass "upgrade: AI agents' request renamed, one copy ($1)" || fail "upgrade: AI agents' request ($1)"
}

# Ubuntu: the snap Firefox and Chromium are managed - kept, able to read their
# policies, and allowed to run by tor-guard; a sideloaded or other browser snap is not.
# Arch: pacman refuses Tor and unfiltered browsers (the apt pin's counterpart),
# also with its hook folder swapped; Tor that gets in anyway, around a hook
# shadowed by an empty one of the same name, is removed by tor-guard.
pacman_checks() {
  [ "$v" = arch ] || return 0
  ssh_ 'out=$(sudo pacman -S --noconfirm tor 2>&1); ! pacman -Q tor >/dev/null 2>&1 && grep -q "tsfw-kit blocks" <<<"$out"' \
    && pass "pacman: Tor refused" || fail "pacman: Tor installed"
  ssh_ 'sudo pacman -S --noconfirm qutebrowser >/dev/null 2>&1; ! pacman -Q qutebrowser >/dev/null 2>&1' \
    && pass "pacman: an unfiltered browser refused" || fail "pacman: an unfiltered browser installed"
  ssh_ 'mkdir -p /tmp/nohooks; sudo pacman -S --noconfirm --hookdir /tmp/nohooks torbrowser-launcher >/dev/null 2>&1; ! pacman -Q torbrowser-launcher >/dev/null 2>&1' \
    && pass "pacman: refused with another hook folder too" || fail "pacman: --hookdir got around the block"
  ssh_ 'mkdir -p /tmp/shadow && printf "[Trigger]\nOperation = Install\nType = Package\nTarget = nothing-at-all\n[Action]\nWhen = PreTransaction\nExec = /bin/true\n" > /tmp/shadow/00-tsfw-kit-block.hook
        sudo pacman -S --noconfirm --hookdir /tmp/shadow tor >/dev/null 2>&1; pacman -Q tor >/dev/null 2>&1 && echo "(Tor got in around the hook)"' || true
  ssh_ 'for i in $(seq 1 24); do pacman -Q tor >/dev/null 2>&1 || exit 0; sleep 5; done; exit 1' \
    && pass "pacman: tor-guard removed Tor installed around the hook" || fail "pacman: Tor still installed"
}

snap_checks() {
  case $v in ubuntu-*) ;; *) return 0 ;; esac
  ssh_ 'snap list firefox chromium >/dev/null' && pass "snaps: Firefox and Chromium still installed ($1)" || fail "snaps: a managed snap was removed ($1)"
  ssh_ 'snap run --shell firefox -c "grep -q ExtensionSettings /etc/firefox/policies/policies.json"' \
    && pass "snaps: Firefox sees its policies from inside the snap ($1)" || fail "snaps: Firefox can't see its policies ($1)"
  ssh_ "sudo python3 -I -c '
import importlib.util as u, os
s = u.spec_from_file_location(\"tg\", \"/opt/tor-guard/tor-guard.py\"); m = u.module_from_spec(s); s.loader.exec_module(m)
bad = lambda e: m.is_unmanaged_browser(e, [])
ff = os.readlink(\"/snap/firefox/current\"); cr = os.readlink(\"/snap/chromium/current\")
assert not bad(f\"/snap/firefox/{ff}/usr/lib/firefox/firefox\")
assert not bad(f\"/snap/chromium/{cr}/usr/lib/chromium-browser/chrome\")
assert bad(\"/snap/firefox/x1/usr/lib/firefox/firefox\")
assert bad(\"/snap/brave/42/opt/brave.com/brave/brave\")
'" && pass "snaps: tor-guard lets store snaps run, not sideloaded or other browsers ($1)" || fail "snaps: tor-guard's snap decision ($1)"
}

# Real Firefox (Debian's ESR, Ubuntu's snap), driven through Marionette: its
# policies loaded, and what it really shows for blocked and normal sites.
firefox_checks() {
  local out prof fx
  case $v in ubuntu-*) fx=$FX; prof='~/snap/firefox/common/fx-check' ;; *) fx=$FX; prof='~/fx-check' ;; esac
  scp_ "$KIT/tools/vm/firefox-check.py" tester@127.0.0.1:/tmp/firefox-check.py
  out=$(ssh_ "rm -rf $prof; timeout 400 python3 -I /tmp/firefox-check.py $prof $fx" 2>&1 || true)
  echo "$out" | cut -c1-160 > "$LOGS/firefox-$2.txt"
  grep -q '^POLICIES active.*DisablePrivateBrowsing.*ExtensionSettings.*Preferences.*WebsiteFilter' <<<"$out" \
    && pass "firefox: policies active ($2)" || fail "firefox: policies not active ($2): $(grep POLICIES <<<"$out" | cut -c1-120)"
  grep -q 'torproject.org/ -> .*e=blockedByPolicy' <<<"$out" && pass "firefox: Tor site blocked by policy ($2)" || fail "firefox: Tor site not blocked by policy ($2)"
  grep -q 'croxyproxy.com/ -> Reached error page' <<<"$out" && pass "firefox: proxy site blocked ($2)" || fail "firefox: proxy site reachable ($2)"
  if [ "$1" = online ]; then
    grep -q 'pornhub.com/ -> Reached error page' <<<"$out" && pass "firefox: adult site blocked ($2)" || fail "firefox: adult site reachable ($2)"
    grep -q 'example.com/ -> https://example.com/ | Example Domain' <<<"$out" && pass "firefox: normal site loads ($2)" || fail "firefox: normal site doesn't load ($2)"
  fi
}

# A desktop session on a virtual screen: the managed browsers open real windows
# and stay; Firefox from mozilla.org, run from the home folder, is stopped and removed.
desktop_checks() {
  local chrome fx
  chrome=$CHROME; fx=$FX
  ssh_ "setsid nohup Xvfb :99 -screen 0 1280x800x24 >/dev/null 2>&1 < /dev/null & sleep 3
        DISPLAY=:99 setsid nohup $chrome --no-first-run about:blank >/dev/null 2>&1 < /dev/null &
        DISPLAY=:99 setsid nohup $fx about:blank >/dev/null 2>&1 < /dev/null &
        sleep 30" || true
  ssh_ 'pgrep -u tester -f "chromium|chrome" >/dev/null' && pass "desktop: Chromium window stays open" || fail "desktop: Chromium window was closed"
  ssh_ 'pgrep -u tester -f firefox >/dev/null' && pass "desktop: Firefox window stays open" || fail "desktop: Firefox window was closed"
  ssh_ 'pkill -u tester -f "chromium|chrome|firefox"; sleep 3' || true
  # (Downloaded while the VM was prepared; again now if that failed.)
  ssh_ '[ -x ~/apps/firefox/firefox ] || { mkdir -p ~/apps && curl -fsSL --retry 5 --retry-all-errors "https://download.mozilla.org/?product=firefox-latest-ssl&os=linux64&lang=en-US" -o /tmp/ff.tar.xz && tar -xf /tmp/ff.tar.xz -C ~/apps; }' \
    || echo "  (test setup: Firefox from mozilla.org couldn't be downloaded)"
  ssh_ '[ -x ~/apps/firefox/firefox ] && { DISPLAY=:99 setsid nohup ~/apps/firefox/firefox --no-remote about:blank >/dev/null 2>&1 < /dev/null & sleep 30; }' || true
  ssh_ 'pgrep -u tester -af "apps/firefo[x]"; ls -la ~/apps 2>&1; sudo journalctl -u tor-guard --no-pager | grep "apps/firefox"' > "$LOGS/desktop-unmanaged.txt" 2>&1 || true
  ssh_ 'sudo journalctl -u tor-guard --no-pager | grep -qE "blocked pid [0-9]+ /home/tester/apps/firefox/firefox(-bin)?: unmanaged browser"' \
    && pass "desktop: tor-guard stopped Firefox from mozilla.org" || fail "desktop: tor-guard didn't stop the unmanaged Firefox"
  ssh_ '! pgrep -u tester -f "apps/firefo[x]" >/dev/null' && pass "desktop: no unmanaged Firefox process left" || fail "desktop: unmanaged Firefox processes left: $(grep -c apps/firefox "$LOGS/desktop-unmanaged.txt")"
  ssh_ '[ ! -e ~/apps/firefox ]' && pass "desktop: its folder was removed" || fail "desktop: its folder is still there"
  ssh_ 'pkill Xvfb' || true
}

# nsfw-guard end to end with a clean, generated video: noticed on arrival,
# checked, kept; and a player opening an unchecked video is paused until the
# check, then plays. (The explicit-video path is covered without real material.)
nsfw_checks() {
  ssh_ 'ffmpeg -v error -y -f lavfi -i testsrc=duration=20:size=640x480:rate=25 -b:v 1M -pix_fmt yuv420p -f mp4 /tmp/clean.bin && ffmpeg -v error -y -f lavfi -i testsrc2=duration=20:size=640x480:rate=25 -b:v 1M -pix_fmt yuv420p -f mp4 /tmp/clean2.bin && mkdir -p ~/Videos && cp /tmp/clean.bin ~/Videos/arrival-test.mp4' \
    || { fail "nsfw: couldn't make a test video (ffmpeg missing?)"; return; }
  ssh_ 'for i in $(seq 1 120); do sudo journalctl -u nsfw-guard --no-pager | grep -q "clean: /home/tester/Videos/arrival-test.mp4" && break; sleep 3; done
        sudo journalctl -u nsfw-guard --no-pager | grep -q "clean: /home/tester/Videos/arrival-test.mp4" && [ -f ~/Videos/arrival-test.mp4 ]' \
    && pass "nsfw: new video noticed, checked and kept" || fail "nsfw: new video wasn't checked"
  # The writer keeps the file open, so only the player can trigger the check.
  ssh_ 'python3 -c "import shutil,time,os; f=open(os.path.expanduser(\"~/Videos/play-test.mp4\"),\"wb\"); shutil.copyfileobj(open(\"/tmp/clean2.bin\",\"rb\"),f); f.flush(); time.sleep(240)" >/dev/null 2>&1 < /dev/null &
        sleep 3; timeout 400 ffmpeg -v error -re -i ~/Videos/play-test.mp4 -f null - && echo PLAYED' > "$LOGS/nsfw-play.txt" 2>&1 || true
  ssh_ 'sudo journalctl -u nsfw-guard --no-pager | grep -E "paused pid=.*play-test.mp4|clean: /home/tester/Videos/play-test.mp4"' >> "$LOGS/nsfw-play.txt" 2>&1 || true
  grep -q PLAYED "$LOGS/nsfw-play.txt" && grep -q "paused pid=.*play-test.mp4" "$LOGS/nsfw-play.txt" && grep -q "clean: /home/tester/Videos/play-test.mp4" "$LOGS/nsfw-play.txt" \
    && pass "nsfw: player paused for the check, then played" || fail "nsfw: player wasn't paused-checked-resumed ($(tr '\n' ' ' < "$LOGS/nsfw-play.txt" | cut -c1-150))"
}

# Social media: blocked only where --block-social was given, and for good.
social_checks() {
  status() { ssh_ "dig +time=3 +tries=2 $1 A | grep -o 'status: [A-Z]*'" || true; }
  want() { grep -q "$2" <<<"$(status "$1")" && pass "social: $1 $3 ($4)" || fail "social: $1 not $3 ($4)"; }
  case $sc in
    networkmanager) want reddit.com NXDOMAIN blocked "$1"; want bsky.app NXDOMAIN blocked "$1" ;;
    resolved)       want reddit.com NOERROR "left alone" "$1"; want x.com NXDOMAIN blocked "$1" ;;
    *)              want reddit.com NOERROR "left alone" "$1" ;;
  esac
}

# chromium_load URL: what real Chromium (as the normal user) gets. A blocked
# page has an empty DOM and a "Page load failed: net::ERR_..." line.
chromium_load() { ssh_ "PATH=\$PATH:/snap/bin timeout 60 ${CHROME##*/} --headless=new --disable-gpu --dump-dom $1 2>&1" || true; }
blocked() { grep -q 'Page load failed: net::ERR_' <<<"$1" && ! grep -q '<body' <<<"$1"; }

browser_checks() {
  local out
  out=$(chromium_load https://www.torproject.org/)
  grep -q 'ERR_BLOCKED_BY_ADMINISTRATOR' <<<"$out" && pass "chromium: Tor site blocked by policy" || fail "chromium: Tor site not blocked by policy"
  # blockaway.net is in no hosts list: only dns-guard can stop it.
  out=$(chromium_load https://blockaway.net/)
  blocked "$out" && grep -qE 'ERR_NAME_NOT_RESOLVED|ERR_NAME_RESOLUTION_FAILED' <<<"$out" \
    && pass "chromium: proxy site blocked by dns-guard" || fail "chromium: proxy site reachable ($(grep -oE 'net::ERR_[A-Z_]+' <<<"$out" | head -1))"
  out=$(chromium_load https://croxyproxy.com/)
  blocked "$out" && pass "chromium: listed proxy site blocked" || fail "chromium: listed proxy site reachable"
  # Proxy and VPN sites only the HaGeZi bypass list (or the kit's own extra list) has.
  local d; for d in anyproxy.site zerotier.com; do
    ssh_ "dig +time=3 +tries=2 $d A | grep -q 'status: NXDOMAIN'" && pass "dns: $d blocked" || fail "dns: $d not blocked"
  done
  if [ "${1:-}" = online ]; then
    out=$(chromium_load https://example.com/)
    grep -q 'Example Domain' <<<"$out" && pass "chromium: normal site loads" || fail "chromium: normal site doesn't load"
    out=$(chromium_load https://pornhub.com/)
    blocked "$out" && pass "chromium: adult site blocked" || fail "chromium: adult site reachable"
  fi
  ssh_ 'sudo systemctl is-active egress-guard dns-guard tor-guard nsfw-guard ExtensionGuard' | tr '\n' ' '; echo
}

say "AI agents (after install)"
agent_checks
# A layer on top loads the installed helpers under set -u, without KIT.
ssh_ "bash -c 'set -uo pipefail; . /opt/tsfw-kit/lib/common.sh && social_groups | grep -qx Reddit'" \
  && pass "installed helpers load without KIT (for layers on top)" || fail "installed helpers need KIT"
[ "$sc" = upgrade ] && { say "upgrade (after install)"; upgrade_checks "after install"; }

[ "$sc" != offline ] && { say "social media (after install)"; social_checks "after install"; }


snap_checks "after install"
pacman_checks

say "browser (after install)"
if [ "$sc" = offline ]; then browser_checks offline; else browser_checks online; fi
say "firefox (after install)"
if [ "$sc" = offline ]; then firefox_checks offline "after install"; else firefox_checks online "after install"; fi
say "nsfw-guard (after install)"
nsfw_checks
[ "$sc" = company-vpn ] && { say "company VPN (after install)"; company_checks "after install"; }
say "VPNs nobody named (after install)"
vpn_block_checks "after install"
[ "$sc" = offline ] || { say "DNS over TLS (after install)"; dot_checks "after install"; }

say "reboot"
ssh_ 'sudo systemctl reboot' || true
sleep 15; wait_ssh; sleep 20
ssh_ 'sudo /usr/local/sbin/tsfw-kit-check --no-notify' | tee "$LOGS/after-reboot.txt" || true
grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/after-reboot.txt" && pass "all checks pass after reboot" || fail "checks after reboot"
cyc=$(ssh_ 'sudo journalctl -b -o cat | grep -c "ordering cycle"' || true)
[ "${cyc:-0}" = 0 ] && pass "no boot ordering cycles" || fail "boot ordering cycle ($cyc)"
if [ "$sc" = networkmanager ]; then
  ssh_ 'systemctl is-active --quiet NetworkManager' && pass "NetworkManager running after reboot" || fail "NetworkManager not running after reboot"
fi
browser_checks online   # the test's offline rule is gone after a reboot: now online
snap_checks "after reboot"
say "firefox (after reboot)"
firefox_checks online "after reboot"
say "desktop session (after reboot)"
desktop_checks
[ "$sc" = company-vpn ] && { say "company VPN (after reboot)"; company_checks "after reboot"; }
say "VPNs nobody named (after reboot)"
vpn_block_checks "after reboot"
tailscale_checks
say "DNS over TLS (after reboot)"
dot_checks "after reboot"

say "re-run the installer on a protected machine"
set +e
ssh_ "sudo SUDO_USER=tester bash ~/kit/install.sh --yes" > "$LOGS/reinstall.log" 2>&1; rc=$?
set -e
grep -E 'tsfw-kit-check:|  FAIL|^  (FAILED|degraded|Everything|Installed|NOT)' "$LOGS/reinstall.log" || true
[ $rc = 0 ] && pass "re-install exit 0" || fail "re-install exit $rc"
grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/reinstall.log" && pass "self-test all passed after re-install" || fail "self-test after re-install"
say "AI agents (after re-install)"
agent_checks
[ "$sc" = upgrade ] && { say "upgrade (after re-install)"; upgrade_checks "after re-install"; }
snap_checks "after re-install"
say "social media (after re-install without the option)"
social_checks "after re-install"
say "VPNs nobody named and DNS over TLS (after re-install)"
vpn_block_checks "after re-install"
dot_checks "after re-install"

if [ "$sc" = company-vpn ]; then
  say "company VPN (after re-install): kept, can't be widened, tampering caught"
  company_checks "after re-install"
  before=$(ssh_ 'sudo cat /etc/tsfw-kit/company-vpn.json')
  refused "--yes --company-vpn 10-0-2-2.sslip.io:1194/udp,other.example.com:443/tcp" "first install" "adding a server on a re-run"
  refused "--yes $CV_ARGS" "first install" "giving it again on a re-run"
  [ "$(ssh_ 'sudo cat /etc/tsfw-kit/company-vpn.json')" = "$before" ] && pass "allowance unchanged by the refused re-runs" || fail "a refused re-run changed the allowance"
  ssh_ 'sudo nft insert rule inet egress_guard out udp dport 51820 accept'
  ssh_ 'sudo /usr/local/sbin/tsfw-kit-check --no-notify' > "$LOGS/check-tampered.txt" 2>&1 || true
  grep -q 'FAIL.*egress_guard: only the company VPN allowance' "$LOGS/check-tampered.txt" \
    && pass "self-test catches a hand-added accept rule" || fail "self-test missed a hand-added accept rule"
  ssh_ 'sudo systemctl restart egress-guard; sleep 5; sudo /usr/local/sbin/tsfw-kit-check --no-notify' > "$LOGS/check-restored.txt" 2>&1 || true
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/check-restored.txt" && pass "restarting egress-guard drops it, allowance back" || fail "after restarting egress-guard"
  say "company VPN: --remove-company-vpn"
  ssh_ "sudo SUDO_USER=tester bash ~/kit/install.sh --yes --remove-company-vpn" > "$LOGS/remove.log" 2>&1 && pass "removal re-run exit 0" || fail "removal re-run"
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/remove.log" && pass "self-test passes after removal" || fail "self-test after removal"
  vpn_up corp-udp && fail "VPN: the named server still connects after removal" || pass "VPN: blocked again after removal"
  ssh_ '[ ! -e /etc/tsfw-kit/company-vpn.json ] && [ ! -e /etc/systemd/system/egress-guard.service.d/company-vpn.conf ] && ! sudo nft list chain inet egress_guard out | grep -qE "accept$|accept comment"' \
    && pass "removal: nothing of the allowance left" || fail "removal: leftovers"
fi

# Any machine: an allowance made by hand, not given at the first install, is
# caught by the self-test and removed by a re-run.
if [ "$sc" = networkmanager ]; then
  say "a hand-made VPN allowance"
  ssh_ 'sudo mkdir -p /etc/systemd/system/egress-guard.service.d && printf "[Service]\nExecStart=/usr/sbin/nft insert rule inet egress_guard out udp dport 1194 accept\n" | sudo tee /etc/systemd/system/egress-guard.service.d/company-vpn.conf >/dev/null && sudo systemctl daemon-reload && sudo systemctl restart egress-guard'
  ssh_ 'sudo /usr/local/sbin/tsfw-kit-check --no-notify' > "$LOGS/check-handmade.txt" 2>&1 || true
  grep -q 'FAIL.*egress_guard: no exceptions' "$LOGS/check-handmade.txt" && pass "self-test catches it" || fail "self-test missed a hand-made allowance"
  ssh_ "sudo SUDO_USER=tester bash ~/kit/install.sh --yes" > "$LOGS/reinstall-handmade.log" 2>&1 || true
  grep -q 'tsfw-kit-check: \([0-9]*\)/\1 passed' "$LOGS/reinstall-handmade.log" && ssh_ '[ ! -e /etc/systemd/system/egress-guard.service.d/company-vpn.conf ] && ! sudo nft list chain inet egress_guard out | grep -qE "accept$|accept comment"' \
    && pass "a re-run removes it" || fail "a re-run left the hand-made allowance"
fi

# SELinux (Fedora): the kit must work without a single denial.
if ssh_ 'command -v getenforce >/dev/null && [ "$(getenforce)" = Enforcing ]'; then
  ssh_ 'sudo journalctl --no-pager -o cat | grep -E "avc: +denied"' > "$LOGS/selinux.txt" 2>&1 || true
  [ ! -s "$LOGS/selinux.txt" ] && pass "selinux: enforcing, no denials" || fail "selinux: $(wc -l < "$LOGS/selinux.txt") denials: $(head -1 "$LOGS/selinux.txt" | cut -c1-200)"
fi
ssh_ 'sudo journalctl --no-pager -u nsfw-guard -u tor-guard' > "$LOGS/guards-all-boots.txt" 2>&1 || true
ssh_ 'sudo cat /var/lib/tsfw-kit/install-status; sudo journalctl -b --no-pager -u dns-guard -u dns-guard-tls -u dns-guard-upstream -u tor-guard -u egress-guard -u ExtensionGuard -u nsfw-guard -u tsfw-company-vpn' > "$LOGS/journal.txt" 2>&1 || true
say "result: $FAILS failure(s)"
exit $((FAILS > 0))
