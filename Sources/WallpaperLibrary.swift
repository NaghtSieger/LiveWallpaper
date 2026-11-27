import AVFoundation
import CryptoKit
import Foundation

final class WallpaperLibrary {
    let libraryDir: URL
    let manifestURL: URL
    let unpackScriptURL: URL

    private(set) var items: [WallpaperItem] = []

    private static let supportedVideoExts: Set<String> = ["mp4", "mov", "m4v"]

    init(libraryDir: URL? = nil, unpackScriptURL: URL? = nil) {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        self.libraryDir = libraryDir ?? home.appendingPathComponent("Movies/LiveWallpapers", isDirectory: true)
        self.manifestURL = self.libraryDir.appendingPathComponent("manifest.json")
        let envScript = ProcessInfo.processInfo.environment["LIVEWALLPAPER_UNPACK_SCRIPT"]
            .map { URL(fileURLWithPath: $0) }
        let repoRootScript = ProcessInfo.processInfo.environment["LIVEWALLPAPER_REPO_ROOT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent("scripts/unpack_mpkg.py") }
        let cwdScript = URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("scripts/unpack_mpkg.py")
        self.unpackScriptURL = unpackScriptURL
            ?? Bundle.main.url(forResource: "unpack_mpkg", withExtension: "py")
            ?? envScript
            ?? repoRootScript
            ?? cwdScript
        reload()
    }

    @discardableResult
    func reload() -> [WallpaperItem] {
        let fm = FileManager.default
        try? fm.createDirectory(at: libraryDir, withIntermediateDirectories: true)

        var byFilename: [String: WallpaperItem] = [:]
        if let data = try? Data(contentsOf: manifestURL),
           let doc = try? JSONDecoder().decode(ManifestDocument.self, from: data) {
            for item in doc.items {
                let fileURL = item.fileURL(in: libraryDir)
                if fm.fileExists(atPath: fileURL.path) {
                    byFilename[item.filename] = item
                }
            }
        }

        if let contents = try? fm.contentsOfDirectory(
            at: libraryDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for fileURL in contents {
                let ext = fileURL.pathExtension.lowercased()
                guard Self.supportedVideoExts.contains(ext) else { continue }
                let filename = fileURL.lastPathComponent
                if byFilename[filename] == nil {
                    if let probed = probeFallbackItem(for: fileURL) {
                        byFilename[filename] = probed
                    }
                }
            }
        }

        items = byFilename.values.sorted {
            $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
        }
        AppLog.info("Loaded \(items.count) wallpapers from \(libraryDir.path)")
        return items
    }

    var originalsDir: URL {
        libraryDir.appendingPathComponent(".originals", isDirectory: true)
    }

    func url(for item: WallpaperItem) -> URL {
        item.fileURL(in: libraryDir)
    }

    func originalBackupURL(for item: WallpaperItem) -> URL {
        originalsDir.appendingPathComponent(item.filename)
    }

    func hasOriginalBackup(for item: WallpaperItem) -> Bool {
        FileManager.default.fileExists(atPath: originalBackupURL(for: item).path)
    }

    func item(withID id: String?) -> WallpaperItem? {
        guard let id = id else { return nil }
        return items.first { $0.id == id }
    }

    func saveManifest() throws {
        let doc = ManifestDocument(version: 1, items: items)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(doc)
        try data.write(to: manifestURL, options: .atomic)
    }

    func updateItem(_ updated: WallpaperItem) throws {
        if let idx = items.firstIndex(where: { $0.id == updated.id }) {
            items[idx] = updated
        } else {
            items.append(updated)
        }
        items.sort {
            $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
        }
        try saveManifest()
    }

    @discardableResult
    func trashWallpaper(_ item: WallpaperItem) throws -> URL? {
        let fileURL = url(for: item)
        var trashedURL: NSURL?
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.trashItem(at: fileURL, resultingItemURL: &trashedURL)
        }
        let backupURL = originalBackupURL(for: item)
        if FileManager.default.fileExists(atPath: backupURL.path) {
            try? FileManager.default.removeItem(at: backupURL)
        }

        items.removeAll { $0.id == item.id }
        try saveManifest()

        AppLog.info("Moved wallpaper to Trash: \(item.filename)")
        return trashedURL as URL?
    }

    func importFiles(_ urls: [URL], completion: @escaping (Result<Int, Error>) -> Void) {
        guard !urls.isEmpty else {
            completion(.success(0))
            return
        }
        let pythonPath = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
            .first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/python3"
        let scriptPath = unpackScriptURL.path
        let outPath = libraryDir.path
        let inputPaths = urls.map { $0.path }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pythonPath)
            proc.arguments = [scriptPath, "--output", outPath] + inputPaths

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()

                var outData = Data()
                var errData = Data()
                let ioGroup = DispatchGroup()
                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }
                ioGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    ioGroup.leave()
                }

                proc.waitUntilExit()
                ioGroup.wait()

                let stdout = String(data: outData, encoding: .utf8) ?? ""
                let stderr = String(data: errData, encoding: .utf8) ?? ""
                let count = stdout.components(separatedBy: "\n").filter { $0.hasPrefix("[OK]") }.count
                if proc.terminationStatus == 0 || (proc.terminationStatus == 2 && count > 0) {
                    DispatchQueue.main.async {
                        self?.reload()
                        completion(.success(count))
                    }
                } else {
                    let msg = stderr.isEmpty ? stdout : stderr
                    DispatchQueue.main.async {
                        completion(.failure(NSError(domain: "LiveWallpaperImport", code: Int(proc.terminationStatus), userInfo: [NSLocalizedDescriptionKey: msg])))
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    private final class ProbeResultBox {
        private let lock = NSLock()
        var width = 1920
        var height = 1080
        var fps = 30.0
        var duration = 0.0
        var hasAudio = false

        func update(width: Int, height: Int, fps: Double, duration: Double, hasAudio: Bool) {
            lock.lock()
            self.width = width
            self.height = height
            self.fps = fps
            self.duration = duration
            self.hasAudio = hasAudio
            lock.unlock()
        }

        func snapshot() -> (width: Int, height: Int, fps: Double, duration: Double, hasAudio: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (width, height, fps, duration, hasAudio)
        }
    }

    func probeVideoMetadata(for fileURL: URL) -> (width: Int, height: Int, fps: Double, duration: Double, hasAudio: Bool) {
        let asset = AVURLAsset(url: fileURL)
        let sem = DispatchSemaphore(value: 0)
        let box = ProbeResultBox()

        Task {
            var w = 1920
            var h = 1080
            var f = 30.0
            var durSec = 0.0
            var audio = false
            do {
                let vTracks = try await asset.loadTracks(withMediaType: .video)
                if let track = vTracks.first {
                    let natural = try await track.load(.naturalSize)
                    let transform = try await track.load(.preferredTransform)
                    let transformed = natural.applying(transform)
                    w = max(1, Int(abs(transformed.width).rounded()))
                    h = max(1, Int(abs(transformed.height).rounded()))
                    let rate = try await track.load(.nominalFrameRate)
                    if rate > 0 { f = Double(rate) }
                }
                let aTracks = try await asset.loadTracks(withMediaType: .audio)
                audio = !aTracks.isEmpty
                let dur = try await asset.load(.duration)
                if dur.isNumeric { durSec = max(0, dur.seconds) }
            } catch {
                AppLog.error("Video probe failed for \(fileURL.lastPathComponent): \(error.localizedDescription)")
            }
            box.update(width: w, height: h, fps: f, duration: durSec, hasAudio: audio)
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5.0)
        return box.snapshot()
    }

    private func probeFallbackItem(for fileURL: URL) -> WallpaperItem? {
        let res = probeVideoMetadata(for: fileURL)

        let filename = fileURL.lastPathComponent
        let digest = Insecure.SHA1.hash(data: Data(filename.utf8))
        let id = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return WallpaperItem(
            id: id,
            filename: filename,
            title: fileURL.deletingPathExtension().lastPathComponent,
            width: res.width,
            height: res.height,
            fps: res.fps,
            duration: res.duration,
            codec: nil,
            codecTag: nil,
            hasAudio: res.hasAudio,
            isPortrait: res.height > res.width,
            source: fileURL.path
        )
    }
}
