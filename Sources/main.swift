import Cocoa
import Foundation

func runHeadlessInterpolationIfRequested() -> Int32? {
    let args = CommandLine.arguments
    guard let idx = args.firstIndex(of: "--interpolate-below") else {
        return nil
    }
    let targetFPS: Int
    if idx + 1 < args.count, let parsed = Int(args[idx + 1]), parsed > 0 {
        targetFPS = parsed
    } else {
        fputs("Usage: LiveWallpaper --interpolate-below <fps> [--library <dir>]\n", stderr)
        return 1
    }

    var libraryDir: URL? = nil
    if let libIdx = args.firstIndex(of: "--library"), libIdx + 1 < args.count {
        libraryDir = URL(fileURLWithPath: args[libIdx + 1], isDirectory: true)
    }

    let library = WallpaperLibrary(libraryDir: libraryDir)
    let candidates = library.items.filter { $0.fps < Double(targetFPS) - 0.5 }
    if candidates.isEmpty {
        print("All \(library.items.count) wallpapers are already >= \(targetFPS)fps.")
        return 0
    }

    print("Interpolating \(candidates.count) wallpaper(s) to \(targetFPS)fps using native VideoToolbox optical flow...")
    let manager = FrameInterpolationManager()
    let sem = DispatchSemaphore(value: 0)
    var exitCode: Int32 = 0
    var lastReportedPct = -1

    manager.interpolate(
        items: candidates,
        library: library,
        targetFPS: targetFPS,
        onItemStart: { index, total, item in
            lastReportedPct = -1
            print("[\(index + 1)/\(total)] Starting: \(item.filename) (\(item.width)x\(item.height) @ \(item.fps)fps)")
            fflush(stdout)
        },
        onProgress: { progress in
            let pct = Int((progress * 100).rounded())
            if pct >= lastReportedPct + 20 || pct == 100 {
                lastReportedPct = pct
                print("  Progress: \(pct)%")
                fflush(stdout)
            }
        },
        onItemFinished: { updated in
            print("  Done: \(updated.filename) -> \(String(format: "%.2f", updated.fps))fps (original backed up at .originals/)")
            fflush(stdout)
        },
        completion: { result in
            switch result {
            case .success(let count):
                print("Completed batch interpolation for \(count) wallpaper(s).")
                exitCode = 0
            case .failure(let err):
                fputs("Interpolation failed: \(err.localizedDescription)\n", stderr)
                exitCode = 1
            }
            sem.signal()
        }
    )

    let keepAliveTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in }
    defer { keepAliveTimer.invalidate() }
    while sem.wait(timeout: .now()) == .timedOut {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    return exitCode
}

if let code = runHeadlessInterpolationIfRequested() {
    exit(code)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
