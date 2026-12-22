#!/bin/bash
# Installs the kit in a real VM (KVM) and checks it end to end:
# install, Chromium obeying the policies, a reboot, and a re-install.
#
#   tools/vm-test.sh OS SCENARIO
#   OS: 12|13|14 (Debian), ubuntu-22.04|ubuntu-24.04|ubuntu-26.04, fedora-44|fedora-45
#   SCENARIO:
#     offline         plain DNS; the VM has no internet during the install, so
#                     everything comes from the bundle (tools/build-bundle.sh)
#     networkmanager  NetworkManager installed and managing DNS, online
#     resolved        systemd-resolved managing DNS, online
#     upgrade         guard-kit 1.1.0 (before the rename) first, then this
#                     kit over it: settings move, the old checker retires
#     release         the published release, installed the way a stranger
#                     would: the one-line get.sh, nothing copied in
#
# Needs qemu-system-x86, qemu-utils, genisoimage and /dev/kvm. Logs go to vm-logs/.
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
  *) echo "unknown OS $v"; exit 64 ;;
esac
case $v in
  ubuntu-*) distro="Ubuntu ${v#ubuntu-}"; bid="ubuntu${v#ubuntu-}" ;;
  fedora-*) distro="Fedora ${v#fedora-}"; bid="fedora${v#fedora-}" ;;
  *) distro="Debian $v"; bid="debian$v" ;;
esac
# Each OS's browser commands (Ubuntu's are snaps; Fedora's Chromium is chromium-browser).
case $v in
  ubuntu-*) CHROME=/snap/bin/chromium; FX=/snap/bin/firefox ;;
  fedora-*) CHROME=chromium-browser; FX=firefox ;;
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
  *) pkgs="chromium firefox-esr"; snaps=":" ;;
esac
# For the desktop checks: a virtual screen, and Firefox from mozilla.org in the
# home folder - a browser the kit doesn't manage, which tor-guard must stop.
case $v in
  fedora-*) desktop='dnf -y -q install xorg-x11-server-Xvfb gtk3 alsa-lib dbus-glib libX11-xcb xz >/dev/null' ;;
  *) desktop='apt-get install -y -qq xvfb libgtk-3-0t64 libasound2t64 libdbus-glib-1-2 libx11-xcb1 >/dev/null 2>&1 || apt-get install -y -qq xvfb libgtk-3-0 libasound2 libdbus-glib-1-2 libx11-xcb1 >/dev/null' ;;
esac
desktop="$desktop
mkdir -p /home/tester/apps && curl -fsSL \"https://download.mozilla.org/?product=firefox-latest-ssl&os=linux64&lang=en-US\" -o /tmp/ff.tar.xz && tar -xf /tmp/ff.tar.xz -C /home/tester/apps && chown -R tester: /home/tester/apps"

case $sc in
  networkmanager) case $v in fedora-*) pkgs="$pkgs NetworkManager" ;; *) pkgs="$pkgs network-manager" ;; esac ;;
  resolved|upgrade) pkgs="$pkgs systemd-resolved" ;;
esac
case $sc in
  networkmanager) prep='printf "[main]\ndns=default\nrc-manager=file\n" > /etc/NetworkManager/conf.d/10-dns.conf
printf "[keyfile]\nunmanaged-devices=none\n" > /etc/NetworkManager/conf.d/10-manage.conf
systemctl restart NetworkManager; sleep 5' ;;
  resolved|upgrade) prep='systemctl enable --now systemd-resolved
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf' ;;
  *) prep=':' ;;
esac
# Fedora runs resolved by default, /etc/resolv.conf linked into it: here
# NetworkManager alone manages DNS, as on a machine with resolved switched off.
case $v-$sc in fedora-*-networkmanager) prep="systemctl disable --now systemd-resolved
[ -L /etc/resolv.conf ] && rm -f /etc/resolv.conf
$prep" ;; esac
{
  echo "#cloud-config"
  echo "users:"
  echo "  - name: tester"
  echo "    sudo: ALL=(ALL) NOPASSWD:ALL"
  echo "    shell: /bin/bash"
  echo "    ssh_authorized_keys: [$(cat "$W/key.pub")]"
  echo "package_update: true"
  echo "packages: [$(echo $pkgs | sed 's/ /, /g')]"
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
cleanup() { [ -f "$W/qemu.pid" ] && kill "$(cat "$W/qemu.pid")" 2>/dev/null || true; }
trap cleanup EXIT

say "boot ($sc)"
boot
for i in $(seq 1 120); do ssh_ test -f /var/lib/cloud/ready-for-test && break; sleep 5; done
ssh_ 'cat /etc/os-release | grep PRETTY; python3 -V; readlink -f /etc/resolv.conf; systemctl is-active NetworkManager systemd-resolved 2>/dev/null | tr "\n" " "' | tee "$LOGS/vm-info.txt"

say "AI agents: existing notes, and symlinks that try to lead root elsewhere"
ssh_ 'mkdir -p ~/.gemini ~/.codex && printf "my own notes\n" > ~/.gemini/GEMINI.md && ln -sfn /etc/shadow ~/.codex/AGENTS.md && ln -sfn /etc ~/.kiro'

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

say "browser (after install)"
if [ "$sc" = offline ]; then browser_checks offline; else browser_checks online; fi
say "firefox (after install)"
if [ "$sc" = offline ]; then firefox_checks offline "after install"; else firefox_checks online "after install"; fi
say "nsfw-guard (after install)"
nsfw_checks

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

# SELinux (Fedora): the kit must work without a single denial.
if ssh_ 'command -v getenforce >/dev/null && [ "$(getenforce)" = Enforcing ]'; then
  ssh_ 'sudo journalctl --no-pager -o cat | grep -E "avc: +denied"' > "$LOGS/selinux.txt" 2>&1 || true
  [ ! -s "$LOGS/selinux.txt" ] && pass "selinux: enforcing, no denials" || fail "selinux: $(wc -l < "$LOGS/selinux.txt") denials: $(head -1 "$LOGS/selinux.txt" | cut -c1-200)"
fi
ssh_ 'sudo journalctl --no-pager -u nsfw-guard -u tor-guard' > "$LOGS/guards-all-boots.txt" 2>&1 || true
ssh_ 'sudo cat /var/lib/tsfw-kit/install-status; sudo journalctl -b --no-pager -u dns-guard -u tor-guard -u egress-guard -u ExtensionGuard -u nsfw-guard' > "$LOGS/journal.txt" 2>&1 || true
say "result: $FAILS failure(s)"
exit $((FAILS > 0))
