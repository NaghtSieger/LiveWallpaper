#!/usr/bin/env python3
"""Automated unit and integration tests for unpack_mpkg.py."""

import json
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent.parent / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import unpack_mpkg  # noqa: E402


def build_synthetic_mpkg(dest: Path, entries: list[tuple[str, bytes]]) -> None:
    magic = b"PKGM0014"
    header = bytearray()
    header += struct.pack("<I", len(magic))
    header += magic
    header += struct.pack("<I", len(entries))

    data_blob = bytearray()
    for name, payload in entries:
        name_bytes = name.encode("utf-8")
        header += struct.pack("<I", len(name_bytes))
        header += name_bytes
        header += struct.pack("<II", len(data_blob), len(payload))
        data_blob += payload

    dest.write_bytes(bytes(header) + bytes(data_blob))


def generate_test_mp4(dest: Path, *, codec: str = "libx264", tag: str | None = None, size: str = "320x180") -> None:
    cmd = [
        unpack_mpkg.FFMPEG_BIN,
        "-y",
        "-v",
        "error",
        "-f",
        "lavfi",
        "-i",
        f"testsrc2=size={size}:rate=30:duration=0.4",
        "-c:v",
        codec,
        "-pix_fmt",
        "yuv420p",
    ]
    if tag:
        cmd += ["-tag:v", tag]
    cmd.append(str(dest))
    subprocess.run(cmd, check=True, capture_output=True, text=True)


class TestUnpackMpkgHelpers(unittest.TestCase):
    def test_sanitize_filename(self):
        self.assertEqual(unpack_mpkg.sanitize_filename('  a/b\\c:d*e?"f<g>h|i  '), "a_b_c_d_e_f_g_h_i")
        self.assertEqual(unpack_mpkg.sanitize_filename("..."), "wallpaper")
        self.assertEqual(len(unpack_mpkg.sanitize_filename("x" * 120)), 80)

    def test_parse_fps(self):
        self.assertEqual(unpack_mpkg.parse_fps("60/1"), 60.0)
        self.assertEqual(unpack_mpkg.parse_fps("30000/1001"), 29.97)
        self.assertEqual(unpack_mpkg.parse_fps("0/0"), 30.0)
        self.assertEqual(unpack_mpkg.parse_fps("bad"), 30.0)

    def test_make_output_filename_collisions_and_reuse(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp)
            existing = {"01_Demo.mp4": "/src/1.mpkg"}
            # Idempotent reuse
            self.assertEqual(
                unpack_mpkg.make_output_filename(Path("/src/1.mpkg"), "Demo", existing, "/src/1.mpkg", out_dir),
                "01_Demo.mp4",
            )
            # Manifest collision
            self.assertEqual(
                unpack_mpkg.make_output_filename(Path("/other/1.mpkg"), "Demo", existing, "/other/1.mpkg", out_dir),
                "01_Demo_2.mp4",
            )
            # Disk-only collision (e.g. unindexed manual file)
            (out_dir / "Custom.mp4").write_bytes(b"occupied")
            self.assertEqual(
                unpack_mpkg.make_output_filename(Path("/other/Custom.mp4"), "Custom", existing, "/other/Custom.mp4", out_dir),
                "Custom_2.mp4",
            )


class TestUnpackMpkgEndToEnd(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = Path(tempfile.mkdtemp(prefix="lw_py_test_"))
        self.src_dir = self.tmp_dir / "src"
        self.out_dir = self.tmp_dir / "out"
        self.src_dir.mkdir()
        self.out_dir.mkdir()

    def tearDown(self):
        shutil.rmtree(self.tmp_dir, ignore_errors=True)

    def test_valid_mpkg_prefers_project_json_file_and_writes_manifest(self):
        small_mp4 = self.tmp_dir / "small.mp4"
        main_mp4 = self.tmp_dir / "main.mp4"
        generate_test_mp4(small_mp4, size="160x90")
        generate_test_mp4(main_mp4, size="320x180")
        # Make small_mp4 artificially padded so it's larger on disk, verifying project.json "file" wins
        main_bytes = main_mp4.read_bytes()
        small_bytes = small_mp4.read_bytes() + (b"\x00" * (len(main_bytes) + 4096))

        proj = json.dumps({"title": "测试标题:基石", "file": "wallpaper.mp4"}).encode("utf-8")
        mpkg = self.src_dir / "1.mpkg"
        build_synthetic_mpkg(mpkg, [
            ("project.json", proj),
            ("preview.mp4", small_bytes),
            ("wallpaper.mp4", main_bytes),
        ])

        res = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "unpack_mpkg.py"), "--output", str(self.out_dir), str(mpkg)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        out_mp4 = self.out_dir / "01_测试标题_基石.mp4"
        self.assertTrue(out_mp4.exists())
        info = unpack_mpkg.probe_video(out_mp4)
        self.assertEqual((info["width"], info["height"]), (320, 180))

        manifest = json.loads((self.out_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(len(manifest["items"]), 1)
        self.assertEqual(manifest["items"][0]["title"], "测试标题:基石")

    def test_hevc_hev1_is_remuxed_to_hvc1(self):
        hev1_mp4 = self.tmp_dir / "hev1.mp4"
        generate_test_mp4(hev1_mp4, codec="libx265", tag="hev1", size="320x180")
        before = unpack_mpkg.probe_video(hev1_mp4)
        self.assertEqual(before["codec"], "hevc")
        self.assertEqual(before["codecTag"], "hev1")

        mpkg = self.src_dir / "3.mpkg"
        build_synthetic_mpkg(mpkg, [
            ("project.json", json.dumps({"title": "HEVC测试"}).encode("utf-8")),
            ("video.mp4", hev1_mp4.read_bytes()),
        ])
        res = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "unpack_mpkg.py"), "--output", str(self.out_dir), str(mpkg)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        after = unpack_mpkg.probe_video(self.out_dir / "03_HEVC测试.mp4")
        self.assertEqual(after["codec"], "hevc")
        self.assertEqual(after["codecTag"], "hvc1")

    def test_corrupt_header_and_batch_partial_success(self):
        # Bad magic
        bad_magic = self.src_dir / "bad_magic.mpkg"
        bad_magic.write_bytes(struct.pack("<I", 4) + b"NOPE" + struct.pack("<I", 1))
        with self.assertRaises(ValueError):
            unpack_mpkg.extract_mpkg_video(bad_magic, self.tmp_dir)

        # Out-of-bounds offset
        oob = self.src_dir / "oob.mpkg"
        oob_hdr = struct.pack("<I", 8) + b"PKGM0014" + struct.pack("<II", 1, 9) + b"video.mp4" + struct.pack("<II", 999999, 100)
        oob.write_bytes(oob_hdr + b"1234")
        with self.assertRaises(ValueError):
            unpack_mpkg.extract_mpkg_video(oob, self.tmp_dir)

        # Batch directory with 1 valid + 1 corrupt should continue and exit with code 2
        good_mp4 = self.tmp_dir / "good.mp4"
        generate_test_mp4(good_mp4)
        good_mpkg = self.src_dir / "2.mpkg"
        build_synthetic_mpkg(good_mpkg, [
            ("project.json", json.dumps({"title": "正常壁纸"}).encode("utf-8")),
            ("v.mp4", good_mp4.read_bytes()),
        ])

        res = subprocess.run(
            [sys.executable, str(SCRIPTS_DIR / "unpack_mpkg.py"), "--output", str(self.out_dir), str(good_mpkg), str(oob)],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("[FAIL] oob.mpkg", res.stderr)
        self.assertTrue((self.out_dir / "02_正常壁纸.mp4").exists())
        manifest = json.loads((self.out_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(len(manifest["items"]), 1)


if __name__ == "__main__":
    unittest.main()
