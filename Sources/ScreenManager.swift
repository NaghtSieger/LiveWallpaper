import Cocoa
import CoreGraphics

struct ScreenInfo {
    let key: String
    let displayID: CGDirectDisplayID
    let displayUUID: String
    let displayName: String
    let frame: NSRect
    let isMain: Bool
    let screen: NSScreen
}

struct RotationHistory {
    private(set) var items: [String] = []
    private(set) var index: Int = -1
    let maxEntries: Int

    init(maxEntries: Int = 50) {
        self.maxEntries = maxEntries
    }

    mutating func record(_ id: String) {
        if index >= 0 && index < items.count && items[index] == id {
            return
        }
        if index < items.count - 1 {
            items.removeSubrange((index + 1)..<items.count)
        }
        items.append(id)
        if items.count > maxEntries {
            items.removeFirst(items.count - maxEntries)
        }
        index = items.count - 1
    }

    mutating func popPrevious(validIDs: Set<String>) -> String? {
        while index > 0 {
            index -= 1
            let candidate = items[index]
            if validIDs.contains(candidate) {
                return candidate
            }
        }
        return nil
    }
}

final class ScreenManager {
    let library: WallpaperLibrary
    let settings: SettingsStore
    let backdropSyncer: StaticBackdropSyncer
    let lockScreenSyncer: LockScreenAerialSyncer

    private var windowsByScreen: [String: DesktopVideoWindow] = [:]
    private var syncedSource: PlaybackSource?
    private var independentSources: [String: PlaybackSource] = [:]
    private var pinnedSources: [String: PlaybackSource] = [:]
    private var retiringSources: [ObjectIdentifier: PlaybackSource] = [:]

    private var syncedHistory = RotationHistory()
    private var independentHistory: [String: RotationHistory] = [:]

    private var rotationTimer: Timer?
    private var screenChangeWorkItem: DispatchWorkItem?
    private var lockScreenSyncWorkItem: DispatchWorkItem?

    private var systemPaused = false
    private var obscuredScreenKeys: Set<String> = []

    var onStateChanged: (() -> Void)?

    init(library: WallpaperLibrary, settings: SettingsStore) {
        self.library = library
        self.settings = settings
        self.backdropSyncer = StaticBackdropSyncer(libraryDir: library.libraryDir, settings: settings)
        self.lockScreenSyncer = LockScreenAerialSyncer(libraryDir: library.libraryDir, settings: settings)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleScreenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleActiveSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        rotationTimer?.invalidate()
        screenChangeWorkItem?.cancel()
        lockScreenSyncWorkItem?.cancel()
    }

    func start() {
        rebuildAll(animated: false)
        rescheduleRotationTimer()
    }

    func connectedScreens() -> [ScreenInfo] {
        let primaryScreen = NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main
        var infos: [ScreenInfo] = []
        for screen in NSScreen.screens {
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                continue
            }
            let displayID = CGDirectDisplayID(num.uint32Value)
            let displayUUID: String
            if let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayID) {
                displayUUID = CFUUIDCreateString(nil, cfUUID.takeRetainedValue()) as String
            } else {
                displayUUID = "display-\(displayID)"
            }
            let isMain = (screen == primaryScreen)
            let width = Int(screen.frame.width.rounded())
            let height = Int(screen.frame.height.rounded())
            let baseName = screen.localizedName
            let label = isMain ? "主屏 · \(baseName) (\(width)×\(height))" : "\(baseName) (\(width)×\(height))"
            infos.append(ScreenInfo(
                key: "display-\(displayID)",
                displayID: displayID,
                displayUUID: displayUUID,
                displayName: label,
                frame: screen.frame,
                isMain: isMain,
                screen: screen
            ))
        }
        return infos
    }

    func enabledWallpapers() -> [WallpaperItem] {
        let disabled = settings.disabledWallpaperIDs
        let enabled = library.items.filter { !disabled.contains($0.id) }
        return enabled.isEmpty ? library.items : enabled
    }

    func currentSyncedItem() -> WallpaperItem? {
        syncedSource?.item
    }

    func currentItem(for screenKey: String) -> WallpaperItem? {
        if let pinned = pinnedSources[screenKey] {
            return pinned.item
        }
        switch settings.multiDisplayMode {
        case .synced:
            return syncedSource?.item
        case .independent:
            return independentSources[screenKey]?.item
        }
    }

    func isEffectivelyPaused(for screenKey: String? = nil) -> Bool {
        if settings.isManuallyPaused || systemPaused {
            return true
        }
        if let key = screenKey {
            return obscuredScreenKeys.contains(key)
        }
        return false
    }

    func nextWallpaper() {
        advanceRotation(direction: 1)
    }

    func previousWallpaper() {
        advanceRotation(direction: -1)
    }

    func selectWallpaper(_ item: WallpaperItem) {
        selectWallpaper(item, forScreenKey: nil)
    }

    func selectWallpaper(_ item: WallpaperItem, forScreenKey screenKey: String?) {
        if let screenKey = screenKey {
            setPinnedWallpaper(item.id, for: screenKey)
            return
        }

        let screens = connectedScreens()
        if settings.multiDisplayMode == .synced {
            let source = makeSource(for: item)
            let oldSource = syncedSource
            syncedSource = source
            settings.lastWallpaperID = item.id
            syncedHistory.record(item.id)
            attachSyncedSource(source, screens: screens, animated: true, oldSources: oldSource.map { [$0] } ?? [])
        } else {
            for info in screens where !settings.disabledScreenIDs.contains(info.key) && settings.pinnedWallpaperByScreen[info.key] == nil {
                let source = makeSource(for: item)
                let oldSource = independentSources[info.key]
                independentSources[info.key] = source
                var hist = independentHistory[info.key] ?? RotationHistory()
                hist.record(item.id)
                independentHistory[info.key] = hist
                attachSource(source, to: info, animated: true, oldSource: oldSource)
            }
        }
        applyPlayPauseState()
        rescheduleRotationTimer()
        onStateChanged?()
    }

    func setSyncStaticBackdrop(_ enabled: Bool) {
        settings.syncStaticBackdrop = enabled
        if enabled && !settings.syncLockScreenAerial {
            syncAllCurrentBackdrops()
        }
        onStateChanged?()
    }

    @discardableResult
    func restoreOriginalBackdrops() -> Int {
        settings.syncStaticBackdrop = false
        let count = backdropSyncer.restoreOriginalBackdrops(screens: connectedScreens())
        onStateChanged?()
        return count
    }

    func setSyncLockScreenAerial(_ enabled: Bool) {
        settings.syncLockScreenAerial = enabled
        if enabled {
            syncCurrentLockScreen()
        } else {
            lockScreenSyncer.restoreOriginalLockScreen { [weak self] _ in
                guard let self = self else { return }
                if self.settings.syncStaticBackdrop {
                    self.syncAllCurrentBackdrops()
                }
                self.onStateChanged?()
            }
        }
        onStateChanged?()
    }

    func restoreOriginalLockScreen(completion: @escaping (Bool) -> Void) {
        settings.syncLockScreenAerial = false
        onStateChanged?()
        lockScreenSyncer.restoreOriginalLockScreen { [weak self] ok in
            guard let self = self else {
                completion(ok)
                return
            }
            if self.settings.syncStaticBackdrop {
                self.syncAllCurrentBackdrops()
            }
            self.onStateChanged?()
            completion(ok)
        }
    }

    func setSharpness(_ value: Float) {
        settings.sharpness = value
        let enableOutput = value > 0.001
        syncedSource?.setVideoOutputEnabled(enableOutput)
        for src in independentSources.values { src.setVideoOutputEnabled(enableOutput) }
        for src in pinnedSources.values { src.setVideoOutputEnabled(enableOutput) }
        for win in windowsByScreen.values {
            win.updateSharpness(value)
        }
        onStateChanged?()
    }

    func removeWallpaper(_ item: WallpaperItem) throws {
        var disabled = settings.disabledWallpaperIDs
        disabled.remove(item.id)
        settings.disabledWallpaperIDs = disabled

        var pinned = settings.pinnedWallpaperByScreen
        for (key, wpID) in pinned where wpID == item.id {
            pinned.removeValue(forKey: key)
        }
        settings.pinnedWallpaperByScreen = pinned

        if settings.lastWallpaperID == item.id {
            settings.lastWallpaperID = nil
        }

        if syncedSource?.item.id == item.id {
            syncedSource?.stop()
            syncedSource = nil
        }
        for (key, src) in independentSources where src.item.id == item.id {
            src.stop()
            independentSources.removeValue(forKey: key)
        }
        for (key, src) in pinnedSources where src.item.id == item.id {
            src.stop()
            pinnedSources.removeValue(forKey: key)
        }

        backdropSyncer.removeCachedImages(for: item.id)
        lockScreenSyncer.removeCachedAerial(for: item.id)
        _ = try library.trashWallpaper(item)
        rebuildAll(animated: true)
        rescheduleRotationTimer()
        onStateChanged?()
    }

    func reloadWallpaperIfActive(_ item: WallpaperItem) {
        backdropSyncer.removeCachedImages(for: item.id)
        lockScreenSyncer.removeCachedAerial(for: item.id)

        let screens = connectedScreens()
        let screenByKey = Dictionary(uniqueKeysWithValues: screens.map { ($0.key, $0) })
        let disabledScreens = settings.disabledScreenIDs
        let pinnedMap = settings.pinnedWallpaperByScreen
        var changed = false

        if syncedSource?.item.id == item.id {
            let oldSynced = syncedSource
            let newSource = makeSource(for: item)
            syncedSource = newSource
            let unpinnedScreens = screens.filter {
                !disabledScreens.contains($0.key) && pinnedMap[$0.key] == nil
            }
            attachSyncedSource(newSource, screens: unpinnedScreens, animated: false, oldSources: oldSynced.map { [$0] } ?? [])
            changed = true
        }

        for (key, src) in independentSources where src.item.id == item.id {
            guard let info = screenByKey[key] else { continue }
            let newSource = makeSource(for: item)
            independentSources[key] = newSource
            attachSource(newSource, to: info, animated: false, oldSource: src)
            changed = true
        }

        for (key, src) in pinnedSources where src.item.id == item.id {
            guard let info = screenByKey[key] else { continue }
            let newSource = makeSource(for: item)
            pinnedSources[key] = newSource
            attachSource(newSource, to: info, animated: false, oldSource: src)
            changed = true
        }

        if changed {
            applyPlayPauseState()
            syncCurrentLockScreen()
        }
        onStateChanged?()
    }

    func setMultiDisplayMode(_ mode: MultiDisplayMode) {
        guard settings.multiDisplayMode != mode else { return }
        settings.multiDisplayMode = mode
        rebuildAll(animated: true)
        rescheduleRotationTimer()
        onStateChanged?()
    }

    func setScaleMode(_ mode: ScaleMode) {
        settings.scaleMode = mode
        for win in windowsByScreen.values {
            win.updateScaleMode(mode)
        }
        onStateChanged?()
    }

    func setRotationInterval(minutes: Int) {
        settings.rotationIntervalMinutes = minutes
        rescheduleRotationTimer()
        onStateChanged?()
    }

    func setRotationOrder(_ order: RotationOrder) {
        settings.rotationOrder = order
        onStateChanged?()
    }

    func setMuted(_ muted: Bool) {
        settings.isMuted = muted
        applyAudioToAllSources()
        onStateChanged?()
    }

    func setVolume(_ volume: Float) {
        settings.volume = volume
        if volume > 0 && settings.isMuted {
            settings.isMuted = false
        }
        applyAudioToAllSources()
        onStateChanged?()
    }

    func toggleManualPause() {
        settings.isManuallyPaused.toggle()
        applyPlayPauseState()
        onStateChanged?()
    }

    func toggleScreenEnabled(_ screenKey: String) {
        var disabled = settings.disabledScreenIDs
        if disabled.contains(screenKey) {
            disabled.remove(screenKey)
        } else {
            disabled.insert(screenKey)
        }
        settings.disabledScreenIDs = disabled
        rebuildAll(animated: true)
        onStateChanged?()
    }

    func setPinnedWallpaper(_ wallpaperID: String?, for screenKey: String) {
        var pinned = settings.pinnedWallpaperByScreen
        if let wallpaperID = wallpaperID {
            pinned[screenKey] = wallpaperID
            var disabledScreens = settings.disabledScreenIDs
            disabledScreens.remove(screenKey)
            settings.disabledScreenIDs = disabledScreens
        } else {
            pinned.removeValue(forKey: screenKey)
        }
        settings.pinnedWallpaperByScreen = pinned
        rebuildAll(animated: true)
        onStateChanged?()
    }

    func toggleWallpaperInRotation(_ wallpaperID: String) {
        var disabled = settings.disabledWallpaperIDs
        if disabled.contains(wallpaperID) {
            disabled.remove(wallpaperID)
        } else {
            let remaining = library.items.filter { !disabled.contains($0.id) && $0.id != wallpaperID }
            if !remaining.isEmpty {
                disabled.insert(wallpaperID)
            }
        }
        settings.disabledWallpaperIDs = disabled
        onStateChanged?()
    }

    func reloadLibraryAndSync() {
        library.reload()
        rebuildAll(animated: false)
        rescheduleRotationTimer()
        onStateChanged?()
    }

    func updatePauseState(systemPaused: Bool, obscuredScreenKeys: Set<String>) {
        guard self.systemPaused != systemPaused || self.obscuredScreenKeys != obscuredScreenKeys else {
            return
        }
        self.systemPaused = systemPaused
        self.obscuredScreenKeys = obscuredScreenKeys
        applyPlayPauseState()
        onStateChanged?()
    }

    // MARK: - Testable Rotation Selection

    static func selectNextItem(
        currentID: String?,
        excluding excludedIDs: Set<String>,
        pool: [WallpaperItem],
        order: RotationOrder
    ) -> WallpaperItem {
        if order == .sequential {
            if let currentID = currentID, let idx = pool.firstIndex(where: { $0.id == currentID }) {
                for step in 1...pool.count {
                    let candidate = pool[(idx + step) % pool.count]
                    if !excludedIDs.contains(candidate.id) || pool.count == 1 {
                        return candidate
                    }
                }
            }
            let candidates = pool.filter { !excludedIDs.contains($0.id) }
            return candidates.first ?? pool[0]
        } else {
            let candidates = pool.filter { !excludedIDs.contains($0.id) }
            let sourcePool = candidates.isEmpty ? pool : candidates
            return sourcePool.randomElement() ?? pool[0]
        }
    }

    // MARK: - Private Implementation

    @objc private func handleScreenParametersChanged() {
        screenChangeWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.rebuildAll(animated: false)
            self?.onStateChanged?()
        }
        screenChangeWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }

    @objc private func handleActiveSpaceChanged() {
        for win in windowsByScreen.values {
            win.orderFrontRegardless()
        }
        if !settings.syncLockScreenAerial && settings.syncStaticBackdrop {
            syncAllCurrentBackdrops()
        }
    }

    private func syncAllCurrentBackdrops() {
        if settings.syncLockScreenAerial {
            syncCurrentLockScreen()
            return
        }
        guard settings.syncStaticBackdrop else { return }
        let disabled = settings.disabledScreenIDs
        for info in connectedScreens() where !disabled.contains(info.key) {
            if let item = currentItem(for: info.key) {
                backdropSyncer.syncBackdrop(item: item, videoURL: library.url(for: item), for: info)
            }
        }
    }

    private func syncCurrentLockScreen() {
        guard settings.syncLockScreenAerial else { return }
        lockScreenSyncWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.performSyncCurrentLockScreen()
        }
        lockScreenSyncWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func performSyncCurrentLockScreen() {
        guard settings.syncLockScreenAerial else { return }
        let disabled = settings.disabledScreenIDs
        let assignments: [DisplayLockScreenAssignment] = connectedScreens().compactMap { info in
            guard !disabled.contains(info.key),
                  let item = currentItem(for: info.key) else {
                return nil
            }
            return DisplayLockScreenAssignment(
                displayUUID: info.displayUUID,
                isMain: info.isMain,
                item: item,
                videoURL: library.url(for: item)
            )
        }
        if !assignments.isEmpty {
            lockScreenSyncer.syncLockScreen(assignments: assignments)
        }
    }

    private func rescheduleRotationTimer() {
        rotationTimer?.invalidate()
        rotationTimer = nil
        let mins = settings.rotationIntervalMinutes
        guard mins > 0 else { return }
        let timer = Timer(timeInterval: TimeInterval(mins * 60), repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard !self.settings.isManuallyPaused && !self.systemPaused else { return }
            let disabled = self.settings.disabledScreenIDs
            let pinnedMap = self.settings.pinnedWallpaperByScreen
            let hasVisibleRotatableScreen = self.connectedScreens().contains {
                !disabled.contains($0.key) &&
                pinnedMap[$0.key] == nil &&
                !self.obscuredScreenKeys.contains($0.key)
            }
            guard hasVisibleRotatableScreen else { return }
            self.advanceRotation(direction: 1)
        }
        RunLoop.main.add(timer, forMode: .common)
        rotationTimer = timer
    }

    private func rebuildAll(animated: Bool) {
        let screens = connectedScreens()
        let activeKeys = Set(screens.map { $0.key })
        let disabledScreens = settings.disabledScreenIDs

        // Remove windows & sources for disconnected or disabled screens
        for (key, win) in windowsByScreen where !activeKeys.contains(key) || disabledScreens.contains(key) {
            win.clear()
            win.orderOut(nil)
            windowsByScreen.removeValue(forKey: key)
            pinnedSources.removeValue(forKey: key)?.stop()
            independentSources.removeValue(forKey: key)?.stop()
        }

        let pool = enabledWallpapers()
        guard !pool.isEmpty else {
            syncedSource?.stop()
            syncedSource = nil
            return
        }

        // Ensure windows exist and match current frames
        for info in screens where !disabledScreens.contains(info.key) {
            let win: DesktopVideoWindow
            if let existing = windowsByScreen[info.key] {
                win = existing
                if win.frame != info.frame {
                    win.setFrame(info.frame, display: true)
                }
            } else {
                win = DesktopVideoWindow(screen: info.screen)
                windowsByScreen[info.key] = win
            }
            win.orderFrontRegardless()
        }

        // Handle pinned screens first
        let pinnedMap = settings.pinnedWallpaperByScreen
        for info in screens where !disabledScreens.contains(info.key) {
            if let pinnedID = pinnedMap[info.key], let item = library.item(withID: pinnedID) {
                independentSources.removeValue(forKey: info.key)?.stop()
                if pinnedSources[info.key]?.item.id != item.id {
                    let old = pinnedSources[info.key]
                    let src = makeSource(for: item)
                    pinnedSources[info.key] = src
                    attachSource(src, to: info, animated: animated, oldSource: old)
                } else if let src = pinnedSources[info.key], windowsByScreen[info.key]?.currentSource !== src {
                    attachSource(src, to: info, animated: animated, oldSource: nil)
                }
            } else {
                pinnedSources.removeValue(forKey: info.key)?.stop()
            }
        }

        // Unpinned enabled screens
        let unpinnedScreens = screens.filter {
            !disabledScreens.contains($0.key) && pinnedMap[$0.key] == nil
        }

        switch settings.multiDisplayMode {
        case .synced:
            let oldIndependent = Array(independentSources.values)
            independentSources.removeAll()

            let targetSource: PlaybackSource
            var oldSources = oldIndependent
            if let existing = syncedSource, pool.contains(where: { $0.id == existing.item.id }) {
                targetSource = existing
            } else {
                let chosen = pool.first(where: { $0.id == settings.lastWallpaperID })
                    ?? Self.selectNextItem(currentID: nil, excluding: [], pool: pool, order: settings.rotationOrder)
                let src = makeSource(for: chosen)
                if let oldSynced = syncedSource {
                    oldSources.append(oldSynced)
                }
                syncedSource = src
                settings.lastWallpaperID = chosen.id
                syncedHistory.record(chosen.id)
                targetSource = src
            }
            attachSyncedSource(targetSource, screens: unpinnedScreens, animated: animated, oldSources: oldSources)

        case .independent:
            let oldSynced = syncedSource
            syncedSource = nil

            if let oldSynced = oldSynced {
                retiringSources[ObjectIdentifier(oldSynced)] = oldSynced
            }
            let transitionGroup = DispatchGroup()

            var usedIDs: Set<String> = Set(pinnedSources.values.map { $0.item.id })
            for info in unpinnedScreens {
                if let existing = independentSources[info.key], pool.contains(where: { $0.id == existing.item.id }) {
                    usedIDs.insert(existing.item.id)
                    if !settings.syncLockScreenAerial {
                        backdropSyncer.syncBackdrop(item: existing.item, videoURL: library.url(for: existing.item), for: info)
                    }
                    if windowsByScreen[info.key]?.currentSource !== existing {
                        guard let win = windowsByScreen[info.key] else { continue }
                        transitionGroup.enter()
                        win.display(
                            source: existing,
                            scaleMode: settings.scaleMode,
                            sharpness: settings.sharpness,
                            active: !isEffectivelyPaused(for: info.key),
                            animated: animated
                        ) {
                            transitionGroup.leave()
                        }
                    }
                } else {
                    let oldIndep = independentSources[info.key]
                    let chosen = Self.selectNextItem(currentID: nil, excluding: usedIDs, pool: pool, order: settings.rotationOrder)
                    usedIDs.insert(chosen.id)
                    let src = makeSource(for: chosen)
                    independentSources[info.key] = src
                    var hist = independentHistory[info.key] ?? RotationHistory()
                    hist.record(chosen.id)
                    independentHistory[info.key] = hist
                    if !settings.syncLockScreenAerial {
                        backdropSyncer.syncBackdrop(item: chosen, videoURL: library.url(for: chosen), for: info)
                    }

                    guard let win = windowsByScreen[info.key] else {
                        oldIndep?.stop()
                        continue
                    }
                    if let oldIndep = oldIndep {
                        retiringSources[ObjectIdentifier(oldIndep)] = oldIndep
                    }
                    transitionGroup.enter()
                    win.display(
                        source: src,
                        scaleMode: settings.scaleMode,
                        sharpness: settings.sharpness,
                        active: !isEffectivelyPaused(for: info.key),
                        animated: animated
                    ) { [weak self] in
                        if let oldIndep = oldIndep {
                            self?.retiringSources.removeValue(forKey: ObjectIdentifier(oldIndep))
                            oldIndep.stop()
                        }
                        transitionGroup.leave()
                    }
                }
            }

            transitionGroup.notify(queue: .main) { [weak self] in
                if let oldSynced = oldSynced {
                    self?.retiringSources.removeValue(forKey: ObjectIdentifier(oldSynced))
                    oldSynced.stop()
                }
            }
            syncCurrentLockScreen()
        }

        applyPlayPauseState()
        syncCurrentLockScreen()
    }

    private func advanceRotation(direction: Int) {
        let pool = enabledWallpapers()
        guard !pool.isEmpty else { return }
        let validIDs = Set(pool.map { $0.id })
        let screens = connectedScreens()
        let disabledScreens = settings.disabledScreenIDs
        let pinnedMap = settings.pinnedWallpaperByScreen
        let unpinnedScreens = screens.filter {
            !disabledScreens.contains($0.key) && pinnedMap[$0.key] == nil
        }
        guard !unpinnedScreens.isEmpty else { return }

        switch settings.multiDisplayMode {
        case .synced:
            let currentID = syncedSource?.item.id
            let targetItem: WallpaperItem
            if direction < 0,
               let prevID = syncedHistory.popPrevious(validIDs: validIDs),
               let prev = pool.first(where: { $0.id == prevID }) {
                targetItem = prev
            } else {
                targetItem = Self.selectNextItem(
                    currentID: currentID,
                    excluding: currentID.map { [$0] } ?? [],
                    pool: pool,
                    order: settings.rotationOrder
                )
                syncedHistory.record(targetItem.id)
            }
            let newSource = makeSource(for: targetItem)
            let oldSource = syncedSource
            syncedSource = newSource
            settings.lastWallpaperID = targetItem.id
            attachSyncedSource(newSource, screens: unpinnedScreens, animated: true, oldSources: oldSource.map { [$0] } ?? [])

        case .independent:
            var usedIDs: Set<String> = Set(pinnedSources.values.map { $0.item.id })
            for info in unpinnedScreens {
                let currentID = independentSources[info.key]?.item.id
                let targetItem: WallpaperItem
                var hist = independentHistory[info.key] ?? RotationHistory()
                if direction < 0,
                   let prevID = hist.popPrevious(validIDs: validIDs),
                   let prev = pool.first(where: { $0.id == prevID }) {
                    targetItem = prev
                } else {
                    var exclude = usedIDs
                    if let currentID = currentID { exclude.insert(currentID) }
                    targetItem = Self.selectNextItem(
                        currentID: currentID,
                        excluding: exclude,
                        pool: pool,
                        order: settings.rotationOrder
                    )
                    hist.record(targetItem.id)
                }
                independentHistory[info.key] = hist
                usedIDs.insert(targetItem.id)
                let newSource = makeSource(for: targetItem)
                let oldSource = independentSources[info.key]
                independentSources[info.key] = newSource
                attachSource(newSource, to: info, animated: true, oldSource: oldSource)
            }
        }

        applyPlayPauseState()
        rescheduleRotationTimer()
        onStateChanged?()
    }

    private func makeSource(for item: WallpaperItem) -> PlaybackSource {
        let url = library.url(for: item)
        return PlaybackSource(
            item: item,
            url: url,
            isMuted: settings.isMuted,
            volume: settings.volume,
            enableVideoOutput: settings.sharpness > 0.001
        )
    }

    private func attachSyncedSource(
        _ source: PlaybackSource,
        screens: [ScreenInfo],
        animated: Bool,
        oldSources: [PlaybackSource]
    ) {
        let uniqueOld = oldSources.filter { $0 !== source }
        let enabledUnpinned = screens.filter {
            !settings.disabledScreenIDs.contains($0.key) && settings.pinnedWallpaperByScreen[$0.key] == nil
        }
        guard !enabledUnpinned.isEmpty else {
            for old in uniqueOld { old.stop() }
            return
        }

        for old in uniqueOld {
            retiringSources[ObjectIdentifier(old)] = old
        }

        let group = DispatchGroup()
        for info in enabledUnpinned {
            if !settings.syncLockScreenAerial {
                backdropSyncer.syncBackdrop(item: source.item, videoURL: library.url(for: source.item), for: info)
            }
            guard let win = windowsByScreen[info.key] else { continue }
            group.enter()
            win.display(
                source: source,
                scaleMode: settings.scaleMode,
                sharpness: settings.sharpness,
                active: !isEffectivelyPaused(for: info.key),
                animated: animated
            ) {
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            for old in uniqueOld {
                self?.retiringSources.removeValue(forKey: ObjectIdentifier(old))
                old.stop()
            }
        }
        syncCurrentLockScreen()
    }

    private func attachSource(_ source: PlaybackSource, to info: ScreenInfo, animated: Bool, oldSource: PlaybackSource?) {
        if !settings.syncLockScreenAerial {
            backdropSyncer.syncBackdrop(item: source.item, videoURL: library.url(for: source.item), for: info)
        }
        guard let win = windowsByScreen[info.key] else {
            oldSource?.stop()
            return
        }
        if let oldSource = oldSource, oldSource !== source {
            retiringSources[ObjectIdentifier(oldSource)] = oldSource
        }
        win.display(
            source: source,
            scaleMode: settings.scaleMode,
            sharpness: settings.sharpness,
            active: !isEffectivelyPaused(for: info.key),
            animated: animated
        ) { [weak self] in
            if let oldSource = oldSource, oldSource !== source {
                self?.retiringSources.removeValue(forKey: ObjectIdentifier(oldSource))
                oldSource.stop()
            }
        }
        syncCurrentLockScreen()
    }

    private func applyAudioToAllSources() {
        let muted = settings.isMuted
        let vol = settings.volume
        syncedSource?.applyAudio(isMuted: muted, volume: vol)
        for src in independentSources.values { src.applyAudio(isMuted: muted, volume: vol) }
        for src in pinnedSources.values { src.applyAudio(isMuted: muted, volume: vol) }
    }

    private func applyPlayPauseState() {
        let screens = connectedScreens()
        let disabled = settings.disabledScreenIDs
        let pinnedMap = settings.pinnedWallpaperByScreen

        if settings.isManuallyPaused || systemPaused {
            syncedSource?.pause()
            for src in independentSources.values { src.pause() }
            for src in pinnedSources.values { src.pause() }
            for win in windowsByScreen.values { win.setRenderingActive(false) }
            return
        }

        if let synced = syncedSource {
            let anyVisible = screens.contains {
                !disabled.contains($0.key) &&
                pinnedMap[$0.key] == nil &&
                !obscuredScreenKeys.contains($0.key)
            }
            if anyVisible { synced.play() } else { synced.pause() }
        }

        for (key, src) in independentSources {
            if obscuredScreenKeys.contains(key) { src.pause() } else { src.play() }
        }

        for (key, src) in pinnedSources {
            if obscuredScreenKeys.contains(key) { src.pause() } else { src.play() }
        }

        for (key, win) in windowsByScreen {
            win.setRenderingActive(!obscuredScreenKeys.contains(key))
        }
    }
}
