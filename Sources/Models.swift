import Foundation

struct WallpaperItem: Codable, Equatable, Hashable {
    let id: String
    let filename: String
    let title: String
    let width: Int
    let height: Int
    let fps: Double
    let duration: Double
    let codec: String?
    let codecTag: String?
    let hasAudio: Bool
    let isPortrait: Bool
    let source: String?
    let originalFps: Double?

    init(
        id: String,
        filename: String,
        title: String,
        width: Int,
        height: Int,
        fps: Double,
        duration: Double,
        codec: String?,
        codecTag: String?,
        hasAudio: Bool,
        isPortrait: Bool,
        source: String?,
        originalFps: Double? = nil
    ) {
        self.id = id
        self.filename = filename
        self.title = title
        self.width = width
        self.height = height
        self.fps = fps
        self.duration = duration
        self.codec = codec
        self.codecTag = codecTag
        self.hasAudio = hasAudio
        self.isPortrait = isPortrait
        self.source = source
        self.originalFps = originalFps
    }

    var isInterpolated: Bool {
        originalFps != nil
    }

    var resolutionText: String {
        "\(width)×\(height)"
    }

    var displayLabel: String {
        let prefix = isPortrait ? "[竖屏] " : ""
        return "\(prefix)\(title) (\(resolutionText))"
    }

    func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent(filename)
    }
}

struct ManifestDocument: Codable {
    let version: Int
    let items: [WallpaperItem]
}

enum MultiDisplayMode: String, Codable {
    case synced
    case independent
}

enum ScaleMode: String, Codable {
    case smartBlurPortrait
    case aspectFill
    case aspectFitBlur
}

enum RotationOrder: String, Codable {
    case shuffle
    case sequential
}

final class SettingsStore {
    private enum Keys {
        static let rotationIntervalMinutes = "rotationIntervalMinutes"
        static let rotationOrder = "rotationOrder"
        static let multiDisplayMode = "multiDisplayMode"
        static let scaleMode = "scaleMode"
        static let isMuted = "isMuted"
        static let volume = "volume"
        static let pauseOnFullscreen = "pauseOnFullscreen"
        static let pauseOnLowPower = "pauseOnLowPower"
        static let isManuallyPaused = "isManuallyPaused"
        static let disabledWallpaperIDs = "disabledWallpaperIDs"
        static let disabledScreenIDs = "disabledScreenIDs"
        static let pinnedWallpaperByScreen = "pinnedWallpaperByScreen"
        static let lastWallpaperID = "lastWallpaperID"
        static let syncStaticBackdrop = "syncStaticBackdrop"
        static let originalDesktopBackdrops = "originalDesktopBackdrops"
        static let sharpness = "sharpness"
        static let syncLockScreenAerial = "syncLockScreenAerial"
        static let interpolationTargetFPS = "interpolationTargetFPS"
    }

    static let openMainWindowNotification = Notification.Name("com.raphael.livewallpaper.openMainWindow")
    static let launchAgentLabel = "com.raphael.livewallpaper"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var rotationIntervalMinutes: Int {
        get {
            if defaults.object(forKey: Keys.rotationIntervalMinutes) == nil { return 15 }
            return defaults.integer(forKey: Keys.rotationIntervalMinutes)
        }
        set { defaults.set(newValue, forKey: Keys.rotationIntervalMinutes) }
    }

    var rotationOrder: RotationOrder {
        get {
            guard let raw = defaults.string(forKey: Keys.rotationOrder),
                  let val = RotationOrder(rawValue: raw) else { return .shuffle }
            return val
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.rotationOrder) }
    }

    var multiDisplayMode: MultiDisplayMode {
        get {
            guard let raw = defaults.string(forKey: Keys.multiDisplayMode),
                  let val = MultiDisplayMode(rawValue: raw) else { return .synced }
            return val
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.multiDisplayMode) }
    }

    var scaleMode: ScaleMode {
        get {
            guard let raw = defaults.string(forKey: Keys.scaleMode),
                  let val = ScaleMode(rawValue: raw) else { return .smartBlurPortrait }
            return val
        }
        set { defaults.set(newValue.rawValue, forKey: Keys.scaleMode) }
    }

    var isMuted: Bool {
        get {
            if defaults.object(forKey: Keys.isMuted) == nil { return true }
            return defaults.bool(forKey: Keys.isMuted)
        }
        set { defaults.set(newValue, forKey: Keys.isMuted) }
    }

    var volume: Float {
        get {
            if defaults.object(forKey: Keys.volume) == nil { return 0.3 }
            return defaults.float(forKey: Keys.volume)
        }
        set { defaults.set(max(0, min(1, newValue)), forKey: Keys.volume) }
    }

    var pauseOnFullscreen: Bool {
        get {
            if defaults.object(forKey: Keys.pauseOnFullscreen) == nil { return true }
            return defaults.bool(forKey: Keys.pauseOnFullscreen)
        }
        set { defaults.set(newValue, forKey: Keys.pauseOnFullscreen) }
    }

    var pauseOnLowPower: Bool {
        get {
            if defaults.object(forKey: Keys.pauseOnLowPower) == nil { return true }
            return defaults.bool(forKey: Keys.pauseOnLowPower)
        }
        set { defaults.set(newValue, forKey: Keys.pauseOnLowPower) }
    }

    var isManuallyPaused: Bool {
        get { defaults.bool(forKey: Keys.isManuallyPaused) }
        set { defaults.set(newValue, forKey: Keys.isManuallyPaused) }
    }

    var disabledWallpaperIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Keys.disabledWallpaperIDs) ?? []) }
        set { defaults.set(Array(newValue), forKey: Keys.disabledWallpaperIDs) }
    }

    var disabledScreenIDs: Set<String> {
        get { Set(defaults.stringArray(forKey: Keys.disabledScreenIDs) ?? []) }
        set { defaults.set(Array(newValue), forKey: Keys.disabledScreenIDs) }
    }

    var pinnedWallpaperByScreen: [String: String] {
        get { (defaults.dictionary(forKey: Keys.pinnedWallpaperByScreen) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Keys.pinnedWallpaperByScreen) }
    }

    var lastWallpaperID: String? {
        get { defaults.string(forKey: Keys.lastWallpaperID) }
        set { defaults.set(newValue, forKey: Keys.lastWallpaperID) }
    }

    var syncStaticBackdrop: Bool {
        get {
            if defaults.object(forKey: Keys.syncStaticBackdrop) == nil { return true }
            return defaults.bool(forKey: Keys.syncStaticBackdrop)
        }
        set { defaults.set(newValue, forKey: Keys.syncStaticBackdrop) }
    }

    var originalDesktopBackdrops: [String: String] {
        get { (defaults.dictionary(forKey: Keys.originalDesktopBackdrops) as? [String: String]) ?? [:] }
        set { defaults.set(newValue, forKey: Keys.originalDesktopBackdrops) }
    }

    var sharpness: Float {
        get {
            if defaults.object(forKey: Keys.sharpness) == nil { return 0.0 }
            return max(0.0, min(1.0, defaults.float(forKey: Keys.sharpness)))
        }
        set { defaults.set(max(0.0, min(1.0, newValue)), forKey: Keys.sharpness) }
    }

    var syncLockScreenAerial: Bool {
        get {
            if defaults.object(forKey: Keys.syncLockScreenAerial) == nil { return true }
            return defaults.bool(forKey: Keys.syncLockScreenAerial)
        }
        set { defaults.set(newValue, forKey: Keys.syncLockScreenAerial) }
    }

    var interpolationTargetFPS: Int {
        get {
            let stored = defaults.integer(forKey: Keys.interpolationTargetFPS)
            return stored == 120 ? 120 : 60
        }
        set {
            defaults.set(newValue == 120 ? 120 : 60, forKey: Keys.interpolationTargetFPS)
        }
    }
}

enum LaunchAgentManager {
    private static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(SettingsStore.launchAgentLabel).plist")
    }

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: plistURL.path)
    }

    static func setEnabled(_ enabled: Bool) {
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let execPath = Bundle.main.executablePath
                ?? "/Applications/LiveWallpaper.app/Contents/MacOS/LiveWallpaper"
            let logPath = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Logs/LiveWallpaper.log").path
            let plist: [String: Any] = [
                "Label": SettingsStore.launchAgentLabel,
                "ProgramArguments": [execPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "StandardOutPath": logPath,
                "StandardErrorPath": logPath
            ]
            if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                try? data.write(to: plistURL)
            }
        } else {
            try? FileManager.default.removeItem(at: plistURL)
        }
    }
}

enum AppLog {
    private static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/LiveWallpaper.log")
    private static let queue = DispatchQueue(label: "com.raphael.livewallpaper.log")
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func info(_ message: String) {
        write("INFO", message)
    }

    static func error(_ message: String) {
        write("ERROR", message)
    }

    private static func write(_ level: String, _ message: String) {
        let line = "[\(formatter.string(from: Date()))] [\(level)] \(message)\n"
        queue.async {
            let dir = logURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let data = line.data(using: .utf8) else { return }
            if FileManager.default.fileExists(atPath: logURL.path),
               let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL)
            }
        }
    }
}
