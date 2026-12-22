"""nsfw-guard: keeps explicit videos off this machine.

Runs as root, fully offline. Three ways a video gets checked:

  1. On arrival: fanotify watches every local filesystem, including USB
     drives as they are plugged in; new videos anywhere are checked a few
     seconds after they finish writing (downloads, copies, extracted
     archives, files moved into the Trash).
  2. On startup: every existing video on the machine is checked once, and
     each newly mounted drive is scanned when it appears.
  3. On play: a media player (anything using libavcodec, libvlc, libmpv or
     GStreamer, or a known player name) that opens an unchecked video is
     paused (SIGSTOP) until the file is checked.

A video flagged by classifier.classify() is blocked: any player with it open
is killed and a desktop notification is shown. It then gets the stricter
classifier.confirm() test:

  - confirmed -> permanently deleted
  - otherwise -> left in place, but killed whenever played

Every decision is logged with its evidence (journalctl -u nsfw-guard).
Verdicts are cached by file identity, so each file is only checked once.
"""

import ctypes
import json
import os
import queue
import signal
import stat
import struct
import subprocess
import sys
import threading
import time
import traceback

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import classifier  # noqa: E402

STATE_DIR = os.environ.get("NSFW_GUARD_STATE", "/var/lib/nsfw-guard")
CACHE_FILE = os.path.join(STATE_DIR, "verdicts.json")
DRY_RUN = os.environ.get("NSFW_GUARD_DRY_RUN") == "1"
POLL_SECONDS = 0.3
SETTLE_SECONDS = 5          # wait this long after the last write before checking
MOUNT_CHECK_SECONDS = 10    # how often to look for newly mounted drives

PLAYERS = {
    "vlc", "mpv", "dragon", "dragonplayer", "ffplay", "celluloid", "totem",
    "haruna", "smplayer", "mplayer", "kaffeine", "parole", "clapper",
    "showtime", "gst-play-1.0", "qmplay2", "kmplayer", "xine", "mpc-qt",
}
MEDIA_LIBS = (b"avcodec", b"libvlc", b"libmpv", b"libgstreamer")
# No ".ts": that is also TypeScript. MPEG-TS is detected by content instead.
VIDEO_EXTS = {
    ".mp4", ".m4v", ".mkv", ".webm", ".avi", ".mov", ".wmv", ".flv", ".mpg",
    ".mpeg", ".m2ts", ".mts", ".3gp", ".ogv", ".vob", ".f4v", ".asf",
}
# Virtual filesystems and the guard's own files are never scanned, except
# removable drives, which mount under /run/media.
SYSTEM_SKIP = ("/proc/", "/sys/", "/dev/", "/run/", "/opt/nsfw-guard/", STATE_DIR + "/")
SYSTEM_ALLOW = ("/run/media/",)
# Dependency trees: huge, and never user media.
SCAN_SKIP_PARTS = ("/node_modules/", "/.git/")
# Browsers keep media chunks open in their caches; pausing a browser for them
# would freeze it, so the playback check ignores these. Scanning still covers them.
PLAYER_SKIP_PARTS = ("/.cache/", "/.mozilla/", "/.config/", "/.tarball-installations/")
LOCAL_FS = {
    "ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs", "vfat", "exfat",
    "ntfs", "ntfs3", "fuseblk", "tmpfs",
}
MIN_SIZE = 256 * 1024
# HEIC/AVIF photos share the MP4 container; they are images, not videos.
STILL_BRANDS = (b"heic", b"heix", b"heim", b"heis", b"mif1", b"msf1", b"avif")

lock = threading.Lock()
cache = {}               # file key -> verdict dict
waiting = {}             # file key -> set of paused pids
play_queue = queue.Queue()        # (key, path) opened by a player: urgent
background_queue = queue.Queue()  # (key, path) from arrival / startup scan
queued = set()           # file keys in either queue
magic_seen = {}          # (dev, ino, mtime) -> bool


def log(msg):
    print(msg, flush=True)


# ---------- cache ----------

def load_cache():
    global cache
    try:
        with open(CACHE_FILE) as f:
            cache = json.load(f)
    except (FileNotFoundError, json.JSONDecodeError):
        cache = {}
    # "No video stream" and failed checks are not real verdicts: a file renamed
    # before it was read used to land here as clean. Re-check them; it's cheap.
    stale = [k for k, v in cache.items() if v.get("stage") == "probe" or v.get("error")]
    for k in stale:
        del cache[k]
    if stale:
        log(f"re-checking {len(stale)} files with no real verdict")


def save_cache():
    """Caller holds the lock."""
    tmp = CACHE_FILE + ".tmp"
    with open(tmp, "w") as f:
        json.dump(cache, f)
    os.replace(tmp, CACHE_FILE)


def file_key(st):
    return f"{st.st_dev}:{st.st_ino}:{st.st_size}:{st.st_mtime_ns}"


# ---------- what counts as a video ----------

def skipped(path, player=False):
    if path.startswith(SYSTEM_SKIP) and not path.startswith(SYSTEM_ALLOW):
        return True
    if any(p in path for p in SCAN_SKIP_PARTS):
        return True
    return player and any(p in path for p in PLAYER_SKIP_PARTS)


def looks_like_video(path, st):
    if os.path.splitext(path)[1].lower() in VIDEO_EXTS:
        return True
    ident = (st.st_dev, st.st_ino, st.st_mtime_ns)
    if ident not in magic_seen:
        try:
            with open(path, "rb") as f:
                h = f.read(189)
        except OSError:
            h = b""
        magic_seen[ident] = (
            (h[4:8] == b"ftyp" and h[8:12] not in STILL_BRANDS)  # mp4 / mov
            or h[:4] == b"\x1a\x45\xdf\xa3"                    # mkv / webm
            or (h[:4] == b"RIFF" and h[8:12] == b"AVI ")       # avi
            or h[:3] == b"FLV"
            or h[:16] == bytes.fromhex("3026b2758e66cf11a6d900aa0062ce6c")  # asf/wmv
            or h[:4] in (b"\x00\x00\x01\xba", b"\x00\x00\x01\xb3")       # mpeg-ps
            or (len(h) == 189 and h[0] == 0x47 and h[188] == 0x47)       # mpeg-ts
        )
    return magic_seen[ident]


def candidate(path, player=False):
    """Return the file's stat if it is a video worth checking, else None."""
    if not path.startswith("/") or path.endswith(" (deleted)") or skipped(path, player):
        return None
    try:
        st = os.stat(path)
    except OSError:
        return None
    if stat.S_ISREG(st.st_mode) and st.st_size >= MIN_SIZE and looks_like_video(path, st):
        return st
    return None


# ---------- actions ----------

def notify(uid, title, body):
    bus = f"/run/user/{uid}/bus"
    if not os.path.exists(bus):
        return
    try:
        user = subprocess.run(["id", "-nu", str(uid)], capture_output=True, text=True).stdout.strip()
        subprocess.run(
            ["runuser", "-u", user, "--", "env", f"DBUS_SESSION_BUS_ADDRESS=unix:path={bus}",
             "gdbus", "call", "--session", "--dest", "org.freedesktop.Notifications",
             "--object-path", "/org/freedesktop/Notifications",
             "--method", "org.freedesktop.Notifications.Notify",
             "nsfw-guard", "0", "dialog-warning", title, body, "[]", "{}", "8000"],
            capture_output=True, timeout=10,
        )
    except Exception:
        pass


def notify_owner(path, title, body):
    try:
        uid = os.stat(os.path.dirname(path)).st_uid
    except OSError:
        return
    threading.Thread(target=notify, args=(uid, title, body), daemon=True).start()


def owner_of(pid):
    try:
        return os.stat(f"/proc/{pid}").st_uid
    except OSError:
        return None


def parent_of(pid):
    try:
        with open(f"/proc/{pid}/stat") as f:
            return int(f.read().rsplit(")", 1)[1].split()[1])
    except (OSError, IndexError, ValueError):
        return None


def resume_or_kill(pid, nsfw):
    try:
        os.kill(pid, signal.SIGKILL if nsfw else signal.SIGCONT)
    except ProcessLookupError:
        pass


def is_confirmed(verdict):
    c = verdict.get("confirm", {})
    return verdict.get("confirmed") or (
        c.get("ratio", 0) >= classifier.CONFIRM_MIN_RATIO
        and c.get("frames", 0) >= classifier.CONFIRM_FRAMES * 0.9)


def current_path(fd, path):
    """Where the open file lives now, even if it was renamed or moved."""
    try:
        return os.readlink(f"/proc/self/fd/{fd}")
    except OSError:
        return path


def delete(path, verdict):
    """Caller holds the lock or owns the verdict."""
    if DRY_RUN:
        verdict["action"] = "would delete"
    elif path.endswith(" (deleted)"):
        verdict["action"] = "deleted"  # someone else removed it
    else:
        try:
            os.remove(path)
            verdict["action"] = "deleted"
        except OSError as e:
            verdict["action"] = f"delete failed ({e}), blocked"
    verdict["path"] = path
    log(f"{verdict['action'].upper()}: {path} {verdict}")
    if verdict["action"] == "deleted":
        notify_owner(path, "Explicit video removed", os.path.basename(path))


def delete_known(key, path):
    """A file already confirmed explicit turned up again (renamed, or a
    deletion that failed earlier): delete it now. Caller holds the lock."""
    verdict = cache[key]
    if verdict.get("nsfw") and is_confirmed(verdict) and os.path.exists(path):
        delete(path, verdict)
        save_cache()


def dispose(fd, path, verdict):
    """Run the strict test on a flagged file and delete it if confirmed."""
    try:
        confirmed, evidence = classifier.confirm(f"/proc/{os.getpid()}/fd/{fd}")
    except Exception:
        confirmed, evidence = False, {"reason": "confirm failed"}
    verdict["confirm"] = evidence
    verdict["confirmed"] = confirmed
    if confirmed:
        delete(current_path(fd, path), verdict)
    else:
        verdict["action"] = "blocked"
        log(f"BLOCKED: {current_path(fd, path)} {verdict}")
        if not DRY_RUN:
            notify_owner(path, "Explicit video blocked", os.path.basename(path))


def check(key, path):
    """Classify one file, release or kill any paused players, then dispose."""
    with lock:
        if key in cache:  # already checked via the other queue
            queued.discard(key)
            for pid in waiting.pop(key, set()):
                resume_or_kill(pid, cache[key].get("nsfw"))
            delete_known(key, path)
            return
    # Hold the file open so a rename or move can't dodge the check: ffmpeg
    # reads it through our fd, and deletion follows it to wherever it went.
    try:
        fd = os.open(path, os.O_RDONLY)
    except OSError:
        with lock:  # gone before we got to it; check again if it reappears
            queued.discard(key)
            for pid in waiting.pop(key, set()):
                resume_or_kill(pid, False)
        return
    try:
        try:
            verdict = classifier.classify(f"/proc/{os.getpid()}/fd/{fd}")
        except Exception:
            log(f"check failed for {path}, allowing:\n{traceback.format_exc()}")
            verdict = {"nsfw": False, "error": True}
        verdict["path"] = current_path(fd, path)
        verdict["checked"] = int(time.time())
        nsfw = verdict.get("nsfw")
        with lock:
            cache[key] = verdict
            save_cache()
            queued.discard(key)
            for pid in waiting.pop(key, set()):
                resume_or_kill(pid, nsfw)
                if nsfw:
                    log(f"killed player pid={pid}")
        if nsfw:
            dispose(fd, path, verdict)
            with lock:
                save_cache()
        elif verdict.get("error"):
            log(f"unchecked (checked again on restart): {verdict['path']} {verdict}")
        else:
            log(f"clean: {verdict['path']} {verdict}")
    finally:
        os.close(fd)


def enqueue(key, path, urgent):
    """Caller holds the lock."""
    if key in cache:
        delete_known(key, path)
        return
    if key in queued:
        return
    queued.add(key)
    (play_queue if urgent else background_queue).put((key, path))


def worker(q, nice):
    if nice:
        os.setpriority(os.PRIO_PROCESS, threading.get_native_id(), 19)
    while True:
        key, path = q.get()
        check(key, path)


# ---------- 1. arrival: fanotify ----------

FAN_CLOEXEC, FAN_CLASS_NOTIF = 0x1, 0x0
FAN_CLOSE_WRITE = 0x8
FAN_MARK_ADD, FAN_MARK_FILESYSTEM = 0x1, 0x100
O_LARGEFILE = 0o100000
AT_FDCWD = -100
EVENT = struct.Struct("IBBHQii")


def watch_arrivals():
    libc = ctypes.CDLL("libc.so.6", use_errno=True)
    fan = libc.fanotify_init(FAN_CLOEXEC | FAN_CLASS_NOTIF, os.O_RDONLY | O_LARGEFILE)
    if fan < 0:
        log(f"fanotify_init failed: {os.strerror(ctypes.get_errno())}; arrival watch off")
        return
    marked = set()

    def mark_new_mounts(first):
        for target in local_mounts():
            if target in marked:
                continue
            if libc.fanotify_mark(fan, FAN_MARK_ADD | FAN_MARK_FILESYSTEM,
                                  ctypes.c_uint64(FAN_CLOSE_WRITE), AT_FDCWD, target.encode()) < 0:
                log(f"cannot watch {target}: {os.strerror(ctypes.get_errno())}")
            else:
                log(f"watching new files on {target}")
            marked.add(target)
            if not first:  # a drive plugged in after startup
                threading.Thread(target=scan_existing, args=(target,), daemon=True).start()

    def watch_mounts():
        while True:
            time.sleep(MOUNT_CHECK_SECONDS)
            current = set(local_mounts())
            marked.intersection_update(current)  # forget unplugged drives
            mark_new_mounts(first=False)

    mark_new_mounts(first=True)
    threading.Thread(target=watch_mounts, daemon=True).start()
    pending = {}  # path -> time of last write
    pending_lock = threading.Lock()

    def settle():
        while True:
            time.sleep(1)
            now = time.time()
            with pending_lock:
                ready = [p for p, t in pending.items() if now - t >= SETTLE_SECONDS]
                for p in ready:
                    del pending[p]
            for p in ready:
                st = candidate(p)
                if st:
                    with lock:
                        enqueue(file_key(st), p, urgent=False)

    threading.Thread(target=settle, daemon=True).start()
    while True:
        buf = os.read(fan, 64 * 1024)
        for off in range(0, len(buf), EVENT.size):
            _, _, _, _, _, fd, pid = EVENT.unpack_from(buf, off)
            if fd < 0:
                continue
            try:
                path = os.readlink(f"/proc/self/fd/{fd}")
            except OSError:
                path = ""
            finally:
                os.close(fd)
            if path.startswith("/") and not skipped(path):
                with pending_lock:
                    pending[path] = time.time()


# ---------- 2. startup scan ----------

def local_mounts():
    with open("/proc/mounts") as f:
        for line in f:
            _, target, fstype = line.split()[:3]
            target = target.replace("\\040", " ")
            if fstype in LOCAL_FS and not skipped(target.rstrip("/") + "/"):
                yield target


def scan_existing(top="/"):
    os.setpriority(os.PRIO_PROCESS, threading.get_native_id(), 19)
    for root, dirs, files in os.walk(top):
        dirs[:] = [d for d in dirs if not skipped(os.path.join(root, d) + "/")]
        for name in files:
            path = os.path.join(root, name)
            st = candidate(path)
            if st:
                with lock:
                    enqueue(file_key(st), path, urgent=False)
    log(f"scan of {top} queued")


# ---------- 3. playback ----------

def is_player(pid):
    try:
        with open(f"/proc/{pid}/comm") as f:
            if f.read().strip() in PLAYERS:
                return True
        with open(f"/proc/{pid}/maps", "rb") as f:
            maps = f.read()
        return any(lib in maps for lib in MEDIA_LIBS)
    except OSError:
        return False


def open_videos(pid):
    fd_dir = f"/proc/{pid}/fd"
    try:
        fds = os.listdir(fd_dir)
    except OSError:
        return
    seen = set()
    for fd in fds:
        try:
            path = os.readlink(f"{fd_dir}/{fd}")
        except OSError:
            continue
        if path in seen:
            continue
        seen.add(path)
        st = candidate(path, player=True)
        if st:
            yield path, st


def watch_players():
    handled = set()  # (pid, key) pairs already resumed/killed
    me = os.getpid()
    while True:
        alive = set()
        for entry in os.listdir("/proc"):
            if not entry.isdigit():
                continue
            pid = int(entry)
            # Skip root processes, ourselves, and our own ffmpeg children.
            if pid == me or not owner_of(pid) or parent_of(pid) == me:
                continue
            videos = list(open_videos(pid))
            if not videos or not is_player(pid):
                continue
            for path, st in videos:
                key = file_key(st)
                alive.add((pid, key))
                if (pid, key) in handled:
                    continue
                with lock:
                    if key in cache:
                        nsfw = cache[key].get("nsfw")
                        resume_or_kill(pid, nsfw)
                        if nsfw:
                            log(f"killed player pid={pid} for known file {path}")
                            delete_known(key, path)
                        handled.add((pid, key))
                    elif pid not in waiting.get(key, set()):
                        try:
                            os.kill(pid, signal.SIGSTOP)
                        except ProcessLookupError:
                            continue
                        waiting.setdefault(key, set()).add(pid)
                        if key in queued:
                            # Already waiting in the background queue; jump it.
                            play_queue.put((key, path))
                        else:
                            enqueue(key, path, urgent=True)
                        log(f"paused pid={pid} to check {path}")
        handled &= alive
        time.sleep(POLL_SECONDS)


def resume_all_waiting(*_):
    with lock:
        for pids in waiting.values():
            for pid in pids:
                resume_or_kill(pid, False)
    # os._exit: a normal exit aborts while onnxruntime threads are running.
    os._exit(0)


def main():
    os.makedirs(STATE_DIR, mode=0o700, exist_ok=True)
    load_cache()
    signal.signal(signal.SIGTERM, resume_all_waiting)
    classifier._get_detector(False)
    classifier._get_detector(True)
    threading.Thread(target=worker, args=(play_queue, False), daemon=True).start()
    threading.Thread(target=worker, args=(background_queue, True), daemon=True).start()
    threading.Thread(target=watch_arrivals, daemon=True).start()
    threading.Thread(target=scan_existing, daemon=True).start()
    log(f"nsfw-guard running{' (DRY RUN)' if DRY_RUN else ''}, {len(cache)} cached verdicts")
    try:
        watch_players()
    finally:
        resume_all_waiting()


if __name__ == "__main__":
    main()
