"""tor-guard: keeps Tor, Tor Browser and unmanaged browsers off this machine.

Only the managed browsers (Chromium, Firefox ESR, Zen, Epiphany - the ones the
policies, extensions and DNS locks cover) may run. Any other browser - Flatpak,
Snap, AppImage, tarball, or a renamed copy - is treated like Tor below, except
that headless browsers (test tooling) are left alone.

Runs as root. Four layers, so no install method gets through:

  1. Processes: every new process is checked. Tor, arti, the pluggable
     transports (obfs4/lyrebird/snowflake/webtunnel/...) and Tor Browser are
     recognised by name, by path, and by strings inside the executable itself,
     so renamed binaries, portable bundles, Flatpak/Snap/AppImage copies and
     copies inside Docker containers are all caught. Matches are frozen
     (SIGSTOP), their files deleted, then killed. VMs booting a Tails or
     Whonix image are killed too.
  2. Files: Tor Browser bundles/tarballs and Tails/Whonix images are swept
     from home, temp and install directories.
  3. Packages: Tor .debs (dpkg -i bypasses the apt pin), .rpms (rpm -i
     bypasses dnf's exclude list) and Arch packages (pacman --hookdir bypasses
     the hook), Tor Flatpaks (system or per-user) and Tor snaps are removed.
  4. Network: an nftables table drops traffic, from the host and anything it
     forwards (Docker, VMs), to every public Tor relay and to the servers of
     the Tor/Tails/Whonix download sites, so no browser or downloader (curl,
     wget, anything with its own DNS) can fetch Tor. Both lists are refreshed
     every few hours and cached for offline boots.

Every action is logged (journalctl -u tor-guard).
"""

import fnmatch
import json
import os
import re
import shutil
import signal
import subprocess
import threading
import time
import urllib.request

STATE_DIR = "/var/lib/tor-guard"
RELAY_CACHE = os.path.join(STATE_DIR, "relays.json")
SITE_CACHE = os.path.join(STATE_DIR, "sites.json")
SELF_DIR = "/opt/tor-guard/"
POLL_SECONDS = 0.5
SWEEP_SECONDS = 600         # full file/package sweep
QUICK_SWEEP_SECONDS = 15    # Downloads folders and package lists
RELAY_REFRESH_SECONDS = 6 * 3600
ONIONOO = "https://onionoo.torproject.org/summary?type=relay&running=true"
# Resolved over DoH so /etc/hosts (which points these at 0.0.0.0) is bypassed.
DOH = "https://family.cloudflare-dns.com/dns-query?name={}&type={}"
SITE_DOMAINS = (
    "torproject.org", "www.torproject.org", "dist.torproject.org",
    "archive.torproject.org", "gitlab.torproject.org", "support.torproject.org",
    "tb-manual.torproject.org", "community.torproject.org", "forum.torproject.org",
    "blog.torproject.org", "bridges.torproject.org", "check.torproject.org",
    "aus1.torproject.org", "aus2.torproject.org", "cdn.torproject.org",
    "deb.torproject.org", "tails.net", "www.tails.net", "download.tails.net",
    "whonix.org", "www.whonix.org", "download.whonix.org", "onionshare.org",
)
# Never IP-block addresses shared with these (tor.eff.org shares eff.org's IP;
# onionoo serves the relay list). Those sites stay blocked by name only.
SHARED_DOMAINS = ("onionoo.torproject.org", "eff.org", "www.eff.org")

# /proc/PID/comm is truncated to 15 characters.
TOR_NAMES = {
    "tor", "arti", "obfs4proxy", "lyrebird", "snowflake-clien", "webtunnel-cli",
    "webtunnel-clie", "conjure-client", "meek-client", "meek-client-tor",
    "torbrowser-laun", "onionshare", "onionshare-cli", "onionshare-gui",
    "orjail", "torsocks", "torify", "torpy_cli", "oniux",
}
# Strings found only in these programs' executables.
EXE_SIGNATURES = (
    b"Tor can't help you if you use it wrong",
    b"__OwningControllerProcess",
    b"DataDirectoryGroupReadable",
    b"tor_circmgr", b"tor-circmgr", b"arti_client", b"arti-client",
    b"tpo/anti-censorship/pluggable-transports",
    b"gitlab.com/yawning/obfs4",
)
MAX_EXE_SCAN = 128 * 1024 * 1024
PATH_RE = re.compile(r"(?i)(tor[ _-]?browser|torbrowser|/TorBrowser/|onionshare|/arti$)")
IMAGE_RE = re.compile(r"(?i)(tails-(amd64|i386)[^/]*\.(iso|img)|whonix[^/]*\.(ova|qcow2|vmdk|vdi|libvirt[^/]*|xz|iso))$")
ARCHIVE_RE = re.compile(r"(?i)^(tor-?browser|torbrowser|tor-expert-bundle|tor-win|tor-linux|tor-package|onionshare)[^/]*\.(tar\.xz|tar\.gz|tar|zip|xz|gz|exe|dmg|apk|appimage|deb|rpm|flatpak|flatpakref|snap|asc)$")
FLATPAK_RE = re.compile(r"(?i)(torproject|torbrowser|micahflee|onionshare|tor-?browser|\.tor$|\.arti$)")
# Browsers are recognised by executable name; only these exact files may run.
BROWSER_NAMES = {
    "brave", "brave-browser", "chrome", "google-chrome", "chromium", "chromium-browser",
    "msedge", "microsoft-edge", "vivaldi", "vivaldi-bin", "opera", "yandex_browser",
    "yandex-browser", "thorium", "ungoogled-chromium", "helium", "supermium", "catsxp",
    "firefox", "firefox-bin", "firefox-esr", "librewolf", "waterfox", "floorp",
    "mullvadbrowser", "zen", "zen-bin", "palemoon", "basilisk", "seamonkey", "icecat",
    "falkon", "qutebrowser", "midori", "epiphany", "konqueror", "ladybird", "otter-browser",
    "netsurf", "netsurf-gtk", "dillo", "surf", "nyxt",
}
# The installer finds where this OS actually puts each managed browser and
# records it here; the defaults below cover Debian if that file is missing.
BROWSERS_FILE = "/etc/tsfw-kit/browsers.json"
MANAGED_BROWSERS = {
    "/usr/lib/chromium/chromium",
    "/usr/lib/firefox-esr/firefox-esr",
    "/usr/lib/firefox/firefox",
    "/usr/bin/epiphany",
}
# Snap browsers the OS layer manages (Ubuntu: firefox, chromium); none on Debian.
MANAGED_SNAPS = set()
try:
    with open(BROWSERS_FILE) as _f:
        _b = json.load(_f)
        MANAGED_BROWSERS.update(_b.get("managed", []))
        MANAGED_SNAPS.update(_b.get("managed_snaps", []))
except (OSError, ValueError):
    pass
# Zen is installed per user as a tarball; its policy lives in /etc/zen/policies.
for _home in ["/root"] + [os.path.join("/home", h) for h in (os.listdir("/home") if os.path.isdir("/home") else [])]:
    for _exe in ("zen", "zen-bin"):
        MANAGED_BROWSERS.add(os.path.join(_home, ".tarball-installations/zen", _exe))
BROWSER_DIR_RE = re.compile(r"(?i)(brave|chrom|firefox|librewolf|vivaldi|opera|edge|waterfox|floorp|mullvad|thorium|yandex|palemoon|ungoogled|helium|supermium|ladybird|zen)")
# Developer tooling keeps its own browser builds here; they are killed when run
# with a window, but never deleted.
TOOLING_PARTS = ("/node_modules/", "/.cache/", "/ms-playwright", "/puppeteer", "/.local/share/")
BROWSER_FLATPAK_RE = re.compile(r"(?i)^(org\.ecosia\.|com\.flow_browser\.|io\.github\.OkuBrowser\.|org\\.ecosia\\.|com\\.flow_browser\\.|io\\.github\\.OkuBrowser\\.|com\.brave\.|org\.chromium\.|io\.github\.ungoogled_software\.|com\.github\.Eloston\.|org\.mozilla\.firefox|io\.gitlab\.librewolf|com\.vivaldi\.|com\.google\.Chrome|com\.microsoft\.Edge|com\.opera\.|net\.mullvad\.MullvadBrowser|one\.ablaze\.floorp|net\.waterfox\.|org\.gnome\.Epiphany|org\.kde\.falkon|org\.kde\.konqueror|org\.qutebrowser\.|io\.github\.zen_browser\.|app\.zen_browser\.|ru\.yandex\.|org\.midori_browser\.|io\.github\.Alex313031\.|com\.github\.Alex313031\.|org\.ladybird\.|com\.github\.mrsamtheman)")
SNAP_RE = re.compile(r"(?i)^(tor|tor-browser|torbrowser.*|onionshare|arti|obfs4proxy|snowflake.*|firefox|chromium|brave|vivaldi|opera|librewolf|mullvad-browser|floorp|waterfox|thorium.*|epiphany)$")
DEB_PACKAGES = (
    "tor", "tor-geoipdb", "torbrowser-launcher", "torsocks", "obfs4proxy",
    "lyrebird", "snowflake-client", "webtunnel", "onionshare", "onionshare-cli",
    "nyx", "onioncircuits", "arti", "tor-arm", "python3-torpy", "oniux",
    # unmanaged browsers (the apt pin stops apt; this catches dpkg -i)
    "brave-browser", "brave-browser-beta", "brave-browser-nightly", "google-chrome-stable",
    "google-chrome-beta", "google-chrome-unstable", "microsoft-edge-stable",
    "microsoft-edge-beta", "microsoft-edge-dev", "vivaldi-stable", "vivaldi-snapshot",
    "opera-stable", "opera-beta", "yandex-browser-stable", "yandex-browser-beta",
    "librewolf", "waterfox", "floorp", "mullvad-browser", "thorium-browser", "falkon",
    "qutebrowser", "midori", "konqueror", "surf", "netsurf-gtk", "dillo", "ungoogled-chromium",
)

# The same on rpm systems (Fedora's names where they differ).
RPM_PACKAGES = DEB_PACKAGES + ("obfs4", "snowflake", "netsurf")

# On pacman systems (Arch), as patterns: AUR packages add -bin or -git. The
# same list as system/pacman-block.hook, which stops pacman installing them.
PACMAN_PATTERNS = (
    "tor", "tor-*", "torbrowser*", "tor-browser*", "torsocks*", "obfs4proxy*", "lyrebird*",
    "snowflake*", "webtunnel*", "onionshare*", "onioncircuits*", "nyx", "arti", "arti-*",
    "oniux*", "python-torpy*", "mullvad-browser*", "tails*", "whonix*", "vivaldi*", "brave",
    "brave-*", "opera", "opera-*", "yandex-browser*", "google-chrome*", "microsoft-edge*",
    "librewolf*", "falkon*", "qutebrowser*", "midori*", "konqueror*", "netsurf*", "dillo*",
    "surf", "surf-*", "ungoogled-chromium*", "thorium*", "floorp*", "waterfox*",
)

SWEEP_ROOTS = ("/home", "/root", "/tmp", "/var/tmp", "/opt", "/usr/local", "/srv",
               "/media", "/mnt", "/run/media")
SWEEP_SKIP = ("/node_modules", "/.git", "/proc", "/sys", SELF_DIR.rstrip("/"))
PROTECTED = {"/", "/home", "/root", "/tmp", "/var/tmp", "/opt", "/usr", "/usr/local",
             "/srv", "/media", "/mnt", "/run/media", "/var", "/etc"}

seen = {}        # pid -> executable when last checked (an exec changes it)
sig_cache = {}   # (dev, ino, mtime, size) -> bool


def log(msg):
    print(msg, flush=True)


def run(cmd, timeout=300):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except Exception as e:
        log(f"command failed: {cmd}: {e}")
        return None


def notify_all(body):
    for bus in _user_buses():
        uid = bus.split("/")[3]
        user = run(["id", "-nu", uid])
        if not user or not user.stdout.strip():
            continue
        threading.Thread(target=run, daemon=True, args=([
            "runuser", "-u", user.stdout.strip(), "--", "env",
            f"DBUS_SESSION_BUS_ADDRESS=unix:path={bus}",
            "gdbus", "call", "--session", "--dest", "org.freedesktop.Notifications",
            "--object-path", "/org/freedesktop/Notifications",
            "--method", "org.freedesktop.Notifications.Notify",
            "tor-guard", "0", "dialog-warning", "Tor blocked", body, "[]", "{}", "8000"],), kwargs={"timeout": 10}).start()


def _user_buses():
    try:
        return [f"/run/user/{u}/bus" for u in os.listdir("/run/user") if os.path.exists(f"/run/user/{u}/bus")]
    except OSError:
        return []


def remove(path, why):
    path = os.path.normpath(path)
    # Paths may be reached through /proc/PID/root (containers); judge the real one.
    logical = re.sub(r"^/proc/\d+/root(?=/|$)", "", path) or "/"
    if (logical in PROTECTED or logical.count("/") < 2 or os.path.dirname(logical) == "/home"
            or (logical + "/").startswith(SELF_DIR) or logical.startswith(("/usr/lib/", "/lib/"))
            and os.path.isdir(path)):
        log(f"refusing to delete protected path {path}")
        return
    try:
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path, ignore_errors=True)
        else:
            os.remove(path)
        log(f"deleted {path} ({why})")
    except FileNotFoundError:
        pass
    except OSError as e:
        log(f"could not delete {path}: {e}")


# ---------- processes ----------

def read(path, mode="r"):
    try:
        with open(path, mode) as f:
            return f.read()
    except OSError:
        return None


def exe_has_signature(pid):
    try:
        st = os.stat(f"/proc/{pid}/exe")
    except OSError:
        return False
    key = (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
    if key in sig_cache:
        return sig_cache[key]
    found = False
    if st.st_size <= MAX_EXE_SCAN:
        overlap = max(len(s) for s in EXE_SIGNATURES)
        try:
            with open(f"/proc/{pid}/exe", "rb") as f:
                tail = b""
                while not found:
                    chunk = f.read(4 * 1024 * 1024)
                    if not chunk:
                        break
                    buf = tail + chunk
                    found = any(s in buf for s in EXE_SIGNATURES)
                    tail = buf[-overlap:]
        except OSError:
            pass
    sig_cache[key] = found
    return found


def bundle_root(host_path):
    """The Tor Browser bundle directory containing host_path, if any."""
    d = os.path.dirname(host_path)
    for _ in range(6):
        if os.path.isdir(os.path.join(d, "Browser", "TorBrowser")):
            return d
        parent = os.path.dirname(d)
        if parent == d:
            break
        d = parent
    return None


def bundle_targets(root):
    """What to delete for a bundle. A bundle unpacked straight into a shared
    folder (say ~/Downloads/Browser) loses only its own parts, not the folder."""
    if re.search(r"(?i)tor", os.path.basename(root)):
        return [root]
    return [os.path.join(root, "Browser"), os.path.join(root, "start-tor-browser.desktop")]


# A managed snap runs from /snap/NAME/REVISION/...; the installer records it
# under /snap/NAME/current/..., which survives refreshes. Only store revisions
# count: a sideloaded snap (x1, x2...) could be any build.
SNAP_REV_RE = re.compile(r"^/snap/([^/]+)/[0-9]+/")


def is_unmanaged_browser(exe, args):
    if os.path.basename(exe) not in BROWSER_NAMES or exe in MANAGED_BROWSERS:
        return False
    m = SNAP_REV_RE.match(exe)
    if m and m.group(1) in MANAGED_SNAPS and SNAP_REV_RE.sub(r"/snap/\1/current/", exe) in MANAGED_BROWSERS:
        return False
    # Headless instances (Playwright, Puppeteer, CI tooling) show nothing.
    return not any(a in ("--headless", "-headless") or a.startswith("--headless=") for a in args)


def browser_targets(pid, exe):
    """What to delete: the AppImage, or a portable browser's own folder."""
    env = read(f"/proc/{pid}/environ", "rb") or b""
    for var in env.split(b"\0"):
        if var.startswith(b"APPIMAGE="):
            return [f"/proc/{pid}/root" + var[9:].decode(errors="replace")]
    folder = os.path.dirname(exe)
    if (folder.startswith(("/home/", "/tmp/", "/var/tmp/", "/opt/", "/root/"))
            and not any(t in folder + "/" for t in TOOLING_PARTS)
            and BROWSER_DIR_RE.search(os.path.basename(folder))):
        return [f"/proc/{pid}/root" + folder]
    return []


def classify(pid):
    """Return (reason, files_to_delete) or None."""
    try:
        exe = os.readlink(f"/proc/{pid}/exe")
    except OSError:
        return None  # kernel thread or gone
    exe = exe.removesuffix(" (deleted)")
    if exe.startswith(SELF_DIR):
        return None
    comm = (read(f"/proc/{pid}/comm") or "").strip()
    raw = read(f"/proc/{pid}/cmdline", "rb") or b""
    args = [a.decode(errors="replace") for a in raw.split(b"\0") if a]
    argv0 = args[0] if args else ""
    # Paths as seen from this process's own root (handles containers).
    host_exe = f"/proc/{pid}/root" + exe

    if is_unmanaged_browser(exe, args):
        return "unmanaged browser", browser_targets(pid, exe), exe

    reason = None
    exe_is_tor = False
    if exe_has_signature(pid):
        reason = "tor executable"
        exe_is_tor = True
    elif PATH_RE.search(exe):
        reason = "tor browser path"
        exe_is_tor = True
    elif PATH_RE.search(argv0) or any("/TorBrowser/" in a for a in args):
        reason = "tor browser path"
    elif bundle_root(host_exe):
        reason = "tor browser bundle"
    elif comm in TOR_NAMES or os.path.basename(argv0) in TOR_NAMES:
        reason = f"tor program name ({comm})"
    elif any(IMAGE_RE.search(a) for a in args):
        reason = "vm running tails/whonix"

    if not reason:
        return None

    # Only the executable itself is ever deleted, and only when it is the Tor
    # program; a tool that merely mentions Tor (ls, grep, an editor) is killed
    # but never removed.
    files = []
    root = bundle_root(host_exe) if exe_is_tor else None
    if root:
        files.extend(bundle_targets(root))
    elif exe_is_tor:
        files.append(host_exe)
    for a in args:
        if a.startswith("/") and IMAGE_RE.search(a) and os.path.isfile(f"/proc/{pid}/root" + a):
            files.append(f"/proc/{pid}/root" + a)
    return reason, files, exe


def scan_processes():
    current = set()
    hits = []
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        pid = int(name)
        current.add(pid)
        if pid == os.getpid():
            continue
        # Checked again after an exec: a shell that forks and then execs a
        # browser keeps its pid, and the first look may have caught the shell.
        try:
            exe = os.readlink(f"/proc/{pid}/exe")
        except OSError:
            exe = None
        if pid in seen and seen[pid] == exe:
            continue
        seen[pid] = exe
        r = classify(pid)
        if r:
            hits.append((pid, *r))
    for pid in seen.keys() - current:
        del seen[pid]
    if not hits:
        return
    # A portable browser's helpers (crash reporter and the like) run from its
    # folder under other names; they go with it.
    folders = {os.path.dirname(exe) + "/" for _, reason, files, exe in hits
               if reason == "unmanaged browser" and files}
    if folders:
        known = {h[0] for h in hits}
        for name in os.listdir("/proc"):
            if not name.isdigit() or int(name) in known:
                continue
            try:
                exe = os.readlink(f"/proc/{name}/exe").removesuffix(" (deleted)")
            except OSError:
                continue
            if exe.startswith(tuple(folders)):
                hits.append((int(name), "unmanaged browser", [], exe))
    for pid, *_ in hits:
        try:
            os.kill(pid, signal.SIGSTOP)
        except ProcessLookupError:
            pass
    for pid, reason, files, exe in hits:
        log(f"blocked pid {pid} {exe}: {reason}")
        for f in files:
            remove(f, reason)
    for pid, *_ in hits:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    what = "An unmanaged browser" if all(h[1] == "unmanaged browser" for h in hits) else "A Tor program"
    notify_all(f"{what} was stopped and removed, as you asked.")


def watch_processes():
    while True:
        try:
            scan_processes()
        except Exception as e:
            log(f"process scan error: {e}")
        time.sleep(POLL_SECONDS)


# ---------- files and packages ----------

def check_entry(dirpath, name, is_dir):
    path = os.path.join(dirpath, name)
    if is_dir:
        if os.path.isdir(os.path.join(path, "Browser", "TorBrowser")):
            for t in bundle_targets(path):
                remove(t, "tor browser bundle")
            return True
        return False
    if ARCHIVE_RE.match(name) or IMAGE_RE.search(name) or name == "start-tor-browser.desktop":
        remove(path, "tor download / tails / whonix image")
        return True
    return False


def sweep_tree(top, max_depth=None):
    base = top.rstrip("/").count("/")
    for dirpath, dirs, files in os.walk(top, followlinks=False):
        if any(s in dirpath for s in SWEEP_SKIP):
            dirs[:] = []
            continue
        if max_depth is not None and dirpath.count("/") - base >= max_depth:
            dirs[:] = []
        dirs[:] = [d for d in dirs if not check_entry(dirpath, d, True)]
        for f in files:
            check_entry(dirpath, f, False)


def download_dirs():
    out = []
    for home in ["/root"] + [os.path.join("/home", h) for h in _ls("/home")]:
        for sub in ("Downloads", "Desktop", ".local/share/torbrowser", ".cache/torbrowser"):
            p = os.path.join(home, sub)
            if os.path.isdir(p):
                out.append(p)
    return out


def _ls(d):
    try:
        return os.listdir(d)
    except OSError:
        return []


def remove_packages():
    # Debs installed with dpkg -i bypass the apt pin.
    q = run(["dpkg-query", "-W", "-f", "${Package} ${db:Status-Abbrev}\n"]) if shutil.which("dpkg-query") else None
    if q:
        installed = {l.split()[0] for l in q.stdout.splitlines() if len(l.split()) > 1 and l.split()[1].startswith("i")}
        bad = sorted(installed.intersection(DEB_PACKAGES))
        if bad:
            log(f"purging packages: {bad}")
            run(["dpkg", "--purge", "--force-depends"] + bad)
    elif shutil.which("rpm"):
        # Rpms installed with rpm -i bypass dnf's exclude list.
        q = run(["rpm", "-qa", "--qf", "%{NAME}\n"])
        bad = sorted(set(q.stdout.split()).intersection(RPM_PACKAGES)) if q else []
        if bad:
            log(f"removing packages: {bad}")
            run(["rpm", "-e", "--nodeps"] + bad)
    elif shutil.which("pacman"):
        # Packages installed with the hook bypassed (pacman --hookdir).
        q = run(["pacman", "-Qq"])
        bad = sorted(p for p in (q.stdout.split() if q else [])
                     if any(fnmatch.fnmatchcase(p, pat) for pat in PACMAN_PATTERNS))
        if bad:
            log(f"removing packages: {bad}")
            run(["pacman", "-Rdd", "--noconfirm"] + bad)
    # Flatpaks, system-wide and per user.
    for app in _ls("/var/lib/flatpak/app"):
        if FLATPAK_RE.search(app) or BROWSER_FLATPAK_RE.match(app):
            log(f"uninstalling system flatpak {app}")
            run(["flatpak", "uninstall", "--system", "-y", "--noninteractive", "--delete-data", app])
            remove(os.path.join("/var/lib/flatpak/app", app), "tor flatpak")
    for h in _ls("/home"):
        appdir = os.path.join("/home", h, ".local/share/flatpak/app")
        for app in _ls(appdir):
            if FLATPAK_RE.search(app) or BROWSER_FLATPAK_RE.match(app):
                log(f"uninstalling user flatpak {app} for {h}")
                run(["runuser", "-u", h, "--", "flatpak", "uninstall", "--user", "-y",
                     "--noninteractive", "--delete-data", app])
                remove(os.path.join(appdir, app), "tor flatpak")
    # Snaps. A managed one stays, if it came from the store.
    for s in _ls("/snap"):
        if s in MANAGED_SNAPS:
            try:
                if not os.readlink(os.path.join("/snap", s, "current")).startswith("x"):
                    continue
            except OSError:
                continue
        if SNAP_RE.match(s) or s in MANAGED_SNAPS:
            log(f"removing snap {s}")
            run(["snap", "remove", "--purge", s])


def sweep_loop():
    last_full = 0
    while True:
        try:
            remove_packages()
            for d in download_dirs():
                sweep_tree(d, max_depth=6)
            if time.time() - last_full > SWEEP_SECONDS:
                for r in SWEEP_ROOTS:
                    if os.path.isdir(r):
                        sweep_tree(r)
                last_full = time.time()
        except Exception as e:
            log(f"sweep error: {e}")
        time.sleep(QUICK_SWEEP_SECONDS)


# ---------- network ----------

def fetch_relays():
    req = urllib.request.Request(ONIONOO, headers={"User-Agent": "tor-guard"})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = json.load(r)
    v4, v6 = set(), set()
    for relay in data.get("relays", []):
        for a in relay.get("a", []):
            if a.startswith("["):
                v6.add(a.strip("[]"))
            elif ":" in a:
                v6.add(a)
            else:
                v4.add(a)
    if len(v4) < 1000:
        raise ValueError(f"suspiciously small relay list ({len(v4)})")
    return sorted(v4), sorted(v6)


def resolve(name):
    out = set()
    for rtype in ("A", "AAAA"):
        req = urllib.request.Request(DOH.format(name, rtype),
                                     headers={"accept": "application/dns-json", "User-Agent": "tor-guard"})
        with urllib.request.urlopen(req, timeout=20) as r:
            data = json.load(r)
        out.update(a["data"] for a in data.get("Answer", []) if a.get("type") in (1, 28))
    return out


def resolve_sites():
    ips = set()
    for d in SITE_DOMAINS:
        try:
            ips |= resolve(d)
        except Exception as e:
            log(f"could not resolve {d}: {e}")
    if not ips:
        raise ValueError("no site addresses resolved")
    for d in SHARED_DOMAINS:
        ips -= resolve(d)   # fail the refresh rather than risk blocking a shared IP
    ips.discard("0.0.0.0")
    ips.discard("::")
    return sorted(i for i in ips if ":" not in i), sorted(i for i in ips if ":" in i)


def cached(fetch, path, what):
    try:
        v4, v6 = fetch()
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump({"v4": v4, "v6": v6, "at": time.time()}, f)
        os.replace(tmp, path)
        return v4, v6
    except Exception as e:
        log(f"{what} fetch failed ({e}); using cache")
    try:
        with open(path) as f:
            c = json.load(f)
        return c["v4"], c["v6"]
    except (OSError, ValueError, KeyError):
        return None


def apply_nft(v4, v6):
    def elems(name, kind, addrs):
        body = f"    set {name} {{ type {kind}; flags interval; auto-merge;"
        if addrs:
            body += " elements = { " + ", ".join(addrs) + " };"
        return body + " }\n"
    rules = "ip daddr @relays4 drop; ip6 daddr @relays6 drop;"
    ruleset = (
        "table inet tor_guard {}\n"
        "delete table inet tor_guard\n"
        "table inet tor_guard {\n"
        + elems("relays4", "ipv4_addr", v4)
        + elems("relays6", "ipv6_addr", v6)
        + f"    chain block_out {{ type filter hook output priority -10; policy accept; {rules} }}\n"
        + f"    chain block_forward {{ type filter hook forward priority -10; policy accept; {rules} }}\n"
        "}\n"
    )
    r = subprocess.run(["nft", "-f", "-"], input=ruleset, capture_output=True, text=True)
    if r.returncode != 0:
        log(f"nft failed: {r.stderr.strip()[:500]}")
    else:
        log(f"nftables: blocking {len(v4)} IPv4 and {len(v6)} IPv6 Tor relay and site addresses")


def load_cache(path):
    try:
        with open(path) as f:
            c = json.load(f)
        return c["v4"], c["v6"]
    except (OSError, ValueError, KeyError):
        return None


def relay_loop():
    # Block straight away from the last known lists (seeded at install, so
    # this works offline too); the fresh download below then replaces them.
    relays, sites = load_cache(RELAY_CACHE), load_cache(SITE_CACHE)
    if relays or sites:
        apply_nft(sorted(set((relays or ([], []))[0]) | set((sites or ([], []))[0])),
                  sorted(set((relays or ([], []))[1]) | set((sites or ([], []))[1])))
    while True:
        relays = cached(fetch_relays, RELAY_CACHE, "relay list")
        sites = cached(resolve_sites, SITE_CACHE, "tor site address")
        if relays or sites:
            v4 = sorted(set((relays or ([], []))[0]) | set((sites or ([], []))[0]))
            v6 = sorted(set((relays or ([], []))[1]) | set((sites or ([], []))[1]))
            apply_nft(v4, v6)
            if sites:
                log(f"tor download sites blocked by IP: {len(sites[0])} IPv4, {len(sites[1])} IPv6")
        time.sleep(RELAY_REFRESH_SECONDS if relays and sites else 300)


def main():
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    log("tor-guard starting")
    threading.Thread(target=relay_loop, daemon=True).start()
    threading.Thread(target=sweep_loop, daemon=True).start()
    watch_processes()


if __name__ == "__main__":
    main()
