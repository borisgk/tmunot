#!/usr/bin/env python3
"""
Background AV1 10-bit video transcoder for the secondary Oracle mirror (jlm.rus9n.com).

Scans synced zembed snapshots in LOCAL_DATA_DIR/db/*.snap.json for videos whose
codec_name != "av1" or extension != "mp4", transcodes each one at native resolution
to 10-bit AV1 MP4 (libsvtav1 preset 8, crf 36, mbr=3500), and uploads the replacement
back to the primary server (padre.rus9n.com) via PUT /api/internal/videos/<uuid>/replace.

Configuration via /etc/tmunot/transcoder.env or environment variables:
  PADRE_URL           (default: https://padre.rus9n.com)
  TRANSCODE_TOKEN     (required: matches transcode_token in padre's config.json)
  LOCAL_DATA_DIR      (default: /var/lib/tmunot)
  LOCAL_ORIGINALS_DIR (default: /data/tmunot-photos)
"""

import argparse
import fcntl
import glob
import json
import os
import subprocess
import sys
import time
import urllib.parse

VIDEO_EXTS = {"mp4", "mov", "m4v", "webm", "avi"}
ENV_FILE = "/etc/tmunot/transcoder.env"
LOCK_FILE = "/tmp/tmunot-video-transcoder.lock"


def load_env_file(path: str) -> None:
    if not os.path.isfile(path):
        return
    with open(path, "r", encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            k = k.strip()
            v = v.strip().strip('"').strip("'")
            os.environ.setdefault(k, v)


def resolve_local_original(originals_dir: str, username: str, photo: dict) -> str:
    sp = photo.get("storage_path")
    if sp:
        return os.path.join(originals_dir, sp)
    return os.path.join(
        originals_dir,
        username,
        photo.get("year", ""),
        photo.get("month", ""),
        f"{photo['uuid']}.{photo.get('extension', 'mp4')}",
    )


def detect_audio_codec(path: str) -> str:
    try:
        out = subprocess.check_output(
            [
                "ffprobe", "-v", "error",
                "-select_streams", "a:0",
                "-show_entries", "stream=codec_name",
                "-of", "default=nw=1:nk=1",
                path,
            ],
            text=True,
            timeout=30,
        )
        return out.strip().lower()
    except Exception:
        return ""


def probe_video_codec(path: str) -> str:
    try:
        out = subprocess.check_output(
            [
                "ffprobe", "-v", "error",
                "-select_streams", "v:0",
                "-show_entries", "stream=codec_name",
                "-of", "default=nw=1:nk=1",
                path,
            ],
            text=True,
            timeout=30,
        )
        return out.strip().lower()
    except Exception:
        return ""


def transcode_to_av1(src: str, dst: str, preset: str, crf: str, maxrate_kbps: str) -> None:
    audio_codec = detect_audio_codec(src)
    audio_args = ["-c:a", "copy"] if audio_codec == "aac" else ["-c:a", "aac", "-b:a", "128k"]

    cmd = [
        "ffmpeg", "-nostdin", "-y", "-v", "error",
        "-i", src,
        "-map", "0:v:0", "-map", "0:a:0?",
        "-map_metadata", "0",
        "-c:v", "libsvtav1",
        "-preset", preset,
        "-crf", crf,
        "-pix_fmt", "yuv420p10le",
        "-svtav1-params", f"mbr={maxrate_kbps}:tune=0",
        *audio_args,
        "-movflags", "+faststart+use_metadata_tags",
        dst,
    ]
    subprocess.run(cmd, check=True)


def upload_replacement(padre_url: str, token: str, username: str, uuid: str, mp4_path: str) -> dict:
    url = f"{padre_url.rstrip('/')}/api/internal/videos/{uuid}/replace?user={urllib.parse.quote(username)}"
    res = subprocess.run(
        [
            "curl", "-fsS",
            "-X", "PUT",
            "-H", f"Authorization: Bearer {token}",
            "-H", "Content-Type: video/mp4",
            "-H", "Expect:",
            "--upload-file", mp4_path,
            "--connect-timeout", "20",
            "--max-time", "600",
            url,
        ],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        raise RuntimeError(f"curl failed ({res.returncode}): {res.stderr.strip()}")
    return json.loads(res.stdout)


def main() -> int:
    load_env_file(ENV_FILE)

    parser = argparse.ArgumentParser(description="Transcode non-AV1 videos on jlm and replace originals on padre.")
    parser.add_argument("--limit", type=int, default=0, help="Stop after N transcoded videos (0 = all)")
    parser.add_argument("--uuid", type=str, default="", help="Only transcode a specific video UUID")
    parser.add_argument("--dry-run", action="store_true", help="List pending videos without transcoding")
    args = parser.parse_args()

    padre_url = os.environ.get("PADRE_URL", "https://padre.rus9n.com")
    token = os.environ.get("TRANSCODE_TOKEN", "").strip()
    data_dir = os.environ.get("LOCAL_DATA_DIR", "/var/lib/tmunot")
    originals_dir = os.environ.get("LOCAL_ORIGINALS_DIR", "/data/tmunot-photos")
    preset = os.environ.get("AV1_PRESET", "8")
    crf = os.environ.get("AV1_CRF", "36")
    maxrate = os.environ.get("AV1_MAXRATE_KBPS", "3500")

    if not args.dry_run and not token:
        print("[transcoder] ERROR: TRANSCODE_TOKEN is not configured.", file=sys.stderr)
        return 1

    lock_fd = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print("[transcoder] Another transcode run is already active; exiting.")
        return 0

    db_dir = os.path.join(data_dir, "db")
    tmp_dir = os.path.join(data_dir, "tmp")
    os.makedirs(tmp_dir, exist_ok=True)

    pending = []
    for snap_path in sorted(glob.glob(os.path.join(db_dir, "*.snap.json"))):
        base = os.path.basename(snap_path)
        if base == "users.snap.json":
            continue
        username = base[: -len(".snap.json")]
        with open(snap_path, "r", encoding="utf-8") as f:
            snap = json.load(f)

        vmeta_by_uuid = {v["uuid"]: v for v in snap.get("video_metadata", [])}
        for photo in snap.get("photos", []):
            ext = (photo.get("extension") or "").lower()
            if ext not in VIDEO_EXTS:
                continue
            uuid = photo["uuid"]
            if args.uuid and uuid != args.uuid:
                continue

            vmeta = vmeta_by_uuid.get(uuid, {})
            codec = (vmeta.get("codec_name") or "").lower()
            if codec == "av1" and ext == "mp4":
                continue

            src_path = resolve_local_original(originals_dir, username, photo)
            if not os.path.isfile(src_path):
                continue

            # Double-check actual codec on disk in case DB snapshot lagged behind an earlier upload
            if ext == "mp4" and probe_video_codec(src_path) == "av1":
                continue

            pending.append((username, uuid, ext, codec or "unknown", src_path))

    print(f"[transcoder] Found {len(pending)} non-AV1 video(s) ready to transcode.", flush=True)
    if args.dry_run:
        for username, uuid, ext, codec, src_path in pending[: (args.limit or len(pending))]:
            sz_mb = os.path.getsize(src_path) / 1048576
            print(f"  {username} {uuid} ({ext}/{codec}, {sz_mb:.2f} MiB) -> {os.path.basename(src_path)}")
        return 0

    completed = 0
    failed = 0
    consecutive_failures = 0
    for username, uuid, ext, codec, src_path in pending:
        if args.limit > 0 and completed >= args.limit:
            break

        src_size = os.path.getsize(src_path)
        tmp_out = os.path.join(tmp_dir, f"{uuid}_av1.mp4")
        print(
            f"[transcoder] Encoding {username}/{uuid} ({ext}/{codec}, {src_size/1048576:.2f} MiB) ...",
            flush=True,
        )
        t0 = time.time()
        try:
            transcode_to_av1(src_path, tmp_out, preset, crf, maxrate)
            dt = time.time() - t0
            out_size = os.path.getsize(tmp_out)
            pct = (1.0 - out_size / src_size) * 100.0 if src_size > 0 else 0.0
            print(
                f"[transcoder] Encoded {uuid}: {src_size/1048576:.2f} -> {out_size/1048576:.2f} MiB ({pct:+.1f}% saved) in {dt:.1f}s; uploading to {padre_url} ...",
                flush=True,
            )
            resp = upload_replacement(padre_url, token, username, uuid, tmp_out)
            print(f"[transcoder] Replaced on padre: {resp}", flush=True)
            completed += 1
            consecutive_failures = 0
        except Exception as e:
            print(f"[transcoder] ERROR processing {uuid}: {e}", file=sys.stderr, flush=True)
            failed += 1
            consecutive_failures += 1
            if consecutive_failures >= 3:
                print("[transcoder] Stopping after 3 consecutive failures.", file=sys.stderr, flush=True)
                break
        finally:
            if os.path.exists(tmp_out):
                try:
                    os.remove(tmp_out)
                except OSError:
                    pass

    print(f"[transcoder] Finished: {completed} replaced, {failed} failed.", flush=True)
    return 1 if failed > 0 and completed == 0 else 0


if __name__ == "__main__":
    sys.exit(main())
