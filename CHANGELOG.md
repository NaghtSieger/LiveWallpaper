# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added
- Self-contained synthetic test fixtures for CI and clean environments (`make test-ci`).
- GitHub Actions CI (`macos-15`) and tag-triggered release workflows, SwiftLint rules, EditorConfig, Makefile, and pre-commit guard hooks.

## [1.0.0] - 2026-11-26

### Added
- Native macOS dynamic desktop wallpaper engine pinned at exact `CGWindowLevelForKey(.desktopWindow)` with multi-display Synced / Independent / Per-screen pin control.
- Zero-copy `AVPlayerLayer` playback paired with optional Metal bi-planar NV12 BT.709 AMD FidelityFX CAS sharpening.
- Zero-`sudo` per-display macOS Lock Screen Aerial synchronization (`CGDisplayUUID`-aware) with automatic `.aerial_backup/` restore.
- Offline Apple Silicon hardware optical-flow frame interpolation (`VTFrameProcessor`) targeting 60fps / 120fps with `.originals/` revert support.
- SwiftUI Gallery (uniform 16:9 cards, hover live preview, `.mpkg` & video import, Trash management) and Multi-Display topology editor.
- Mobile `.mpkg` (`PKGM0014`) unpacker and video normalizer (`scripts/unpack_mpkg.py`).
