#!/usr/bin/env python3
"""Unpack Wallpaper Engine .mpkg packages and normalize videos for macOS AVFoundation."""

import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

DEFAULT_OUTPUT_DIR = Path.home() / "Movies/LiveWallpapers"
VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".webm", ".mkv"}
MP4_COMPATIBLE_AUDIO = {"aac", "mp3", "alac", "ac3", "eac3"}
FFMPEG_BIN = shutil.which("ffmpeg") or "/opt/homebrew/bin/ffmpeg"
FFPROBE_BIN = shutil.which("ffprobe") or "/opt/homebrew/bin/ffprobe"

MAX_MAGIC_LEN = 64
MAX_ENTRY_COUNT = 100_000
MAX_NAME_LEN = 4096


def sanitize_filename(name: str) -> str:
    cleaned = re.sub(r'[\\/:*?"<>|\x00-\x1f]+', "_", name).strip()
    cleaned = re.sub(r"\s+", " ", cleaned).strip(". ")
    return cleaned[:80] if cleaned else "wallpaper"


def parse_fps(rate_str: str) -> float:
    if not rate_str or rate_str == "0/0":
        return 30.0
    if "/" in rate_str:
        num, den = rate_str.split("/", 1)
        try:
            d = float(den)
            return round(float(num) / d, 3) if d != 0 else 30.0
        except ValueError:
            return 30.0
    try:
        return round(float(rate_str), 3)
    except ValueError:
        return 30.0


def probe_video(path: Path) -> Dict[str, Any]:
    cmd = [
        FFPROBE_BIN,
        "-v",
        "error",
        "-show_entries",
        "stream=codec_type,codec_name,codec_tag_string,width,height,r_frame_rate:stream_side_data=rotation:format=duration",
        "-of",
        "json",
        str(path),
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, check=True)
    data = json.loads(res.stdout)
    streams = data.get("streams", [])
    v_stream = next((s for s in streams if s.get("codec_type") == "video"), None)
    if not v_stream:
        raise RuntimeError(f"No video stream found in {path}")
    a_stream = next((s for s in streams if s.get("codec_type") == "audio"), None)
    has_audio = a_stream is not None
    audio_codec = (a_stream.get("codec_name") or "").lower() if a_stream else ""
    dur_raw = data.get("format", {}).get("duration", "0")
    try:
        duration = round(float(dur_raw), 3)
    except (TypeError, ValueError):
        duration = 0.0
    width = int(v_stream.get("width") or 0)
    height = int(v_stream.get("height") or 0)

    rotation = 0
    for sd in v_stream.get("side_data_list", []) or []:
        if "rotation" in sd:
            try:
                rotation = int(round(float(sd["rotation"])))
            except (TypeError, ValueError):
                pass
    if abs(rotation) % 180 == 90:
        width, height = height, width

    return {
        "codec": v_stream.get("codec_name", ""),
        "codecTag": v_stream.get("codec_tag_string", ""),
        "width": width,
        "height": height,
        "fps": parse_fps(v_stream.get("r_frame_rate", "30/1")),
        "duration": duration,
        "hasAudio": has_audio,
        "audioCodec": audio_codec,
        "isPortrait": height > width,
    }


def _read_exact(f, n: int, context: str) -> bytes:
    data = f.read(n)
    if len(data) != n:
        raise EOFError(f"Unexpected EOF while reading {context} (expected {n} bytes, got {len(data)})")
    return data


def extract_mpkg_video(mpkg_path: Path, tmp_dir: Path) -> Tuple[str, Path]:
    file_size = mpkg_path.stat().st_size
    if file_size < 12:
        raise ValueError(f"File too small to be an mpkg container: {mpkg_path}")

    with open(mpkg_path, "rb") as f:
        magic_len = struct.unpack("<I", _read_exact(f, 4, "magic_len"))[0]
        if magic_len == 0 or magic_len > MAX_MAGIC_LEN:
            raise ValueError(f"Invalid magic length {magic_len} in {mpkg_path}")

        magic = _read_exact(f, magic_len, "magic")
        if not magic.startswith(b"PKG"):
            raise ValueError(f"Unsupported container magic {magic!r} in {mpkg_path}")

        entry_count = struct.unpack("<I", _read_exact(f, 4, "entry_count"))[0]
        if entry_count == 0 or entry_count > MAX_ENTRY_COUNT:
            raise ValueError(f"Invalid entry count {entry_count} in {mpkg_path}")

        entries: List[Tuple[str, int, int]] = []
        for idx in range(entry_count):
            name_len = struct.unpack("<I", _read_exact(f, 4, f"entry[{idx}].name_len"))[0]
            if name_len == 0 or name_len > MAX_NAME_LEN:
                raise ValueError(f"Invalid entry name length {name_len} in {mpkg_path}")
            name = _read_exact(f, name_len, f"entry[{idx}].name").decode("utf-8", "replace")
            offset, size = struct.unpack("<II", _read_exact(f, 8, f"entry[{idx}].bounds"))
            entries.append((name, offset, size))

        data_start = f.tell()
        for name, offset, size in entries:
            if data_start + offset + size > file_size:
                raise ValueError(
                    f"Entry {name!r} bounds ({data_start + offset + size}) exceed file size ({file_size}) in {mpkg_path}"
                )

        title = mpkg_path.stem
        preferred_file: Optional[str] = None
        for name, offset, size in entries:
            if Path(name).name.lower() == "project.json":
                f.seek(data_start + offset)
                try:
                    proj = json.loads(_read_exact(f, size, "project.json").decode("utf-8", "replace"))
                    if isinstance(proj.get("title"), str) and proj["title"].strip():
                        title = proj["title"].strip()
                    if isinstance(proj.get("file"), str) and proj["file"].strip():
                        preferred_file = proj["file"].strip()
                except Exception:
                    pass
                break

        video_entries = [
            (name, offset, size)
            for name, offset, size in entries
            if Path(name).suffix.lower() in VIDEO_EXTS
        ]
        if not video_entries:
            raise RuntimeError(f"No video asset inside {mpkg_path}")

        chosen: Optional[Tuple[str, int, int]] = None
        if preferred_file:
            pref_norm = preferred_file.replace("\\", "/").lower()
            pref_base = Path(pref_norm).name
            for entry in video_entries:
                entry_norm = entry[0].replace("\\", "/").lower()
                if entry_norm == pref_norm or Path(entry_norm).name == pref_base:
                    chosen = entry
                    break
        if chosen is None:
            chosen = max(video_entries, key=lambda item: item[2])

        v_name, v_off, v_size = chosen
        tmp_video = tmp_dir / f"extracted{Path(v_name).suffix.lower()}"
        f.seek(data_start + v_off)
        remaining = v_size
        with open(tmp_video, "wb") as out_f:
            while remaining > 0:
                chunk = f.read(min(4 * 1024 * 1024, remaining))
                if not chunk:
                    raise EOFError(f"Unexpected EOF extracting {v_name} from {mpkg_path}")
                out_f.write(chunk)
                remaining -= len(chunk)

    return title, tmp_video


def run_ffmpeg(args: List[str]) -> None:
    cmd = [FFMPEG_BIN, "-y", "-v", "error"] + args
    subprocess.run(cmd, check=True, capture_output=True, text=True)


def _mp4_audio_args(info: Dict[str, Any]) -> List[str]:
    if not info["hasAudio"]:
        return ["-an"]
    if info.get("audioCodec", "") in MP4_COMPATIBLE_AUDIO:
        return ["-c:a", "copy"]
    return ["-c:a", "aac", "-b:a", "192k"]


def normalize_video(src_video: Path, dst_video: Path, info: Dict[str, Any]) -> None:
    codec = info["codec"]
    tag = info["codecTag"]
    max_dim = max(info["width"], info["height"])
    audio_args = _mp4_audio_args(info)

    if codec == "hevc" and tag != "hvc1":
        run_ffmpeg(["-i", str(src_video), "-c:v", "copy", "-tag:v", "hvc1"] + audio_args + ["-movflags", "+faststart", str(dst_video)])
    elif codec == "h264" and max_dim > 4096:
        # Preserve full native resolution (e.g. 5152x2160) in HEVC; Apple Silicon HEVC decodes up to 8K.
        try:
            run_ffmpeg(
                ["-i", str(src_video), "-c:v", "hevc_videotoolbox", "-q:v", "78", "-tag:v", "hvc1"]
                + audio_args
                + ["-movflags", "+faststart", str(dst_video)]
            )
        except subprocess.CalledProcessError:
            run_ffmpeg(
                ["-i", str(src_video), "-c:v", "hevc_videotoolbox", "-b:v", "24M", "-tag:v", "hvc1"]
                + audio_args
                + ["-movflags", "+faststart", str(dst_video)]
            )
    elif codec in ("h264", "hevc"):
        tag_args = ["-tag:v", "hvc1"] if codec == "hevc" else []
        run_ffmpeg(["-i", str(src_video), "-c:v", "copy"] + tag_args + audio_args + ["-movflags", "+faststart", str(dst_video)])
    else:
        try:
            run_ffmpeg(
                ["-i", str(src_video), "-c:v", "hevc_videotoolbox", "-q:v", "78", "-tag:v", "hvc1"]
                + audio_args
                + ["-movflags", "+faststart", str(dst_video)]
            )
        except subprocess.CalledProcessError:
            run_ffmpeg(
                ["-i", str(src_video), "-c:v", "hevc_videotoolbox", "-b:v", "24M", "-tag:v", "hvc1"]
                + audio_args
                + ["-movflags", "+faststart", str(dst_video)]
            )


def make_output_filename(
    src_path: Path,
    title: str,
    existing_filenames: Dict[str, str],
    source_str: str,
    output_dir: Optional[Path] = None,
) -> str:
    # Reuse same filename if same source was already imported
    for fname, src in existing_filenames.items():
        if src == source_str:
            return fname

    stem = src_path.stem
    safe_title = sanitize_filename(title)
    if stem.isdigit():
        base = f"{int(stem):02d}_{safe_title}"
    else:
        base = safe_title

    def collides(name: str) -> bool:
        if name in existing_filenames:
            return True
        if output_dir is not None and (output_dir / name).exists():
            return True
        return False

    candidate = f"{base}.mp4"
    idx = 2
    while collides(candidate):
        candidate = f"{base}_{idx}.mp4"
        idx += 1
    return candidate


def collect_inputs(raw_inputs: List[str]) -> List[Path]:
    found: List[Path] = []
    for raw in raw_inputs:
        p = Path(raw).expanduser().resolve()
        if p.is_dir():
            items = [
                child
                for child in p.iterdir()
                if child.is_file() and (child.suffix.lower() == ".mpkg" or child.suffix.lower() in VIDEO_EXTS)
            ]
            items.sort(key=lambda c: (0, int(c.stem)) if c.stem.isdigit() else (1, c.name.lower()))
            found.extend(items)
        elif p.is_file():
            if p.suffix.lower() == ".mpkg" or p.suffix.lower() in VIDEO_EXTS:
                found.append(p)
    return found


def load_manifest(manifest_path: Path) -> List[Dict[str, Any]]:
    if not manifest_path.exists():
        return []
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
        if isinstance(data, dict) and isinstance(data.get("items"), list):
            return data["items"]
        if isinstance(data, list):
            return data
    except Exception:
        pass
    return []


def main() -> int:
    parser = argparse.ArgumentParser(description="Unpack .mpkg files into macOS-compatible MP4 wallpapers.")
    parser.add_argument("inputs", nargs="+", help="Input .mpkg/video files or directories")
    parser.add_argument("--output", "-o", default=str(DEFAULT_OUTPUT_DIR), help="Output wallpaper directory")
    args = parser.parse_args()

    output_dir = Path(args.output).expanduser().resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    manifest_path = output_dir / "manifest.json"

    input_files = collect_inputs(args.inputs)
    if not input_files:
        print("No supported .mpkg or video files found.", file=sys.stderr)
        return 1

    existing_items = load_manifest(manifest_path)
    items_by_filename: Dict[str, Dict[str, Any]] = {
        item["filename"]: item for item in existing_items if isinstance(item, dict) and "filename" in item
    }
    existing_sources: Dict[str, str] = {
        item["filename"]: item.get("source", "")
        for item in existing_items
        if isinstance(item, dict) and "filename" in item
    }

    processed = 0
    failed = 0
    for src_path in input_files:
        tmp_dir = Path(tempfile.mkdtemp(prefix=".unpack_", dir=str(output_dir)))
        try:
            source_str = str(src_path)
            if src_path.suffix.lower() == ".mpkg":
                title, extracted_video = extract_mpkg_video(src_path, tmp_dir)
            else:
                title = src_path.stem
                extracted_video = src_path

            src_info = probe_video(extracted_video)
            out_filename = make_output_filename(src_path, title, existing_sources, source_str, output_dir=output_dir)
            out_path = output_dir / out_filename
            tmp_out = tmp_dir / "normalized.mp4"

            normalize_video(extracted_video, tmp_out, src_info)
            os.replace(tmp_out, out_path)

            final_info = probe_video(out_path)
            item_id = hashlib.sha1(out_filename.encode("utf-8")).hexdigest()[:12]
            entry = {
                "id": item_id,
                "filename": out_filename,
                "title": title,
                "width": final_info["width"],
                "height": final_info["height"],
                "fps": final_info["fps"],
                "duration": final_info["duration"],
                "codec": final_info["codec"],
                "codecTag": final_info["codecTag"],
                "hasAudio": final_info["hasAudio"],
                "isPortrait": final_info["isPortrait"],
                "source": source_str,
            }
            items_by_filename[out_filename] = entry
            existing_sources[out_filename] = source_str
            processed += 1
            print(
                f"[OK] {src_path.name} -> {out_filename} "
                f"({final_info['codec']}/{final_info['codecTag']} {final_info['width']}x{final_info['height']} "
                f"@{final_info['fps']}fps)"
            )
        except Exception as exc:
            failed += 1
            print(f"[FAIL] {src_path.name}: {exc}", file=sys.stderr)
        finally:
            shutil.rmtree(tmp_dir, ignore_errors=True)

    if processed > 0:
        sorted_items = sorted(items_by_filename.values(), key=lambda x: x.get("filename", ""))
        manifest_payload = {"version": 1, "items": sorted_items}
        manifest_path.write_text(json.dumps(manifest_payload, ensure_ascii=False, indent=2), encoding="utf-8")
        print(f"Processed {processed} file(s), failed {failed}. Manifest saved to {manifest_path}")

    if processed == 0:
        return 1
    if failed > 0:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main())
