#!/usr/bin/env bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="${APP_DIR:-/Applications/LiveWallpaper.app}"
SKIP_LSREGISTER="${SKIP_LSREGISTER:-0}"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$PROJECT_DIR/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$PROJECT_DIR/scripts/unpack_mpkg.py" "$RESOURCES_DIR/unpack_mpkg.py"

ICONSET_TMP="$(mktemp -d /tmp/LiveWallpaperIcon.XXXXXX)"
ICONSET_DIR="$ICONSET_TMP/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
trap 'rm -rf "$ICONSET_TMP"' EXIT

swift - "$ICONSET_DIR" <<'SWIFT'
import Cocoa
import CoreGraphics

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    let size = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    let margin = size * 0.08
    let tileRect = CGRect(x: margin, y: margin, width: size - margin * 2, height: size - margin * 2)
    let radius = tileRect.width * 0.225
    let path = NSBezierPath(roundedRect: tileRect, xRadius: radius, yRadius: radius)

    cg.saveGState()
    path.addClip()
    let colors = [
        NSColor(calibratedRed: 0.08, green: 0.14, blue: 0.34, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.19, green: 0.42, blue: 0.92, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.45, green: 0.27, blue: 0.88, alpha: 1.0).cgColor,
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0])!
    cg.drawLinearGradient(
        grad,
        start: CGPoint(x: tileRect.minX, y: tileRect.minY),
        end: CGPoint(x: tileRect.maxX, y: tileRect.maxY),
        options: []
    )

    // Subtle inner highlight frame
    let innerRect = tileRect.insetBy(dx: size * 0.11, dy: size * 0.16)
    let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: size * 0.06, yRadius: size * 0.06)
    NSColor.white.withAlphaComponent(0.16).setFill()
    innerPath.fill()
    NSColor.white.withAlphaComponent(0.45).setStroke()
    innerPath.lineWidth = max(1.0, size * 0.025)
    innerPath.stroke()

    // Crisp centered play triangle
    let playSize = size * 0.22
    let cx = size * 0.52
    let cy = size * 0.50
    let playPath = NSBezierPath()
    playPath.move(to: CGPoint(x: cx - playSize * 0.42, y: cy - playSize * 0.52))
    playPath.line(to: CGPoint(x: cx + playSize * 0.58, y: cy))
    playPath.line(to: CGPoint(x: cx - playSize * 0.42, y: cy + playSize * 0.52))
    playPath.close()
    NSColor.white.withAlphaComponent(0.95).setFill()
    playPath.fill()
    cg.restoreGState()

    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try data.write(to: outDir.appendingPathComponent(name))
}
SWIFT

iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/AppIcon.icns"

swiftc \
  -O \
  -swift-version 5 \
  -target arm64-apple-macosx14.0 \
  -framework Cocoa \
  -framework SwiftUI \
  -framework CoreImage \
  -framework Metal \
  -framework MetalKit \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework VideoToolbox \
  -framework QuartzCore \
  "$PROJECT_DIR"/Sources/*.swift \
  -o "$MACOS_DIR/LiveWallpaper"

codesign --force --deep --sign - "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
if [[ "$SKIP_LSREGISTER" != "1" && "${CI:-false}" != "true" ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_DIR"
fi
echo "Built and signed: $APP_DIR"
