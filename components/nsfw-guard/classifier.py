"""Offline explicit-video classifier.

Two stages: a quick screen of a few frames with the small NudeNet 320n model,
then, only if anything looks suspicious, a careful pass with the 640m model.
The block decision is made on the careful pass alone, and only when several
separate frames clearly show explicit nudity, so one ambiguous frame never
blocks a file.
"""

import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

import cv2
import numpy as np
from nudenet import NudeDetector

HERE = os.path.dirname(os.path.abspath(__file__))
MODEL = os.path.join(HERE, "models", "640m.onnx")

# A frame counts as explicit if it has any of these above the threshold.
EXPLICIT = {
    "FEMALE_GENITALIA_EXPOSED": 0.50,
    "MALE_GENITALIA_EXPOSED": 0.50,
    "ANUS_EXPOSED": 0.50,
    "FEMALE_BREAST_EXPOSED": 0.60,
}

SCREEN_FRAMES = 12
# Any explicit label at or above this in the quick screen triggers the careful pass.
SCREEN_THRESHOLD = 0.25
MAX_FRAMES = 24
# Flag only when at least this many frames AND this share of frames are explicit.
MIN_EXPLICIT_FRAMES = 3
MIN_EXPLICIT_RATIO = 0.20

_detectors = {}


def _get_detector(accurate):
    if accurate not in _detectors:
        _detectors[accurate] = (
            NudeDetector(model_path=MODEL, inference_resolution=640)
            if accurate else NudeDetector()
        )
    return _detectors[accurate]


def _duration(path):
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0",
         "-show_entries", "format=duration:stream=codec_type",
         "-of", "json", path],
        capture_output=True, text=True, timeout=30,
    )
    info = json.loads(out.stdout or "{}")
    if not info.get("streams"):
        return None  # no video stream
    return float(info.get("format", {}).get("duration") or 0)


def _grab(path, t):
    # Keyframes only is fast, but finds nothing when no keyframe follows t (a
    # short clip, or one encoded with a single keyframe to dodge this); then
    # every frame up to t is decoded.
    for skip in (["-skip_frame", "nokey"], []):
        out = subprocess.run(
            ["ffmpeg", "-v", "error", *skip, "-ss", f"{t:.2f}", "-i", path,
             "-frames:v", "1", "-vf", "scale=640:-2",
             "-f", "image2pipe", "-vcodec", "png", "-"],
            capture_output=True, timeout=30,
        )
        if out.stdout:
            break
    else:
        return None
    return cv2.imdecode(np.frombuffer(out.stdout, np.uint8), cv2.IMREAD_COLOR)


def _frames(path, duration, n):
    start, end = duration * 0.03, duration * 0.97
    times = [start + (end - start) * i / (n - 1) for i in range(n)] if duration > 0 else [0]
    with ThreadPoolExecutor(4) as pool:
        return [f for f in pool.map(lambda t: _grab(path, t), times) if f is not None]


def _scan(frames, accurate, thresholds):
    """Return (frames with an explicit hit, highest score per explicit label)."""
    detector = _get_detector(accurate)
    hits, top = 0, {}
    for frame in frames:
        hit = False
        for det in detector.detect(frame):
            label, score = det["class"], det["score"]
            if label in EXPLICIT:
                top[label] = max(top.get(label, 0), score)
                hit |= score >= thresholds[label]
        hits += hit
    return hits, {k: round(v, 2) for k, v in sorted(top.items())}


def classify(path):
    """Return a dict with 'nsfw' (bool) and the evidence behind the decision."""
    duration = _duration(path)
    if duration is None:
        return {"nsfw": False, "stage": "probe", "reason": "no video stream"}

    screen = {k: SCREEN_THRESHOLD for k in EXPLICIT}
    frames = _frames(path, duration, int(max(4, min(SCREEN_FRAMES, duration / 2))))
    if not frames:
        # A video this ffmpeg can't decode (a missing codec, or a broken file)
        # is not clean, only unchecked: no verdict, and the self-check says so.
        return {"nsfw": False, "error": True, "stage": "decode",
                "reason": "no frame could be decoded"}
    hits, top = _scan(frames, accurate=False, thresholds=screen)
    if hits == 0:
        return {"nsfw": False, "stage": "screen", "frames": len(frames),
                "explicit": 0, "top_scores": top}

    frames = _frames(path, duration, int(max(4, min(MAX_FRAMES, duration / 2))))
    hits, top = _scan(frames, accurate=True, thresholds=EXPLICIT)
    ratio = hits / len(frames) if frames else 0
    return {
        "nsfw": hits >= MIN_EXPLICIT_FRAMES and ratio >= MIN_EXPLICIT_RATIO,
        "stage": "careful",
        "frames": len(frames),
        "explicit": hits,
        "ratio": round(ratio, 2),
        "top_scores": top,
    }


# Deletion is permanent, so it uses its own stricter test on top of classify().
CONFIRM_FRAMES = 48
CONFIRM_MIN_SECONDS = 60       # shorter clips are blocked from playing, never deleted
CONFIRM_STRONG = 0.60          # genitals / anus
CONFIRM_BREAST = 0.70          # and must outscore MALE_BREAST_EXPOSED in the same frame
CONFIRM_MIN_RATIO = 0.30
STRONG = ("FEMALE_GENITALIA_EXPOSED", "MALE_GENITALIA_EXPOSED", "ANUS_EXPOSED")


def confirm(path):
    """Strict check used before deleting. Returns (confirmed, evidence)."""
    duration = _duration(path)
    if not duration or duration < CONFIRM_MIN_SECONDS:
        return False, {"reason": "too short to confirm"}
    frames = _frames(path, duration, CONFIRM_FRAMES)
    if len(frames) < CONFIRM_FRAMES * 0.9:
        return False, {"reason": f"only {len(frames)} frames readable"}
    detector = _get_detector(True)
    confirmed = strong_frames = 0
    for frame in frames:
        best = {}
        for det in detector.detect(frame):
            best[det["class"]] = max(best.get(det["class"], 0), det["score"])
        strong = any(best.get(k, 0) >= CONFIRM_STRONG for k in STRONG)
        breast = (best.get("FEMALE_BREAST_EXPOSED", 0) >= CONFIRM_BREAST
                  and best.get("FEMALE_BREAST_EXPOSED", 0) > best.get("MALE_BREAST_EXPOSED", 0))
        confirmed += strong or breast
        strong_frames += strong
    ratio = confirmed / len(frames)
    return ratio >= CONFIRM_MIN_RATIO, {
        "frames": len(frames), "confirmed": confirmed,
        "strong": strong_frames, "ratio": round(ratio, 2),
    }


if __name__ == "__main__":
    for p in sys.argv[1:]:
        r = classify(p)
        verdict = "BLOCK" if r["nsfw"] else "ok"
        if "reason" in r:
            print(f"{verdict:5}  {r['reason']}  {p}")
        else:
            print(f"{verdict:5}  [{r['stage']}] {r['explicit']}/{r['frames']} explicit frames  "
                  f"{r['top_scores']}  {p}")
