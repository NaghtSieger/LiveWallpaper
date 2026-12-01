import AVFoundation
import Cocoa
import CoreGraphics
import Foundation
import SwiftUI

private var failures = 0
private var passed = 0

func assertTrue(_ cond: @autoclosure () -> Bool, _ msg: String, file: String = #file, line: Int = #line) {
    if cond() {
        passed += 1
    } else {
        failures += 1
        fputs("[FAIL] \(msg) (\(URL(fileURLWithPath: file).lastPathComponent):\(line))\n", stderr)
    }
}

func assertEqual<T: Equatable>(_ a: T, _ b: T, _ msg: String, file: String = #file, line: Int = #line) {
    if a == b {
        passed += 1
    } else {
        failures += 1
        fputs("[FAIL] \(msg): got \(a), expected \(b) (\(URL(fileURLWithPath: file).lastPathComponent):\(line))\n", stderr)
    }
}

private func resolveFFmpegPath() -> String {
    let fm = FileManager.default
    if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
        for dir in pathEnv.split(separator: ":") {
            let candidate = "\(dir)/ffmpeg"
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
    }
    for candidate in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
    where fm.isExecutableFile(atPath: candidate) {
        return candidate
    }
    return "ffmpeg"
}

final class TestFixtures {
    let rootDir: URL
    let landscapeURL: URL
    let portraitURL: URL
    let sampleMpkgURL: URL

    init() throws {
        let fm = FileManager.default
        rootDir = fm.temporaryDirectory.appendingPathComponent("lw_fixtures_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)

        landscapeURL = rootDir.appendingPathComponent("fixture_landscape.mp4")
        portraitURL = rootDir.appendingPathComponent("fixture_portrait.mp4")
        sampleMpkgURL = rootDir.appendingPathComponent("sample.mpkg")

        try Self.generateMP4(dest: landscapeURL, size: "640x360", fps: 30)
        try Self.generateMP4(dest: portraitURL, size: "360x640", fps: 30)
        try Self.writeSyntheticMpkg(dest: sampleMpkgURL, videoURL: landscapeURL, title: "CI Synthetic Sample")
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: rootDir)
    }

    private static func generateMP4(dest: URL, size: String, fps: Int) throws {
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(fileURLWithPath: resolveFFmpegPath())
        ffmpeg.arguments = [
            "-nostdin", "-y", "-v", "error",
            "-f", "lavfi", "-i", "testsrc=size=\(size):rate=\(fps):duration=1.0",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=1.0",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest",
            dest.path
        ]
        ffmpeg.standardInput = FileHandle.nullDevice
        ffmpeg.standardOutput = FileHandle.nullDevice
        ffmpeg.standardError = FileHandle.nullDevice
        try ffmpeg.run()
        ffmpeg.waitUntilExit()
        guard ffmpeg.terminationStatus == 0 else {
            throw NSError(domain: "TestFixtures", code: Int(ffmpeg.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Failed generating synthetic MP4 via ffmpeg"])
        }
    }

    private static func writeSyntheticMpkg(dest: URL, videoURL: URL, title: String) throws {
        let projectData = try JSONSerialization.data(withJSONObject: [
            "title": title,
            "file": "clip.mp4"
        ])
        let videoData = try Data(contentsOf: videoURL)
        let entries: [(String, Data)] = [
            ("project.json", projectData),
            ("clip.mp4", videoData)
        ]

        func appendUInt32LE(_ val: UInt32, to data: inout Data) {
            var le = val.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        let magic = Data("PKGM0014".utf8)
        var header = Data()
        appendUInt32LE(UInt32(magic.count), to: &header)
        header.append(magic)
        appendUInt32LE(UInt32(entries.count), to: &header)

        var blob = Data()
        for (name, payload) in entries {
            let nameData = Data(name.utf8)
            appendUInt32LE(UInt32(nameData.count), to: &header)
            header.append(nameData)
            appendUInt32LE(UInt32(blob.count), to: &header)
            appendUInt32LE(UInt32(payload.count), to: &header)
            blob.append(payload)
        }
        var out = header
        out.append(blob)
        try out.write(to: dest)
    }
}

func makeItem(id: String, title: String? = nil, filename: String? = nil, isPortrait: Bool = false) -> WallpaperItem {
    WallpaperItem(
        id: id,
        filename: filename ?? "\(id).mp4",
        title: title ?? id,
        width: isPortrait ? 360 : 640,
        height: isPortrait ? 640 : 360,
        fps: 30,
        duration: 1.0,
        codec: "h264",
        codecTag: "avc1",
        hasAudio: true,
        isPortrait: isPortrait,
        source: nil
    )
}

// MARK: - 1. SettingsStore Tests
func testSettingsStore() {
    let suiteName = "com.livewallpaper.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let s = SettingsStore(defaults: defaults)
    assertEqual(s.rotationIntervalMinutes, 15, "Default rotation interval is 15 min")
    assertEqual(s.rotationOrder, .shuffle, "Default rotation order is shuffle")
    assertEqual(s.multiDisplayMode, .synced, "Default multi-display mode is synced")
    assertEqual(s.scaleMode, .smartBlurPortrait, "Default scale mode is smartBlurPortrait")
    assertEqual(s.isMuted, true, "Default muted is true")
    assertEqual(s.pauseOnFullscreen, true, "Default pauseOnFullscreen is true")

    s.volume = 1.8
    assertEqual(s.volume, 1.0, "Volume clamps upper bound to 1.0")
    s.volume = -0.4
    assertEqual(s.volume, 0.0, "Volume clamps lower bound to 0.0")

    s.multiDisplayMode = .independent
    s.disabledScreenIDs = ["display-1"]
    s.pinnedWallpaperByScreen = ["display-2": "wp-7"]

    let reloaded = SettingsStore(defaults: defaults)
    assertEqual(reloaded.multiDisplayMode, .independent, "MultiDisplayMode persists")
    assertEqual(reloaded.disabledScreenIDs, ["display-1"], "Disabled screen IDs persist")
    assertEqual(reloaded.pinnedWallpaperByScreen["display-2"], "wp-7", "Pinned wallpaper persists")
}

// MARK: - 2. WallpaperSlotView Blur & Z-Order Tests
func testWallpaperSlotView(fixtures: TestFixtures) {
    let landscape = CGSize(width: 2560, height: 1440)
    let portrait = CGSize(width: 1440, height: 2560)

    assertTrue(WallpaperSlotView.shouldUseBlurBackdrop(videoIsPortrait: true, viewSize: landscape, scaleMode: .smartBlurPortrait),
               "Smart mode enables blur for portrait video on landscape screen")
    assertTrue(!WallpaperSlotView.shouldUseBlurBackdrop(videoIsPortrait: false, viewSize: landscape, scaleMode: .smartBlurPortrait),
               "Smart mode disables blur for landscape video on landscape screen")
    assertTrue(WallpaperSlotView.shouldUseBlurBackdrop(videoIsPortrait: false, viewSize: portrait, scaleMode: .smartBlurPortrait),
               "Smart mode enables blur for landscape video on portrait screen")
    assertTrue(!WallpaperSlotView.shouldUseBlurBackdrop(videoIsPortrait: true, viewSize: landscape, scaleMode: .aspectFill),
               "AspectFill never enables blur")
    assertTrue(WallpaperSlotView.shouldUseBlurBackdrop(videoIsPortrait: false, viewSize: landscape, scaleMode: .aspectFitBlur),
               "AspectFitBlur always enables blur")

    let slot = WallpaperSlotView(frame: NSRect(x: 0, y: 0, width: 1280, height: 720))
    assertEqual(slot.subviews.count, 4, "WallpaperSlotView starts with 4 views (lazy MetalView not yet allocated)")
    assertTrue(slot.subviews[1] is NSVisualEffectView, "Blur view is strictly above background view")
    assertTrue(!slot.isBlurBackdropActive, "Blur backdrop hidden when no source configured")

    // Configure with synthetic mp4 fixtures (portrait vs landscape)
    let portraitItem = makeItem(id: "fx-portrait", filename: fixtures.portraitURL.lastPathComponent, isPortrait: true)
    let landscapeItem = makeItem(id: "fx-landscape", filename: fixtures.landscapeURL.lastPathComponent, isPortrait: false)

    let pSource = PlaybackSource(item: portraitItem, url: fixtures.portraitURL, isMuted: true, volume: 0)
    assertTrue(!pSource.isVideoOutputEnabled, "PlaybackSource defaults to zero-copy with videoOutput disabled")

    slot.configure(source: pSource, scaleMode: .smartBlurPortrait, sharpness: 0.0, active: false)
    assertTrue(slot.isBlurBackdropActive, "Portrait item activates blur backdrop at sharpness=0")
    assertTrue(!slot.hasMetalViewAllocated, "MetalView is NOT allocated when sharpness=0")
    assertTrue(!slot.subviews[3].isHidden, "AVPlayerLayer foreground view is visible when sharpness=0")

    pSource.setVideoOutputEnabled(true)
    assertTrue(pSource.isVideoOutputEnabled, "PlaybackSource lazily enables videoOutput")
    slot.updateSharpness(0.35)
    if MetalSharedContext.shared != nil {
        assertTrue(slot.hasMetalViewAllocated, "MetalView is lazily allocated when sharpness > 0")
    }
    assertTrue(slot.isBlurBackdropActive, "Portrait item keeps blur backdrop when Metal CAS enabled")

    slot.updateSharpness(0.0)
    pSource.setVideoOutputEnabled(false)
    assertTrue(!slot.hasMetalViewAllocated, "MetalView is torn down when sharpness returns to 0")
    assertTrue(!pSource.isVideoOutputEnabled, "PlaybackSource cleanly detaches videoOutput")
    pSource.stop()

    let lSource = PlaybackSource(item: landscapeItem, url: fixtures.landscapeURL, isMuted: true, volume: 0)
    slot.configure(source: lSource, scaleMode: .smartBlurPortrait)
    assertTrue(!slot.isBlurBackdropActive, "Landscape item hides blur backdrop on landscape WallpaperSlotView")
    lSource.stop()
}

// MARK: - 3. PowerAndActivityMonitor Fullscreen Coordinate & Filtering Tests
func testPowerMonitorObscuredScreens() {
    // 3 screens matching user's actual Cocoa coordinates:
    // Main: (0, 0, 2560, 1440), Left: (-2560, 0, 2560, 1440), Bottom: (649, -854, 1280, 854)
    let primaryHeight: CGFloat = 1440
    let screens: [(String, CGRect)] = [
        ("main", CGRect(x: 0, y: 0, width: 2560, height: 1440)),
        ("left", CGRect(x: -2560, y: 0, width: 2560, height: 1440)),
        ("bottom", CGRect(x: 649, y: -854, width: 1280, height: 854))
    ]

    func makeWin(owner: String, layer: Int = 0, alpha: Double = 1.0, cgRect: CGRect) -> [String: Any] {
        [
            kCGWindowOwnerName as String: owner,
            kCGWindowLayer as String: layer,
            kCGWindowAlpha as String: alpha,
            kCGWindowBounds as String: cgRect.dictionaryRepresentation as NSDictionary
        ]
    }

    let windows: [[String: Any]] = [
        // Ignored owner covering main screen -> should NOT trigger
        makeWin(owner: "Finder", cgRect: CGRect(x: 0, y: 0, width: 2560, height: 1440)),
        // Transparent window covering left screen -> should NOT trigger
        makeWin(owner: "OverlayApp", alpha: 0.01, cgRect: CGRect(x: -2560, y: 0, width: 2560, height: 1440)),
        // Non-layer-0 window covering left screen -> should NOT trigger
        makeWin(owner: "MenuBarPop", layer: 25, cgRect: CGRect(x: -2560, y: 0, width: 2560, height: 1440)),
        // Partial window (80%) on main screen -> should NOT trigger
        makeWin(owner: "Safari", cgRect: CGRect(x: 0, y: 0, width: 2048, height: 1440)),
        // Fullscreen window covering bottom screen in CG coords (cgY = 1440 - (-854) - 854 = 1440) -> SHOULD trigger
        makeWin(owner: "mpv", cgRect: CGRect(x: 649, y: 1440, width: 1280, height: 854))
    ]

    let obscured = PowerAndActivityMonitor.detectObscuredScreens(
        screenFrames: screens,
        primaryHeight: primaryHeight,
        windowList: windows
    )
    assertEqual(obscured, ["bottom"], "Only bottom screen covered >=95% by valid layer-0 app window is marked obscured")
}

// MARK: - 4. ScreenManager Rotation & History Tests
func testRotationLogicAndHistory() {
    let pool = [makeItem(id: "a"), makeItem(id: "b"), makeItem(id: "c")]

    // Sequential wrap-around
    let next1 = ScreenManager.selectNextItem(currentID: "a", excluding: ["a"], pool: pool, order: .sequential)
    assertEqual(next1.id, "b", "Sequential picks next item")
    let nextWrap = ScreenManager.selectNextItem(currentID: "c", excluding: ["c"], pool: pool, order: .sequential)
    assertEqual(nextWrap.id, "a", "Sequential wraps around from last to first")

    // Multi-screen exclusion avoids duplicates when possible
    let uniquePick = ScreenManager.selectNextItem(currentID: "a", excluding: ["a", "b"], pool: pool, order: .sequential)
    assertEqual(uniquePick.id, "c", "Exclusion picks remaining unused wallpaper")

    // Single-item pool fallback
    let singlePool = [makeItem(id: "only")]
    let singlePick = ScreenManager.selectNextItem(currentID: "only", excluding: ["only"], pool: singlePool, order: .sequential)
    assertEqual(singlePick.id, "only", "Single-item pool falls back gracefully")

    // Shuffle respects exclusions
    for _ in 0..<20 {
        let pick = ScreenManager.selectNextItem(currentID: "a", excluding: ["a", "b"], pool: pool, order: .shuffle)
        assertEqual(pick.id, "c", "Shuffle respects exclusion set")
    }

    // RotationHistory behavior
    var hist = RotationHistory(maxEntries: 3)
    hist.record("a")
    hist.record("b")
    hist.record("b") // duplicate consecutive ignored
    assertEqual(hist.items, ["a", "b"], "Consecutive duplicate ID is not pushed twice")
    hist.record("c")
    hist.record("d")
    assertEqual(hist.items, ["b", "c", "d"], "History caps at maxEntries")
    assertEqual(hist.popPrevious(validIDs: ["b", "d"]), "b", "popPrevious skips disabled ID 'c' and returns 'b'")
    assertEqual(hist.popPrevious(validIDs: ["b", "d"]), nil, "popPrevious returns nil at start of history")
}

// MARK: - 5. WallpaperLibrary & Real importFiles Tests
func testWallpaperLibraryAndImport(fixtures: TestFixtures) throws {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("lw_swift_lib_test_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    // Write manifest with one missing file and one existing file
    let existingURL = tmpDir.appendingPathComponent("existing.mp4")
    try fm.copyItem(at: fixtures.landscapeURL, to: existingURL)

    let manifestData = """
    {
      "version": 1,
      "items": [
        {"id":"keep1","filename":"existing.mp4","title":"Existing","width":640,"height":360,"fps":30,"duration":1,"codec":"h264","codecTag":"avc1","hasAudio":true,"isPortrait":false,"source":null},
        {"id":"gone1","filename":"missing.mp4","title":"Missing","width":640,"height":360,"fps":30,"duration":1,"codec":"h264","codecTag":"avc1","hasAudio":true,"isPortrait":false,"source":null}
      ]
    }
    """.data(using: .utf8)!
    try manifestData.write(to: tmpDir.appendingPathComponent("manifest.json"))

    // Also drop an unindexed video to verify fallback AVURLAsset probing
    let unindexedURL = tmpDir.appendingPathComponent("unindexed.mp4")
    try fm.copyItem(at: fixtures.landscapeURL, to: unindexedURL)

    let testLib = WallpaperLibrary(libraryDir: tmpDir)
    assertEqual(testLib.items.count, 2, "Missing manifest entries pruned and unindexed mp4 discovered")
    assertTrue(testLib.item(withID: "gone1") == nil, "Missing file pruned")
    assertTrue(testLib.item(withID: "keep1") != nil, "Existing manifest item retained")

    // Test real importFiles pipe handling using synthetic PKGM0014 mpkg into isolated temp library
    var finished = false
    var importedCount = -1
    var importErr: Error?
    testLib.importFiles([fixtures.sampleMpkgURL]) { res in
        switch res {
        case .success(let c): importedCount = c
        case .failure(let e): importErr = e
        }
        finished = true
    }
    let deadline = Date(timeIntervalSinceNow: 20)
    let loopTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in }
    defer { loopTimer.invalidate() }
    while !finished && Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    assertTrue(finished, "importFiles completed within 20s")
    assertTrue(importErr == nil, "importFiles succeeded without error: \(importErr?.localizedDescription ?? "none")")
    assertEqual(importedCount, 1, "importFiles imported 1 mpkg")
    assertEqual(testLib.items.count, 3, "Library reloaded with imported mpkg")
}

// MARK: - 6. Wallpaper AVFoundation Playability & Frame Extraction
func testLiveWallpapersDecode(fixtures: TestFixtures) {
    let env = ProcessInfo.processInfo.environment
    let forceCI = (env["CI"] == "true" || env["LIVEWALLPAPER_CI"] == "1")
    let lib = WallpaperLibrary()
    let targetURLs: [(label: String, url: URL)]
    if !forceCI && !lib.items.isEmpty {
        targetURLs = lib.items.map { ($0.filename, lib.url(for: $0)) }
    } else {
        targetURLs = [
            (fixtures.landscapeURL.lastPathComponent, fixtures.landscapeURL),
            (fixtures.portraitURL.lastPathComponent, fixtures.portraitURL)
        ]
    }

    for entry in targetURLs {
        let asset = AVURLAsset(url: entry.url)
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        var detail = ""

        Task {
            do {
                let playable = try await asset.load(.isPlayable)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard playable, let track = tracks.first else {
                    detail = "Not playable or missing video track"
                    sem.signal()
                    return
                }
                let natural = try await track.load(.naturalSize)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                let cgImage = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<CGImage, Error>) in
                    gen.generateCGImageAsynchronously(for: CMTime(seconds: 0.5, preferredTimescale: 600)) { img, _, err in
                        if let img = img {
                            cont.resume(returning: img)
                        } else {
                            cont.resume(throwing: err ?? NSError(domain: "ImageGen", code: -1))
                        }
                    }
                }
                if cgImage.width > 0 && cgImage.height > 0 && natural.width > 0 && natural.height > 0 {
                    ok = true
                    detail = "\(cgImage.width)x\(cgImage.height)"
                } else {
                    detail = "Zero dimensions"
                }
            } catch {
                detail = error.localizedDescription
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 10)
        assertTrue(ok, "AVFoundation playable + frame decode for \(entry.label) (\(detail))")
    }
}

// MARK: - 7. Desktop Window Level, Backdrop Syncer, Trash & Topology Layout Tests
func testDesktopLevelAndGUIHelpers(fixtures: TestFixtures) throws {
    // 7a. DesktopVideoWindow level matches exact desktopWindow (-2147483623)
    assertEqual(
        DesktopVideoWindow.desktopWindowLevel,
        Int(CGWindowLevelForKey(.desktopWindow)),
        "DesktopVideoWindow level equals exact CGWindowLevelForKey(.desktopWindow)"
    )

    // 7b. Backup original backdrop idempotency & .thumbnails ignore
    let suiteName = "com.livewallpaper.tests.backuptest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let s = SettingsStore(defaults: defaults)

    StaticBackdropSyncer.backupOriginalBackdropIfNeeded(
        screenKey: "display-1",
        currentDesktopURL: URL(fileURLWithPath: "/tmp/LiveWallpapers/.thumbnails/abc_backdrop.jpg"),
        settings: s
    )
    assertTrue(s.originalDesktopBackdrops["display-1"] == nil, "Ignores .thumbnails URL during backup")

    StaticBackdropSyncer.backupOriginalBackdropIfNeeded(
        screenKey: "display-1",
        currentDesktopURL: URL(fileURLWithPath: "/System/Library/Desktop Pictures/Sequoia.heic"),
        settings: s
    )
    assertEqual(s.originalDesktopBackdrops["display-1"], "/System/Library/Desktop Pictures/Sequoia.heic", "Backs up original desktop image")

    StaticBackdropSyncer.backupOriginalBackdropIfNeeded(
        screenKey: "display-1",
        currentDesktopURL: URL(fileURLWithPath: "/tmp/other.jpg"),
        settings: s
    )
    assertEqual(s.originalDesktopBackdrops["display-1"], "/System/Library/Desktop Pictures/Sequoia.heic", "Backup is idempotent and does not overwrite")

    // 7c. Portrait backdrop CoreImage blur composition using synthetic portrait video frame
    do {
        let asset = AVURLAsset(url: fixtures.portraitURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        let sem = DispatchSemaphore(value: 0)
        var composedCG: CGImage?
        Task {
            let cg = try? await withCheckedThrowingContinuation { (cont: CheckedContinuation<CGImage, Error>) in
                gen.generateCGImageAsynchronously(for: CMTime(seconds: 0.5, preferredTimescale: 600)) { img, _, err in
                    if let img = img { cont.resume(returning: img) }
                    else { cont.resume(throwing: err ?? NSError(domain: "Img", code: -1)) }
                }
            }
            if let cg = cg {
                composedCG = StaticBackdropSyncer.composePortraitBackdrop(from: cg, targetSize: CGSize(width: 1280, height: 720))
            }
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 8)
        assertTrue(composedCG != nil, "Composed portrait blur backdrop CGImage succeeded")
        if let composedCG = composedCG {
            assertEqual(composedCG.width, 1280, "Composed backdrop width matches target")
            assertEqual(composedCG.height, 720, "Composed backdrop height matches target")
        }
    }

    // 7d. WallpaperLibrary.trashWallpaper moves file to Trash and updates manifest.json
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("lw_trash_test_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }
    do {
        let copyURL = tmpDir.appendingPathComponent("temp_trash.mp4")
        try fm.copyItem(at: fixtures.landscapeURL, to: copyURL)
        let lib = WallpaperLibrary(libraryDir: tmpDir)
        assertEqual(lib.items.count, 1, "Temp trash test library starts with 1 item")
        let itemToTrash = lib.items[0]
        let trashedURL = try lib.trashWallpaper(itemToTrash)
        if let trashedURL = trashedURL {
            try? fm.removeItem(at: trashedURL) // Keep user's Trash clean
        }
        assertTrue(!fm.fileExists(atPath: copyURL.path), "Trashed file removed from library directory")
        assertEqual(lib.items.count, 0, "Trashed item removed from in-memory items")
        let reloaded = WallpaperLibrary(libraryDir: tmpDir)
        assertEqual(reloaded.items.count, 0, "Trashed item removed from manifest.json on disk")
    }

    // 7e. DisplayTopologyLayout normalization for 3-display layout
    let screens: [(String, CGRect)] = [
        ("main", CGRect(x: 0, y: 0, width: 2560, height: 1440)),
        ("left", CGRect(x: -2560, y: 0, width: 2560, height: 1440)),
        ("bottom", CGRect(x: 649, y: -854, width: 1280, height: 854))
    ]
    let canvas = CGSize(width: 800, height: 280)
    let rects = DisplayTopologyLayout.normalizedRects(screens: screens, canvasSize: canvas, padding: 20)
    assertEqual(rects.count, 3, "Normalized rects generated for all 3 screens")
    if let rMain = rects["main"], let rLeft = rects["left"], let rBottom = rects["bottom"] {
        assertTrue(rLeft.maxX <= rMain.minX + 0.5, "Left display sits to the left of Main")
        assertTrue(rBottom.minY >= rMain.maxY - 0.5, "Bottom display sits below Main in SwiftUI top-down coordinates")
        for (_, r) in rects {
            assertTrue(r.minX >= 19.5 && r.maxX <= canvas.width - 19.5, "Normalized X within padded canvas")
            assertTrue(r.minY >= 19.5 && r.maxY <= canvas.height - 19.5, "Normalized Y within padded canvas")
        }
    }
    // 7f. Metal CAS shader compilation + SettingsStore sharpness/lockScreen defaults + LockScreenAerialSyncer Index.plist patch
    if MetalSharedContext.shared != nil {
        assertTrue(MetalVideoView.compileCASShader(), "Metal CAS fragment/vertex shader compiles cleanly on GPU")
    }

    let suite2 = "com.livewallpaper.tests.upgradetest.\(UUID().uuidString)"
    let defaults2 = UserDefaults(suiteName: suite2)!
    defer { defaults2.removePersistentDomain(forName: suite2) }
    let s2 = SettingsStore(defaults: defaults2)
    assertEqual(s2.sharpness, Float(0.0), "Default sharpness is 0.0 (zero-copy mode)")
    assertEqual(s2.syncLockScreenAerial, true, "Default syncLockScreenAerial is true")
    s2.sharpness = 1.5
    assertEqual(s2.sharpness, Float(1.0), "Sharpness clamps upper bound to 1.0")
    s2.sharpness = -0.2
    assertEqual(s2.sharpness, Float(0.0), "Sharpness clamps lower bound to 0.0")

    let sampleConfig = try PropertyListSerialization.data(fromPropertyList: ["type": "imageFile"], format: .binary, options: 0)
    let samplePlist: [String: Any] = [
        "AllSpacesAndDisplays": [
            "Type": "idle",
            "Idle": [
                "Content": [
                    "Choices": [["Configuration": sampleConfig, "Files": [], "Provider": "com.apple.wallpaper.choice.aerials"]],
                    "EncodedOptionValues": Data([1, 2, 3]),
                    "Shuffle": "$null"
                ]
            ]
        ],
        "SystemDefault": ["Type": "individual", "Desktop": ["x": 1]],
        "Displays": [
            "DISP-1": ["Type": "individual", "Desktop": ["x": 1], "Idle": ["y": 2]]
        ],
        "Spaces": [
            "SPACE-1": [
                "Default": ["Type": "individual", "Desktop": ["x": 1]],
                "Displays": ["DISP-1": ["Type": "individual", "Desktop": ["x": 1]]]
            ]
        ]
    ]
    let rawData = try PropertyListSerialization.data(fromPropertyList: samplePlist, format: .binary, options: 0)
    let patchedData = try LockScreenAerialSyncer.patchIndexPlistData(rawData, assetID: "TEST-ASSET-ID")
    let patchedObj = try PropertyListSerialization.propertyList(from: patchedData, format: nil) as! [String: Any]
    let patchedAll = patchedObj["AllSpacesAndDisplays"] as! [String: Any]
    assertEqual(patchedAll["Type"] as? String, "linked", "Patched AllSpacesAndDisplays Type becomes linked")
    let patchedSys = patchedObj["SystemDefault"] as! [String: Any]
    assertEqual(patchedSys["Type"] as? String, "linked", "Patched SystemDefault Type becomes linked")
    let patchedDisplays = patchedObj["Displays"] as! [String: [String: Any]]
    assertEqual(patchedDisplays["DISP-1"]?["Type"] as? String, "linked", "Patched Display Type becomes linked")
    assertTrue(patchedDisplays["DISP-1"]?["Desktop"] == nil, "Patched Display removes Desktop override")
    assertTrue(patchedDisplays["DISP-1"]?["Idle"] == nil, "Patched Display removes Idle override")
    let patchedSpaces = patchedObj["Spaces"] as! [String: [String: Any]]
    let spDefault = patchedSpaces["SPACE-1"]?["Default"] as? [String: Any]
    assertEqual(spDefault?["Type"] as? String, "linked", "Patched Space Default becomes linked")
    let linkedChoices = ((spDefault?["Linked"] as? [String: Any])?["Content"] as? [String: Any])?["Choices"] as? [[String: Any]]
    assertEqual(linkedChoices?.first?["Provider"] as? String, "com.apple.wallpaper.choice.aerials", "Patched Linked Choice uses aerials provider")
    let cfgData = linkedChoices?.first?["Configuration"] as? Data
    let cfgDict = cfgData.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] }
    assertEqual(cfgDict?["assetID"] as? String, "TEST-ASSET-ID", "Patched Linked Choice Configuration embeds exact assetID")

    // 7g. Multi-display LockScreenAerialSyncer slot assignment & per-display Index.plist patching
    let wpA = makeItem(id: "wp-a")
    let wpB = makeItem(id: "wp-b")
    let wpC = makeItem(id: "wp-c")
    let fakeURL = URL(fileURLWithPath: "/tmp/fake.mp4")
    let slots = ["SLOT-1", "SLOT-2", "SLOT-3"]

    // Synced mode: 3 displays showing same wpA share 1 slot
    let syncedPlan = LockScreenAerialSyncer.assignSlots(
        for: [
            DisplayLockScreenAssignment(displayUUID: "UUID-1", isMain: true, item: wpA, videoURL: fakeURL),
            DisplayLockScreenAssignment(displayUUID: "UUID-2", isMain: false, item: wpA, videoURL: fakeURL),
            DisplayLockScreenAssignment(displayUUID: "UUID-3", isMain: false, item: wpA, videoURL: fakeURL)
        ],
        availableSlotIDs: slots
    )
    assertEqual(syncedPlan.itemBySlotID.count, 1, "Synced mode shares 1 Aerial slot across all displays")
    assertEqual(syncedPlan.slotByDisplayUUID["UUID-1"], syncedPlan.slotByDisplayUUID["UUID-3"], "All synced displays map to same slot")

    // Independent / pinned mode: 3 displays showing 3 different items get 3 distinct slots
    let indepPlan = LockScreenAerialSyncer.assignSlots(
        for: [
            DisplayLockScreenAssignment(displayUUID: "UUID-2", isMain: false, item: wpB, videoURL: fakeURL),
            DisplayLockScreenAssignment(displayUUID: "UUID-1", isMain: true, item: wpA, videoURL: fakeURL),
            DisplayLockScreenAssignment(displayUUID: "UUID-3", isMain: false, item: wpC, videoURL: fakeURL)
        ],
        availableSlotIDs: slots
    )
    assertEqual(indepPlan.itemBySlotID.count, 3, "Independent mode assigns 3 distinct Aerial slots")
    assertEqual(indepPlan.defaultSlotID, "SLOT-1", "Main display gets SLOT-1 as defaultSlotID")
    assertEqual(indepPlan.slotByDisplayUUID["UUID-1"], "SLOT-1", "Main display UUID-1 gets SLOT-1")
    assertEqual(indepPlan.slotByDisplayUUID["UUID-2"], "SLOT-2", "Display UUID-2 gets SLOT-2")
    assertEqual(indepPlan.slotByDisplayUUID["UUID-3"], "SLOT-3", "Display UUID-3 gets SLOT-3")

    // Multi-space plist preserving all spaces and binding per-display assetIDs
    let multiPlist: [String: Any] = [
        "AllSpacesAndDisplays": ["Type": "idle", "Idle": ["Content": ["Choices": []]]],
        "SystemDefault": ["Type": "idle", "Idle": ["Content": ["Choices": []]]],
        "Displays": [
            "UUID-1": ["Type": "idle"],
            "UUID-2": ["Type": "idle"]
        ],
        "Spaces": [
            "SPACE-A": [
                "Default": ["Type": "idle"],
                "Displays": ["UUID-1": ["Type": "idle"]]
            ],
            "SPACE-B": [
                "Default": ["Type": "idle"],
                "Displays": ["UUID-2": ["Type": "idle"]]
            ]
        ]
    ]
    let multiRaw = try PropertyListSerialization.data(fromPropertyList: multiPlist, format: .binary, options: 0)
    let multiPatched = try LockScreenAerialSyncer.patchIndexPlistData(
        multiRaw,
        assetIDByDisplayUUID: ["UUID-1": "SLOT-1", "UUID-2": "SLOT-2", "UUID-3": "SLOT-3"],
        defaultAssetID: "SLOT-1"
    )
    let multiRoot = try PropertyListSerialization.propertyList(from: multiPatched, format: nil) as! [String: Any]
    func extractAssetID(_ node: [String: Any]?) -> String? {
        guard let choices = ((node?["Linked"] as? [String: Any])?["Content"] as? [String: Any])?["Choices"] as? [[String: Any]],
              let data = choices.first?["Configuration"] as? Data,
              let cfg = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return cfg["assetID"] as? String
    }
    let multiDisplays = multiRoot["Displays"] as! [String: [String: Any]]
    assertTrue(multiRoot["AllSpacesAndDisplays"] == nil, "Multi-display distinct slots remove AllSpacesAndDisplays override")
    assertEqual(extractAssetID(multiDisplays["UUID-1"]), "SLOT-1", "Displays[UUID-1] binds SLOT-1")
    assertEqual(extractAssetID(multiDisplays["UUID-2"]), "SLOT-2", "Displays[UUID-2] binds SLOT-2")
    assertEqual(extractAssetID(multiDisplays["UUID-3"]), "SLOT-3", "Newly inserted Displays[UUID-3] binds SLOT-3")
    let multiSpaces = multiRoot["Spaces"] as! [String: [String: Any]]
    assertEqual(multiSpaces.count, 2, "Preserves all Spaces entries")
    assertEqual(extractAssetID(multiSpaces["SPACE-A"]?["Default"] as? [String: Any]), "SLOT-1", "SPACE-A Default binds SLOT-1")
    assertEqual(extractAssetID(multiSpaces["SPACE-B"]?["Default"] as? [String: Any]), "SLOT-2", "SPACE-B Default binds SLOT-2")
    assertEqual(extractAssetID((multiSpaces["SPACE-B"]?["Displays"] as? [String: [String: Any]])?["UUID-2"]), "SLOT-2", "SPACE-B Displays[UUID-2] binds SLOT-2")

    // 7h. Clean Aerial slot resolution excludes videoGravity="resize" + xattr write/read
    let aerialTestDir = fm.temporaryDirectory.appendingPathComponent("lw_aerial_slots_\(UUID().uuidString)", isDirectory: true)
    let aerialVidDir = aerialTestDir.appendingPathComponent("videos", isDirectory: true)
    try fm.createDirectory(at: aerialVidDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: aerialTestDir) }

    try Data().write(to: aerialVidDir.appendingPathComponent("STD-LOCAL.mov"))
    try Data().write(to: aerialVidDir.appendingPathComponent("RESIZE-LOCAL.mov"))
    let entriesObj: [String: Any] = [
        "assets": [
            ["id": "RESIZE-LOCAL", "includeInShuffle": false, "videoGravity": "resize", "variant": ["orientation": "landscape"]],
            ["id": "STD-LOCAL", "includeInShuffle": true, "url-4K-SDR-240FPS": "https://example.com/std-local.mov"],
            ["id": "STD-REMOTE", "includeInShuffle": true, "url-4K-SDR-240FPS": "https://example.com/std-remote.mov"]
        ]
    ]
    let entriesURL = aerialTestDir.appendingPathComponent("entries.json")
    try JSONSerialization.data(withJSONObject: entriesObj).write(to: entriesURL)

    let resolvedSlots = LockScreenAerialSyncer.resolveAvailableSlotIDs(videosDir: aerialVidDir, entriesManifestURL: entriesURL)
    assertEqual(resolvedSlots, ["STD-LOCAL", "STD-REMOTE"], "Clean slot resolution prefers standard aspectFill slots and skips videoGravity=resize slots")

    let sourceMap = LockScreenAerialSyncer.resolveSlotSourceURLs(entriesManifestURL: entriesURL)
    assertEqual(sourceMap["STD-REMOTE"], "https://example.com/std-remote.mov", "Extracts url-4K-SDR-240FPS for xattr injection")

    let xattrFile = aerialVidDir.appendingPathComponent("STD-REMOTE.mov")
    try Data("stub".utf8).write(to: xattrFile)
    LockScreenAerialSyncer.applyAerialXattrs(to: xattrFile, sourceURL: "https://example.com/std-remote.mov", etag: "\"abc-1\"")
    assertEqual(LockScreenAerialSyncer.readXattr(named: "SourceURL", at: xattrFile), "https://example.com/std-remote.mov", "SourceURL xattr round-trips cleanly")
    assertEqual(LockScreenAerialSyncer.readXattr(named: "LastETag", at: xattrFile), "\"abc-1\"", "LastETag xattr round-trips cleanly")

    // 7h. HEVC temporal level info injection prevents VideoSampleReadingErrors Code=4 on unlock ramp-down
    let rawHEVC = aerialTestDir.appendingPathComponent("raw_hevc.mov")
    let taggedHEVC = aerialTestDir.appendingPathComponent("tagged_hevc.mov")
    let hevcGen = Process()
    hevcGen.executableURL = URL(fileURLWithPath: resolveFFmpegPath())
    hevcGen.arguments = [
        "-nostdin", "-y", "-v", "error",
        "-f", "lavfi", "-i", "testsrc=size=320x180:rate=30:duration=0.5",
        "-c:v", "libx265", "-tag:v", "hvc1", "-pix_fmt", "yuv420p",
        "-x265-params", "log-level=error", "-an",
        rawHEVC.path
    ]
    hevcGen.standardInput = FileHandle.nullDevice
    hevcGen.standardOutput = FileHandle.nullDevice
    hevcGen.standardError = FileHandle.nullDevice
    try hevcGen.run()
    hevcGen.waitUntilExit()
    assertEqual(hevcGen.terminationStatus, 0, "Synthetic HEVC MOV generated via libx265")
    assertTrue(!LockScreenAerialSyncer.hasHEVCTemporalLevelInfo(at: rawHEVC), "Raw ffmpeg HEVC MOV lacks HEVCTemporalLevelInfo before injection")
    assertTrue(LockScreenAerialSyncer.injectHEVCTemporalLevelInfo(from: rawHEVC, to: taggedHEVC), "Injects HEVCTemporalLevelInfo via lossless AVAssetWriter passthrough")
    assertTrue(LockScreenAerialSyncer.hasHEVCTemporalLevelInfo(at: taggedHEVC), "Injected MOV reports HEVCTemporalLevelInfo present")

    let taggedAsset = AVURLAsset(url: taggedHEVC)
    var verifiedLevel = -1
    var verifiedProfile = -1
    let semTrack = DispatchSemaphore(value: 0)
    var loadedTrack: AVAssetTrack?
    Task {
        loadedTrack = try? await taggedAsset.loadTracks(withMediaType: .video).first
        semTrack.signal()
    }
    semTrack.wait()
    if let vTrack = loadedTrack, let reader = try? AVAssetReader(asset: taggedAsset) {
        let out = AVAssetReaderTrackOutput(track: vTrack, outputSettings: nil)
        reader.add(out)
        reader.startReading()
        for _ in 0..<4 {
            guard let sb = out.copyNextSampleBuffer() else { break }
            if CMSampleBufferGetNumSamples(sb) == 0 { continue }
            if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
               let tl = atts.first?[kCMSampleAttachmentKey_HEVCTemporalLevelInfo] as? [CFString: Any] {
                verifiedLevel = (tl[kCMHEVCTemporalLevelInfoKey_TemporalLevel] as? Int) ?? -1
                verifiedProfile = (tl[kCMHEVCTemporalLevelInfoKey_ProfileIndex] as? Int) ?? -1
                break
            }
        }
        reader.cancelReading()
    }
    assertEqual(verifiedLevel, 0, "Injected HEVCTemporalLevelInfo sets base TemporalLevel 0")
    assertTrue(verifiedProfile >= 1, "Injected HEVCTemporalLevelInfo preserves HEVC ProfileIndex")
}

// MARK: - 8. Frame Interpolation Phase Planning, End-to-End 60fps Upgrade & Revert Tests
func testFrameInterpolation(fixtures: TestFixtures) throws {
    // 8a. SettingsStore interpolationTargetFPS default & persistence
    let suite = "com.livewallpaper.tests.interptest.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defer { defaults.removePersistentDomain(forName: suite) }
    let s = SettingsStore(defaults: defaults)
    assertEqual(s.interpolationTargetFPS, 60, "Default interpolationTargetFPS is 60")
    s.interpolationTargetFPS = 120
    assertEqual(SettingsStore(defaults: defaults).interpolationTargetFPS, 120, "120fps setting persists")
    s.interpolationTargetFPS = 75
    assertEqual(s.interpolationTargetFPS, 60, "Unsupported target FPS normalizes to 60")

    // 8b. Phase planning math: 30 -> 60fps
    var nextIdx: Int64 = 0
    let step60 = FrameInterpolator.frameStep(targetFPS: 60)
    let p30to60 = FrameInterpolator.planIntervalOutputs(
        t0: .zero,
        t1: CMTime(value: 20, timescale: 600),
        startPTS: .zero,
        step: step60,
        nextOutputIndex: &nextIdx
    )
    assertEqual(p30to60.count, 2, "30->60 yields 2 outputs per source interval")
    assertTrue(p30to60[0].phase == nil, "30->60 first frame is direct passthrough (nil phase)")
    assertTrue(abs((p30to60[1].phase ?? -1) - 0.5) < 0.01, "30->60 second frame interpolates at 0.5")

    // 8c. Phase planning math: 24 -> 60fps across 2 intervals (5 outputs total)
    nextIdx = 0
    let inv24a = FrameInterpolator.planIntervalOutputs(
        t0: .zero,
        t1: CMTime(value: 25, timescale: 600),
        startPTS: .zero,
        step: step60,
        nextOutputIndex: &nextIdx
    )
    let inv24b = FrameInterpolator.planIntervalOutputs(
        t0: CMTime(value: 25, timescale: 600),
        t1: CMTime(value: 50, timescale: 600),
        startPTS: .zero,
        step: step60,
        nextOutputIndex: &nextIdx
    )
    assertEqual(inv24a.count + inv24b.count, 5, "24->60 produces 5 frames across 2 intervals")
    assertTrue(inv24a[0].phase == nil, "24->60 frame 0 passes through")
    assertTrue(abs((inv24a[1].phase ?? -1) - 0.4) < 0.01, "24->60 frame 1 at phase 0.4")
    assertTrue(abs((inv24a[2].phase ?? -1) - 0.8) < 0.01, "24->60 frame 2 at phase 0.8")
    assertTrue(abs((inv24b[0].phase ?? -1) - 0.2) < 0.01, "24->60 frame 3 at phase 0.2")
    assertTrue(abs((inv24b[1].phase ?? -1) - 0.6) < 0.01, "24->60 frame 4 at phase 0.6")

    // 8d. Phase planning math: 30 -> 120fps
    nextIdx = 0
    let step120 = FrameInterpolator.frameStep(targetFPS: 120)
    let p30to120 = FrameInterpolator.planIntervalOutputs(
        t0: .zero,
        t1: CMTime(value: 20, timescale: 600),
        startPTS: .zero,
        step: step120,
        nextOutputIndex: &nextIdx
    )
    assertEqual(p30to120.count, 4, "30->120 yields 4 outputs per interval")
    assertTrue(p30to120[0].phase == nil, "30->120 frame 0 passes through")
    assertTrue(abs((p30to120[2].phase ?? -1) - 0.5) < 0.01, "30->120 frame 2 at phase 0.5")

    // 8e. End-to-end hardware optical flow interpolation + .originals backup + revert on 1s clip
    guard FrameInterpolator.isAvailable else {
        assertTrue(true, "Skipping VTFrameProcessor E2E on unsupported OS/hardware")
        return
    }

    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("lw_interp_e2e_\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    let clipURL = tmpDir.appendingPathComponent("clip_sample.mp4")
    try fm.copyItem(at: fixtures.landscapeURL, to: clipURL)

    let tempLib = WallpaperLibrary(libraryDir: tmpDir)
    assertEqual(tempLib.items.count, 1, "Temp interpolation library loaded 1 clip")
    let origItem = tempLib.items[0]

    let manager = FrameInterpolationManager()
    let sem = DispatchSemaphore(value: 0)
    var finishedItem: WallpaperItem?
    var interpErr: Error?
    var interpCount = 0

    manager.interpolate(
        items: [origItem],
        library: tempLib,
        targetFPS: 60,
        onItemStart: { _, _, _ in },
        onProgress: { _ in },
        onItemFinished: { updated in finishedItem = updated },
        completion: { res in
            switch res {
            case .success(let count): interpCount = count
            case .failure(let err): interpErr = err
            }
            sem.signal()
        }
    )

    let deadline = Date(timeIntervalSinceNow: 45)
    let loopTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in }
    defer { loopTimer.invalidate() }
    while sem.wait(timeout: .now()) == .timedOut && Date() < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }

    assertTrue(interpErr == nil, "E2E interpolation succeeded without error: \(interpErr?.localizedDescription ?? "none")")
    assertEqual(interpCount, 1, "E2E interpolation processed 1 item")
    assertTrue(tempLib.hasOriginalBackup(for: origItem), ".originals/ backup created")
    if let updated = finishedItem {
        assertTrue(updated.fps >= 58.0, "Output fps upgraded to ~60fps (got \(updated.fps))")
        assertEqual(updated.width, 640, "Output width preserved at 640")
        assertEqual(updated.height, 360, "Output height preserved at 360")
        assertTrue(updated.hasAudio, "Audio track preserved in interpolated clip")
        assertTrue(updated.originalFps != nil, "Manifest records originalFps")

        // Verify manifest.json persisted on disk
        let reloaded = WallpaperLibrary(libraryDir: tmpDir)
        assertTrue((reloaded.items.first?.fps ?? 0) >= 58.0, "Persisted manifest reflects ~60fps")
        assertTrue(reloaded.items.first?.isInterpolated == true, "Persisted manifest marks item as interpolated")

        // Verify revert restores original fps and removes .originals backup
        let reverted = try manager.revert(item: updated, library: tempLib)
        assertTrue(!tempLib.hasOriginalBackup(for: reverted), ".originals/ backup removed after revert")
        assertTrue(reverted.fps < 35.0, "Reverted item restores ~30fps")
        assertTrue(!reverted.isInterpolated, "Reverted item clears originalFps")
    } else {
        assertTrue(false, "Expected finishedItem callback from E2E interpolation")
    }
}

// MARK: - 9. Gallery Uniform 16:9 Cover Layout Regression Test
private struct GalleryLayoutFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

private func makeSolidTestImage(width: Int, height: Int) -> NSImage {
    let img = NSImage(size: NSSize(width: width, height: height))
    img.lockFocus()
    NSColor.systemBlue.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    img.unlockFocus()
    return img
}

private struct GalleryTestGridView: View {
    let img16x9: NSImage
    let imgUltrawide: NSImage
    let imgPortrait: NSImage
    let onMeasure: ([String: CGRect]) -> Void

    private func testCard(id: String, image: NSImage, isPortrait: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            WallpaperCoverContainer {
                WallpaperThumbnailContent(image: image, isPortrait: isPortrait)
            }
            .background(GeometryReader { geo in
                Color.clear.preference(key: GalleryLayoutFrameKey.self, value: [id + "_cover": geo.frame(in: .named("gallery_test_grid"))])
            })
            Text("Title \(id)")
                .lineLimit(1)
        }
        .padding(8)
        .background(GeometryReader { geo in
            Color.clear.preference(key: GalleryLayoutFrameKey.self, value: [id + "_card": geo.frame(in: .named("gallery_test_grid"))])
        })
    }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 290), spacing: 16)], spacing: 16) {
                testCard(id: "16x9", image: img16x9, isPortrait: false)
                testCard(id: "ultrawide", image: imgUltrawide, isPortrait: false)
                testCard(id: "portrait", image: imgPortrait, isPortrait: true)
            }
            .padding(16)
        }
        .coordinateSpace(name: "gallery_test_grid")
        .onPreferenceChange(GalleryLayoutFrameKey.self, perform: onMeasure)
        .frame(width: 600, height: 800)
    }
}

func testGalleryCoverUniformSizing() {
    var measured: [String: CGRect] = [:]
    let grid = GalleryTestGridView(
        img16x9: makeSolidTestImage(width: 640, height: 360),
        imgUltrawide: makeSolidTestImage(width: 640, height: 268),
        imgPortrait: makeSolidTestImage(width: 360, height: 640)
    ) { rectMap in
        measured = rectMap
    }

    let hosting = NSHostingView(rootView: grid)
    let win = NSWindow(
        contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 800),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    win.contentView = hosting
    win.layoutIfNeeded()
    hosting.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.2))
    hosting.layoutSubtreeIfNeeded()

    guard let cover16x9 = measured["16x9_cover"],
          let coverUltra = measured["ultrawide_cover"],
          let coverPortrait = measured["portrait_cover"],
          let card16x9 = measured["16x9_card"],
          let cardUltra = measured["ultrawide_card"],
          let cardPortrait = measured["portrait_card"] else {
        assertTrue(false, "Expected SwiftUI layout measurements for all 3 gallery cards")
        return
    }

    assertTrue(abs(cover16x9.width - coverUltra.width) < 0.5 && abs(cover16x9.height - coverUltra.height) < 0.5,
               "Ultrawide cover matches 16:9 cover size exactly (ultra=\(coverUltra.size), std=\(cover16x9.size))")
    assertTrue(abs(cover16x9.width - coverPortrait.width) < 0.5 && abs(cover16x9.height - coverPortrait.height) < 0.5,
               "Portrait cover matches 16:9 cover size exactly (portrait=\(coverPortrait.size), std=\(cover16x9.size))")
    let coverRatio = cover16x9.width / max(1, cover16x9.height)
    assertTrue(abs(coverRatio - (16.0 / 9.0)) < 0.02,
               "Cover ratio is 16:9 (got \(coverRatio))")
    assertTrue(abs(card16x9.width - cardUltra.width) < 0.5 && abs(card16x9.height - cardUltra.height) < 0.5,
               "Ultrawide card matches 16:9 card size")
    assertTrue(abs(card16x9.width - cardPortrait.width) < 0.5 && abs(card16x9.height - cardPortrait.height) < 0.5,
               "Portrait card matches 16:9 card size")
    assertTrue(cardUltra.minX >= card16x9.maxX - 0.5,
               "Adjacent cards in same row do not overlap horizontally")
    win.close()
}

@main
struct SwiftTestRunner {
    static func main() {
        _ = NSApplication.shared
        let fixtures: TestFixtures
        do {
            fixtures = try TestFixtures()
        } catch {
            fputs("[FAIL] Unable to create synthetic test fixtures: \(error)\n", stderr)
            exit(1)
        }
        defer { fixtures.cleanup() }

        testSettingsStore()
        testWallpaperSlotView(fixtures: fixtures)
        testPowerMonitorObscuredScreens()
        testRotationLogicAndHistory()
        do {
            try testWallpaperLibraryAndImport(fixtures: fixtures)
            try testDesktopLevelAndGUIHelpers(fixtures: fixtures)
            try testFrameInterpolation(fixtures: fixtures)
        } catch {
            failures += 1
            fputs("[FAIL] Swift test threw: \(error)\n", stderr)
        }
        testGalleryCoverUniformSizing()
        testLiveWallpapersDecode(fixtures: fixtures)

        print("Swift tests complete: \(passed) passed, \(failures) failed.")
        exit(failures == 0 ? 0 : 1)
    }
}
