# LiveWallpaper

Native macOS dynamic desktop & lock screen wallpaper application built with SwiftUI, AVFoundation, Metal, and VideoToolbox (Apple Silicon).

## Highlights

- **Desktop Dynamic Engine**: Borderless desktop window pinned at exact `CGWindowLevelForKey(.desktopWindow)` with `.trilinear` scaling, smart blurred backdrop for portrait videos, and automatic pause on fullscreen apps, screen lock, or Low Power Mode.
- **Zero-Copy Default + Metal CAS**: Uses zero-copy `AVPlayerLayer` at `0%` sharpness for minimal CPU overhead, with an optional bi-planar NV12 BT.709 AMD FidelityFX Contrast Adaptive Sharpening Metal shader.
- **Per-Display Lock Screen Sync (Zero `sudo`)**: Assigns each connected display (`CGDisplayUUID`) its own Lock Screen Aerial slot using macOS system schemas, with automatic `.aerial_backup/` backup and one-click restore.
- **Hardware Optical-Flow Frame Interpolation**: Offline `60fps` / `120fps` upscaling via macOS `VideoToolbox` (`VTFrameProcessor`), preserving audio tracks and `.originals/` lossless revert backups.
- **Native SwiftUI Management**: Uniform 16:9 Gallery cards, single-player hover preview, drag-and-drop `.mpkg` / video import, proportional multi-display topology editor, and menu bar controls.

## Requirements

- macOS 14.0+ (macOS 15.4+ on Apple Silicon required for native `VTFrameProcessor` frame interpolation)
- Xcode Command Line Tools (`swiftc`, AppKit/SwiftUI/Metal/VideoToolbox SDK)
- Python 3 (`python3`) and `ffmpeg` / `ffprobe` (for `.mpkg` normalization & thumbnail/Aerial prep)

## Quick Start

```bash
# Enable git pre-commit hooks
make hooks

# Run SwiftLint + self-contained test suite
make lint
make test-ci

# Build & sign into ./dist/LiveWallpaper.app
make build

# Install & launch in /Applications/LiveWallpaper.app
make install
make run
```

## Project Layout

```text
LiveWallpaper/
├── Sources/               # SwiftUI & AppKit native app sources
├── scripts/unpack_mpkg.py # PKGM0014 unpacker & video normalizer
├── Tests/                 # Python unittest & Swift test suites
├── .github/workflows/     # GitHub Actions CI & release pipelines
├── Makefile               # Unified lint, test, build, install & package tasks
├── build.sh               # Compiler, .icns icon generator & codesign bundler
├── test.sh                # Test runner (--ci for synthetic fixture mode)
└── Info.plist             # App bundle metadata
```

## Notes

- Imported wallpapers and metadata live in `~/Movies/LiveWallpapers/` (`manifest.json`, `.originals/`, `.aerial_backup/`).
- Lock screen modifications can be reverted anytime from **播放与设置 → 还原原版锁屏与航拍**.
