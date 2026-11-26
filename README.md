# LiveWallpaper

Native macOS dynamic desktop & lock screen wallpaper application built with SwiftUI, AVFoundation, Metal, and VideoToolbox.

## Features
- **Desktop Dynamic Playback**: Borderless `NSWindow` pinned at exact `CGWindowLevelForKey(.desktopWindow)` with `.trilinear` scaling, optional smart portrait blur backdrop, and per-display pause on fullscreen or low-power mode.
- **Zero-Copy Native Rendering + Metal CAS**: Uses zero-copy `AVPlayerLayer` at `0%` sharpness (~2% CPU), with optional bi-planar NV12 + AMD FidelityFX CAS Metal shader sharpening.
- **Per-Display Lock Screen Sync (Zero `sudo`)**: Synchronizes macOS Lock Screen Aerials per `CGDisplayUUID` cleanly with automatic backups in `.aerial_backup/` and one-click restore.
- **Hardware Optical-Flow Frame Interpolation**: Offline 60fps/120fps interpolation powered by Apple Silicon `VideoToolbox` (`VTFrameProcessor`) with `.originals/` lossless backup & revert.
- **`.mpkg` Unpacker & Importer**: Extracts and normalizes Wallpaper Engine mobile `.mpkg` (`PKGM0014`) assets into `~/Movies/LiveWallpapers/`.

## Project Structure
- `Sources/` — Swift/SwiftUI macOS application sources
- `scripts/unpack_mpkg.py` — `.mpkg` unpacker and video normalizer
- `Tests/` — Python (`unittest`) and Swift test suites
- `build.sh` — Builds, icons, codesigns, and installs `/Applications/LiveWallpaper.app`
- `test.sh` — Runs the Python and Swift unit/integration test suites

## Commands
```bash
# Run tests
./test.sh

# Build, sign, and install /Applications/LiveWallpaper.app
./build.sh
```
