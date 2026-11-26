import Cocoa
import Combine
import Foundation

@MainActor
final class AppState: ObservableObject {
    let library: WallpaperLibrary
    let settings: SettingsStore
    let screenManager: ScreenManager
    let powerMonitor: PowerAndActivityMonitor
    let interpolator = FrameInterpolationManager()

    @Published private(set) var wallpapers: [WallpaperItem] = []
    @Published private(set) var screens: [ScreenInfo] = []
    @Published private(set) var multiDisplayMode: MultiDisplayMode = .synced
    @Published private(set) var scaleMode: ScaleMode = .smartBlurPortrait
    @Published private(set) var sharpness: Float = 0.35
    @Published private(set) var interpolationTargetFPS: Int = 60
    @Published private(set) var rotationIntervalMinutes: Int = 15
    @Published private(set) var rotationOrder: RotationOrder = .shuffle
    @Published private(set) var isMuted: Bool = true
    @Published private(set) var volume: Float = 0.3
    @Published private(set) var isManuallyPaused: Bool = false
    @Published private(set) var pauseOnFullscreen: Bool = true
    @Published private(set) var pauseOnLowPower: Bool = true
    @Published private(set) var syncLockScreenAerial: Bool = true
    @Published private(set) var hasLockScreenBackup: Bool = false
    @Published private(set) var syncStaticBackdrop: Bool = true
    @Published private(set) var hasOriginalBackdropBackup: Bool = false
    @Published private(set) var launchAtLogin: Bool = false
    @Published private(set) var disabledWallpaperIDs: Set<String> = []
    @Published private(set) var disabledScreenIDs: Set<String> = []
    @Published private(set) var pinnedWallpaperByScreen: [String: String] = [:]
    @Published private(set) var currentSyncedItem: WallpaperItem?
    @Published private(set) var currentItemByScreen: [String: WallpaperItem] = [:]

    @Published var selectedGalleryTargetScreenKey: String? = nil
    @Published var isImporting: Bool = false
    @Published var importStatusMessage: String? = nil
    @Published var importIsError: Bool = false
    @Published private(set) var isInterpolating: Bool = false
    @Published private(set) var interpolationProgress: Double = 0
    @Published private(set) var interpolationCurrentTitle: String = ""
    @Published private(set) var interpolationCompletedCount: Int = 0
    @Published private(set) var interpolationTotalCount: Int = 0

    init(
        library: WallpaperLibrary,
        settings: SettingsStore,
        screenManager: ScreenManager,
        powerMonitor: PowerAndActivityMonitor
    ) {
        self.library = library
        self.settings = settings
        self.screenManager = screenManager
        self.powerMonitor = powerMonitor
        refresh()
    }

    func refresh() {
        wallpapers = library.items
        screens = screenManager.connectedScreens()
        multiDisplayMode = settings.multiDisplayMode
        scaleMode = settings.scaleMode
        sharpness = settings.sharpness
        interpolationTargetFPS = settings.interpolationTargetFPS
        rotationIntervalMinutes = settings.rotationIntervalMinutes
        rotationOrder = settings.rotationOrder
        isMuted = settings.isMuted
        volume = settings.volume
        isManuallyPaused = settings.isManuallyPaused
        pauseOnFullscreen = settings.pauseOnFullscreen
        pauseOnLowPower = settings.pauseOnLowPower
        syncLockScreenAerial = settings.syncLockScreenAerial
        hasLockScreenBackup = screenManager.lockScreenSyncer.hasBackup
        syncStaticBackdrop = settings.syncStaticBackdrop
        hasOriginalBackdropBackup = !settings.originalDesktopBackdrops.isEmpty
        launchAtLogin = LaunchAgentManager.isEnabled
        disabledWallpaperIDs = settings.disabledWallpaperIDs
        disabledScreenIDs = settings.disabledScreenIDs
        pinnedWallpaperByScreen = settings.pinnedWallpaperByScreen
        currentSyncedItem = screenManager.currentSyncedItem()

        var map: [String: WallpaperItem] = [:]
        for info in screens {
            if let item = screenManager.currentItem(for: info.key) {
                map[info.key] = item
            }
        }
        currentItemByScreen = map

        if let targetKey = selectedGalleryTargetScreenKey,
           !screens.contains(where: { $0.key == targetKey }) {
            selectedGalleryTargetScreenKey = nil
        }
    }

    func isPlaying(_ item: WallpaperItem) -> Bool {
        if let targetKey = selectedGalleryTargetScreenKey {
            return currentItemByScreen[targetKey]?.id == item.id
        }
        return currentItemByScreen.values.contains { $0.id == item.id }
    }

    func togglePlayPause() {
        screenManager.toggleManualPause()
    }

    func nextWallpaper() {
        screenManager.nextWallpaper()
    }

    func previousWallpaper() {
        screenManager.previousWallpaper()
    }

    func applyWallpaper(_ item: WallpaperItem, toScreenKey screenKey: String? = nil) {
        screenManager.selectWallpaper(item, forScreenKey: screenKey)
    }

    func toggleWallpaperInRotation(_ item: WallpaperItem) {
        screenManager.toggleWallpaperInRotation(item.id)
    }

    func setMultiDisplayMode(_ mode: MultiDisplayMode) {
        screenManager.setMultiDisplayMode(mode)
    }

    func toggleScreenEnabled(_ screenKey: String) {
        screenManager.toggleScreenEnabled(screenKey)
    }

    func unpinScreen(_ screenKey: String) {
        screenManager.setPinnedWallpaper(nil, for: screenKey)
    }

    func setScaleMode(_ mode: ScaleMode) {
        screenManager.setScaleMode(mode)
    }

    func setSharpness(_ value: Float) {
        screenManager.setSharpness(value)
    }

    func setSyncLockScreenAerial(_ enabled: Bool) {
        screenManager.setSyncLockScreenAerial(enabled)
    }

    func restoreOriginalLockScreen() {
        importIsError = false
        importStatusMessage = "正在后台还原苹果原版锁屏航拍视频与设置…"
        screenManager.restoreOriginalLockScreen { [weak self] restored in
            self?.refresh()
            self?.importIsError = false
            self?.importStatusMessage = restored
                ? "已还原苹果原版锁屏航拍视频与系统配置。"
                : "未找到需要还原的锁屏备份文件，已关闭锁屏同步。"
        }
    }

    func setRotationInterval(_ minutes: Int) {
        screenManager.setRotationInterval(minutes: minutes)
    }

    func setRotationOrder(_ order: RotationOrder) {
        screenManager.setRotationOrder(order)
    }

    func setMuted(_ muted: Bool) {
        screenManager.setMuted(muted)
    }

    func setVolume(_ volume: Float) {
        screenManager.setVolume(volume)
    }

    func setPauseOnFullscreen(_ enabled: Bool) {
        settings.pauseOnFullscreen = enabled
        powerMonitor.refreshNow()
        refresh()
    }

    func setPauseOnLowPower(_ enabled: Bool) {
        settings.pauseOnLowPower = enabled
        powerMonitor.refreshNow()
        refresh()
    }

    func setSyncStaticBackdrop(_ enabled: Bool) {
        screenManager.setSyncStaticBackdrop(enabled)
    }

    func restoreOriginalBackdrops() {
        let count = screenManager.restoreOriginalBackdrops()
        importIsError = false
        if count > 0 {
            importStatusMessage = "已恢复 \(count) 块显示器的原系统静态壁纸，并关闭静态底图同步。"
        } else {
            importStatusMessage = "未找到可恢复的原壁纸备份文件，已关闭静态底图同步。"
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        LaunchAgentManager.setEnabled(enabled)
        refresh()
    }

    func rescanLibrary() {
        screenManager.reloadLibraryAndSync()
    }

    func openLibraryFolder() {
        NSWorkspace.shared.open(library.libraryDir)
    }

    func openLogFile() {
        let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/LiveWallpaper.log")
        NSWorkspace.shared.open(logURL)
    }

    func revealInFinder(_ item: WallpaperItem) {
        let url = library.url(for: item)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func removeWallpaper(_ item: WallpaperItem) {
        do {
            try screenManager.removeWallpaper(item)
            importIsError = false
            importStatusMessage = "已将「\(item.title)」移至废纸篓。"
            refresh()
        } catch {
            importIsError = true
            importStatusMessage = "移除失败：\(error.localizedDescription)"
        }
    }

    func importURLs(_ urls: [URL]) {
        guard !urls.isEmpty, !isImporting else { return }
        isImporting = true
        importIsError = false
        importStatusMessage = "正在解包并转换 \(urls.count) 个项目…"

        library.importFiles(urls) { [weak self] result in
            guard let self = self else { return }
            self.isImporting = false
            switch result {
            case .success(let count):
                self.screenManager.reloadLibraryAndSync()
                self.refresh()
                self.importIsError = false
                self.importStatusMessage = "导入完成：已添加并转换 \(count) 个动态壁纸。"
            case .failure(let error):
                self.importIsError = true
                self.importStatusMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }

    var eligibleForInterpolation: [WallpaperItem] {
        let target = Double(interpolationTargetFPS)
        return wallpapers.filter { $0.fps < target - 0.5 }
    }

    func hasOriginalBackup(_ item: WallpaperItem) -> Bool {
        library.hasOriginalBackup(for: item)
    }

    func setInterpolationTargetFPS(_ fps: Int) {
        settings.interpolationTargetFPS = fps
        refresh()
    }

    func interpolateAllEligible() {
        let candidates = eligibleForInterpolation
        guard !candidates.isEmpty else { return }
        startInterpolation(items: candidates, targetFPS: interpolationTargetFPS)
    }

    func interpolateItem(_ item: WallpaperItem, targetFPS: Int? = nil) {
        startInterpolation(items: [item], targetFPS: targetFPS ?? interpolationTargetFPS)
    }

    func cancelInterpolation() {
        interpolator.cancel()
        importIsError = false
        importStatusMessage = "正在取消硬件光流补帧…"
    }

    func revertItemToOriginal(_ item: WallpaperItem) {
        guard !isInterpolating else { return }
        do {
            let restored = try interpolator.revert(item: item, library: library)
            screenManager.reloadWallpaperIfActive(restored)
            refresh()
            importIsError = false
            importStatusMessage = "已将「\(restored.title)」还原为原始帧率 (\(Int(restored.fps.rounded()))fps)。"
        } catch {
            importIsError = true
            importStatusMessage = "还原失败：\(error.localizedDescription)"
        }
    }

    private func startInterpolation(items: [WallpaperItem], targetFPS: Int) {
        guard !items.isEmpty, !isInterpolating, !isImporting else { return }
        isInterpolating = true
        interpolationProgress = 0
        interpolationCompletedCount = 0
        interpolationTotalCount = items.count
        interpolationCurrentTitle = items[0].title
        importIsError = false
        importStatusMessage = nil

        interpolator.interpolate(
            items: items,
            library: library,
            targetFPS: targetFPS,
            onItemStart: { [weak self] index, total, item in
                DispatchQueue.main.async {
                    self?.interpolationCompletedCount = index
                    self?.interpolationTotalCount = total
                    self?.interpolationCurrentTitle = item.title
                }
            },
            onProgress: { [weak self] progress in
                DispatchQueue.main.async {
                    self?.interpolationProgress = progress
                }
            },
            onItemFinished: { [weak self] updatedItem in
                self?.screenManager.reloadWallpaperIfActive(updatedItem)
                self?.refresh()
            },
            completion: { [weak self] result in
                guard let self = self else { return }
                self.isInterpolating = false
                self.refresh()
                switch result {
                case .success(let count):
                    self.importIsError = false
                    self.importStatusMessage = "硬件光流补帧完成：已升级 \(count) 个壁纸至 \(targetFPS)fps（原片已备份至 .originals/）。"
                case .failure(let error):
                    if case FrameInterpolationError.cancelled = error {
                        self.importIsError = false
                        self.importStatusMessage = "已取消补帧，已完成条目已保留。"
                    } else {
                        self.importIsError = true
                        self.importStatusMessage = "补帧失败：\(error.localizedDescription)"
                    }
                }
            }
        )
    }
}
