import Cocoa
import CoreGraphics

final class PowerAndActivityMonitor {
    private let settings: SettingsStore
    private weak var screenManager: ScreenManager?

    private var isScreenLocked = false
    private var isScreenAsleep = false
    private var isSystemAsleep = false
    private var isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var obscuredScreenKeys: Set<String> = []
    private var lastReportedSystemPaused: Bool?
    private var lastReportedObscured: Set<String>?
    private var pollTimer: Timer?
    private var evalGeneration: UInt64 = 0
    private let windowCheckQueue = DispatchQueue(label: "com.raphael.livewallpaper.windowcheck", qos: .utility)

    private static let ignoredOwners: Set<String> = [
        "Dock",
        "Window Server",
        "SystemUIServer",
        "ControlCenter",
        "Finder",
        "Wallpaper",
        "LiveWallpaper",
        "NotificationCenter",
        "Spotlight"
    ]

    init(settings: SettingsStore, screenManager: ScreenManager) {
        self.settings = settings
        self.screenManager = screenManager
    }

    deinit {
        stop()
    }

    func start() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleScreenLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(handleScreenUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)

        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(self, selector: #selector(handleScreensDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        wnc.addObserver(self, selector: #selector(handleScreensDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        wnc.addObserver(self, selector: #selector(handleSystemWillSleep), name: NSWorkspace.willSleepNotification, object: nil)
        wnc.addObserver(self, selector: #selector(handleSystemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        wnc.addObserver(self, selector: #selector(handleSpaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handlePowerStateChanged),
            name: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil
        )

        updatePollTimerState()
        evaluateAndNotify()
    }

    func stop() {
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func refreshNow() {
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleScreenLocked() {
        isScreenLocked = true
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleScreenUnlocked() {
        isScreenLocked = false
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleScreensDidSleep() {
        isScreenAsleep = true
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleScreensDidWake() {
        isScreenAsleep = false
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleSystemWillSleep() {
        isSystemAsleep = true
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleSystemDidWake() {
        isSystemAsleep = false
        updatePollTimerState()
        evaluateAndNotify()
    }

    @objc private func handleSpaceChanged() {
        evaluateAndNotify()
    }

    @objc private func handlePowerStateChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
            self.updatePollTimerState()
            self.evaluateAndNotify()
        }
    }

    private func updatePollTimerState() {
        let shouldPoll = !isScreenLocked && !isScreenAsleep && !isSystemAsleep && settings.pauseOnFullscreen
        if shouldPoll {
            if pollTimer == nil {
                let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                    self?.evaluateAndNotify()
                }
                RunLoop.main.add(timer, forMode: .common)
                pollTimer = timer
            }
        } else {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    private func evaluateAndNotify() {
        guard let manager = screenManager else { return }
        let autoFullscreenPause = settings.pauseOnFullscreen
        let lowPowerPause = settings.pauseOnLowPower && isLowPowerMode
        let systemPaused = isScreenAsleep || isSystemAsleep || isScreenLocked || lowPowerPause

        evalGeneration &+= 1
        let currentGen = evalGeneration

        if !autoFullscreenPause || systemPaused {
            reportState(systemPaused: systemPaused, obscured: [], manager: manager)
            return
        }

        let screens = manager.connectedScreens()
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first else {
            reportState(systemPaused: systemPaused, obscured: [], manager: manager)
            return
        }
        let screenFrames = screens.map { ($0.key, $0.frame) }
        let primaryHeight = primary.frame.height

        windowCheckQueue.async { [weak self] in
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
                return
            }
            let obscured = Self.detectObscuredScreens(
                screenFrames: screenFrames,
                primaryHeight: primaryHeight,
                windowList: list
            )
            DispatchQueue.main.async {
                guard let self = self, currentGen == self.evalGeneration, let mgr = self.screenManager else { return }
                self.reportState(systemPaused: systemPaused, obscured: obscured, manager: mgr)
            }
        }
    }

    private func reportState(systemPaused: Bool, obscured: Set<String>, manager: ScreenManager) {
        obscuredScreenKeys = obscured
        if lastReportedSystemPaused != systemPaused || lastReportedObscured != obscured {
            lastReportedSystemPaused = systemPaused
            lastReportedObscured = obscured
            manager.updatePauseState(systemPaused: systemPaused, obscuredScreenKeys: obscured)
        }
    }

    static func detectObscuredScreens(
        screenFrames: [(String, CGRect)],
        primaryHeight: CGFloat,
        windowList: [[String: Any]]
    ) -> Set<String> {
        guard !screenFrames.isEmpty else { return [] }

        var screenCGRects: [(String, CGRect)] = []
        for (key, f) in screenFrames {
            let cgY = primaryHeight - f.origin.y - f.height
            screenCGRects.append((key, CGRect(x: f.origin.x, y: cgY, width: f.width, height: f.height)))
        }

        var obscured: Set<String> = []
        for win in windowList {
            let layer = (win[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 { continue }
            let alpha = (win[kCGWindowAlpha as String] as? Double) ?? 1.0
            if alpha <= 0.05 { continue }
            let owner = (win[kCGWindowOwnerName as String] as? String) ?? ""
            if ignoredOwners.contains(owner) { continue }

            guard let boundsDict = win[kCGWindowBounds as String] as? NSDictionary,
                  let winRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            for (key, sRect) in screenCGRects {
                if obscured.contains(key) { continue }
                let inter = sRect.intersection(winRect)
                if inter.isNull { continue }
                let screenArea = sRect.width * sRect.height
                let interArea = inter.width * inter.height
                if screenArea > 0 && (interArea / screenArea) >= 0.95 {
                    obscured.insert(key)
                }
            }
            if obscured.count == screenCGRects.count { break }
        }
        return obscured
    }
}
