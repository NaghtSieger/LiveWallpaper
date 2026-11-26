import Cocoa
import UniformTypeIdentifiers

final class MenuBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let library: WallpaperLibrary
    private let settings: SettingsStore
    private let screenManager: ScreenManager
    private let powerMonitor: PowerAndActivityMonitor
    private let onOpenMainWindow: () -> Void
    private let onExternalSettingsChanged: () -> Void
    private var isMenuOpen = false
    private weak var statusHeaderItem: NSMenuItem?

    init(
        library: WallpaperLibrary,
        settings: SettingsStore,
        screenManager: ScreenManager,
        powerMonitor: PowerAndActivityMonitor,
        onOpenMainWindow: @escaping () -> Void,
        onExternalSettingsChanged: @escaping () -> Void
    ) {
        self.library = library
        self.settings = settings
        self.screenManager = screenManager
        self.powerMonitor = powerMonitor
        self.onOpenMainWindow = onOpenMainWindow
        self.onExternalSettingsChanged = onExternalSettingsChanged
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "play.rectangle.on.rectangle", accessibilityDescription: "LiveWallpaper") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "壁纸"
            }
            button.toolTip = "LiveWallpaper 动态壁纸"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        buildMenu(menu)
    }

    func refreshMenuIfOpen() {
        guard isMenuOpen else { return }
        statusHeaderItem?.title = currentStatusTitle()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        buildMenu(menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    private func currentStatusTitle() -> String {
        if settings.isManuallyPaused {
            return "状态：已手动暂停"
        } else if settings.multiDisplayMode == .synced {
            let name = screenManager.currentSyncedItem()?.title ?? "未加载壁纸"
            return "正在播放：\(truncate(name, limit: 28))"
        } else {
            return "状态：各屏独立播放中"
        }
    }

    private func buildMenu(_ menu: NSMenu) {
        menu.removeAllItems()

        // Status Header
        let headerItem = NSMenuItem(title: currentStatusTitle(), action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        statusHeaderItem = headerItem

        let openMainItem = NSMenuItem(title: "打开主界面…", action: #selector(openMainWindowAction), keyEquivalent: ",")
        openMainItem.target = self
        menu.addItem(openMainItem)

        menu.addItem(.separator())

        let pauseTitle = settings.isManuallyPaused ? "继续播放" : "暂停播放"
        let pauseItem = NSMenuItem(title: pauseTitle, action: #selector(togglePauseAction), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(pauseItem)

        let nextItem = NSMenuItem(title: "下一张壁纸", action: #selector(nextWallpaperAction), keyEquivalent: "n")
        nextItem.target = self
        menu.addItem(nextItem)

        let prevItem = NSMenuItem(title: "上一张壁纸", action: #selector(previousWallpaperAction), keyEquivalent: "")
        prevItem.target = self
        menu.addItem(prevItem)

        menu.addItem(.separator())

        // Rotation interval
        let intervalItem = NSMenuItem(title: "轮换间隔", action: nil, keyEquivalent: "")
        let intervalMenu = NSMenu()
        let intervals: [(Int, String)] = [
            (0, "关闭（固定当前）"),
            (1, "每 1 分钟"),
            (5, "每 5 分钟"),
            (15, "每 15 分钟"),
            (30, "每 30 分钟"),
            (60, "每 60 分钟")
        ]
        for (mins, label) in intervals {
            let mi = NSMenuItem(title: label, action: #selector(selectIntervalAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.tag = mins
            mi.state = (settings.rotationIntervalMinutes == mins) ? .on : .off
            intervalMenu.addItem(mi)
        }
        intervalItem.submenu = intervalMenu
        menu.addItem(intervalItem)

        // Rotation order
        let orderItem = NSMenuItem(title: "轮换顺序", action: nil, keyEquivalent: "")
        let orderMenu = NSMenu()
        let shuffleItem = NSMenuItem(title: "随机轮换", action: #selector(selectOrderAction(_:)), keyEquivalent: "")
        shuffleItem.target = self
        shuffleItem.representedObject = RotationOrder.shuffle.rawValue
        shuffleItem.state = (settings.rotationOrder == .shuffle) ? .on : .off
        orderMenu.addItem(shuffleItem)

        let seqItem = NSMenuItem(title: "顺序轮换", action: #selector(selectOrderAction(_:)), keyEquivalent: "")
        seqItem.target = self
        seqItem.representedObject = RotationOrder.sequential.rawValue
        seqItem.state = (settings.rotationOrder == .sequential) ? .on : .off
        orderMenu.addItem(seqItem)
        orderItem.submenu = orderMenu
        menu.addItem(orderItem)

        // Multi-display control
        let displayRootItem = NSMenuItem(title: "多屏控制", action: nil, keyEquivalent: "")
        let displayMenu = NSMenu()
        let syncedModeItem = NSMenuItem(title: "所有屏幕同步（省电）", action: #selector(selectDisplayModeAction(_:)), keyEquivalent: "")
        syncedModeItem.target = self
        syncedModeItem.representedObject = MultiDisplayMode.synced.rawValue
        syncedModeItem.state = (settings.multiDisplayMode == .synced) ? .on : .off
        displayMenu.addItem(syncedModeItem)

        let indepModeItem = NSMenuItem(title: "各屏独立轮换", action: #selector(selectDisplayModeAction(_:)), keyEquivalent: "")
        indepModeItem.target = self
        indepModeItem.representedObject = MultiDisplayMode.independent.rawValue
        indepModeItem.state = (settings.multiDisplayMode == .independent) ? .on : .off
        displayMenu.addItem(indepModeItem)

        displayMenu.addItem(.separator())

        let screens = screenManager.connectedScreens()
        let disabledScreens = settings.disabledScreenIDs
        let pinnedMap = settings.pinnedWallpaperByScreen

        for info in screens {
            let screenEnabled = !disabledScreens.contains(info.key)
            let currentTitle = screenManager.currentItem(for: info.key)?.title
            let subtitle: String
            if !screenEnabled {
                subtitle = "已关闭"
            } else if let pinnedID = pinnedMap[info.key], let pItem = library.item(withID: pinnedID) {
                subtitle = "固定：\(truncate(pItem.title, limit: 14))"
            } else if let currentTitle = currentTitle {
                subtitle = truncate(currentTitle, limit: 16)
            } else {
                subtitle = "轮换中"
            }

            let screenItem = NSMenuItem(title: "\(info.displayName) · \(subtitle)", action: nil, keyEquivalent: "")
            let sub = NSMenu()

            let toggleScreen = NSMenuItem(title: "启用该屏动态壁纸", action: #selector(toggleScreenAction(_:)), keyEquivalent: "")
            toggleScreen.target = self
            toggleScreen.representedObject = info.key
            toggleScreen.state = screenEnabled ? .on : .off
            sub.addItem(toggleScreen)

            let followAuto = NSMenuItem(title: "跟随自动轮换", action: #selector(unpinScreenAction(_:)), keyEquivalent: "")
            followAuto.target = self
            followAuto.representedObject = info.key
            followAuto.state = (screenEnabled && pinnedMap[info.key] == nil) ? .on : .off
            sub.addItem(followAuto)

            sub.addItem(.separator())

            for wp in library.items {
                let pinItem = NSMenuItem(
                    title: "固定：\(truncate(wp.displayLabel, limit: 34))",
                    action: #selector(pinWallpaperForScreenAction(_:)),
                    keyEquivalent: ""
                )
                pinItem.target = self
                pinItem.representedObject = [info.key, wp.id]
                pinItem.state = (pinnedMap[info.key] == wp.id) ? .on : .off
                sub.addItem(pinItem)
            }

            screenItem.submenu = sub
            displayMenu.addItem(screenItem)
        }
        displayRootItem.submenu = displayMenu
        menu.addItem(displayRootItem)

        // Scale mode
        let scaleItem = NSMenuItem(title: "画面适配", action: nil, keyEquivalent: "")
        let scaleMenu = NSMenu()
        let scaleOptions: [(ScaleMode, String)] = [
            (.smartBlurPortrait, "智能适配（竖屏模糊背景）"),
            (.aspectFill, "全部等比铺满裁切 (Fill)"),
            (.aspectFitBlur, "全部模糊背景居中 (Fit)")
        ]
        for (mode, label) in scaleOptions {
            let si = NSMenuItem(title: label, action: #selector(selectScaleModeAction(_:)), keyEquivalent: "")
            si.target = self
            si.representedObject = mode.rawValue
            si.state = (settings.scaleMode == mode) ? .on : .off
            scaleMenu.addItem(si)
        }
        scaleItem.submenu = scaleMenu
        menu.addItem(scaleItem)

        // Audio
        let audioItem = NSMenuItem(title: settings.isMuted ? "音频（已静音）" : "音频", action: nil, keyEquivalent: "")
        let audioMenu = NSMenu()
        let muteItem = NSMenuItem(title: "静音", action: #selector(toggleMuteAction), keyEquivalent: "m")
        muteItem.target = self
        muteItem.state = settings.isMuted ? .on : .off
        audioMenu.addItem(muteItem)

        audioMenu.addItem(.separator())
        for pct in [25, 50, 100] {
            let volItem = NSMenuItem(title: "音量 \(pct)%", action: #selector(selectVolumeAction(_:)), keyEquivalent: "")
            volItem.target = self
            volItem.tag = pct
            let targetVol = Float(pct) / 100.0
            volItem.state = (!settings.isMuted && abs(settings.volume - targetVol) < 0.06) ? .on : .off
            audioMenu.addItem(volItem)
        }
        audioItem.submenu = audioMenu
        menu.addItem(audioItem)

        // Wallpaper list
        let listTitle = "壁纸列表 (\(library.items.count))"
        let listRoot = NSMenuItem(title: listTitle, action: nil, keyEquivalent: "")
        let listMenu = NSMenu()
        let disabledWPs = settings.disabledWallpaperIDs
        let activeSyncedID = screenManager.currentSyncedItem()?.id

        for wp in library.items {
            let enabledInPool = !disabledWPs.contains(wp.id)
            let isPlayingNow = (settings.multiDisplayMode == .synced && activeSyncedID == wp.id)
                || (settings.multiDisplayMode == .independent && screenManager.connectedScreens().contains { screenManager.currentItem(for: $0.key)?.id == wp.id })
            let prefix = isPlayingNow ? "▶ " : (enabledInPool ? "" : "○ ")
            let item = NSMenuItem(title: "\(prefix)\(truncate(wp.displayLabel, limit: 38))", action: nil, keyEquivalent: "")

            let sub = NSMenu()
            let playNow = NSMenuItem(title: "立即切换到此壁纸", action: #selector(selectWallpaperAction(_:)), keyEquivalent: "")
            playNow.target = self
            playNow.representedObject = wp.id
            sub.addItem(playNow)

            let togglePool = NSMenuItem(title: "参与自动轮换", action: #selector(toggleWallpaperPoolAction(_:)), keyEquivalent: "")
            togglePool.target = self
            togglePool.representedObject = wp.id
            togglePool.state = enabledInPool ? .on : .off
            sub.addItem(togglePool)

            item.submenu = sub
            listMenu.addItem(item)
        }
        listRoot.submenu = listMenu
        menu.addItem(listRoot)

        menu.addItem(.separator())

        let importItem = NSMenuItem(title: "导入 .mpkg / 视频文件…", action: #selector(importFilesAction), keyEquivalent: "o")
        importItem.target = self
        menu.addItem(importItem)

        let openFolderItem = NSMenuItem(title: "打开壁纸文件夹", action: #selector(openFolderAction), keyEquivalent: "")
        openFolderItem.target = self
        menu.addItem(openFolderItem)

        let rescanItem = NSMenuItem(title: "重新扫描壁纸库", action: #selector(rescanAction), keyEquivalent: "r")
        rescanItem.target = self
        menu.addItem(rescanItem)

        menu.addItem(.separator())

        let autoPauseItem = NSMenuItem(title: "全屏 / 锁屏自动暂停", action: #selector(toggleAutoPauseAction), keyEquivalent: "")
        autoPauseItem.target = self
        autoPauseItem.state = settings.pauseOnFullscreen ? .on : .off
        menu.addItem(autoPauseItem)

        let launchAtLoginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLoginAction), keyEquivalent: "")
        launchAtLoginItem.target = self
        launchAtLoginItem.state = LaunchAgentManager.isEnabled ? .on : .off
        menu.addItem(launchAtLoginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 LiveWallpaper", action: #selector(quitAction), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func openMainWindowAction() {
        onOpenMainWindow()
    }

    @objc private func togglePauseAction() {
        screenManager.toggleManualPause()
    }

    @objc private func nextWallpaperAction() {
        screenManager.nextWallpaper()
    }

    @objc private func previousWallpaperAction() {
        screenManager.previousWallpaper()
    }

    @objc private func selectIntervalAction(_ sender: NSMenuItem) {
        screenManager.setRotationInterval(minutes: sender.tag)
    }

    @objc private func selectOrderAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let order = RotationOrder(rawValue: raw) else { return }
        screenManager.setRotationOrder(order)
    }

    @objc private func selectDisplayModeAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = MultiDisplayMode(rawValue: raw) else { return }
        screenManager.setMultiDisplayMode(mode)
    }

    @objc private func toggleScreenAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        screenManager.toggleScreenEnabled(key)
    }

    @objc private func unpinScreenAction(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        screenManager.setPinnedWallpaper(nil, for: key)
    }

    @objc private func pinWallpaperForScreenAction(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [String], pair.count == 2 else { return }
        screenManager.setPinnedWallpaper(pair[1], for: pair[0])
    }

    @objc private func selectScaleModeAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = ScaleMode(rawValue: raw) else { return }
        screenManager.setScaleMode(mode)
    }

    @objc private func toggleMuteAction() {
        screenManager.setMuted(!settings.isMuted)
    }

    @objc private func selectVolumeAction(_ sender: NSMenuItem) {
        screenManager.setVolume(Float(sender.tag) / 100.0)
    }

    @objc private func selectWallpaperAction(_ sender: NSMenuItem) {
        guard let wpID = sender.representedObject as? String,
              let item = library.item(withID: wpID) else { return }
        screenManager.selectWallpaper(item)
    }

    @objc private func toggleWallpaperPoolAction(_ sender: NSMenuItem) {
        guard let wpID = sender.representedObject as? String else { return }
        screenManager.toggleWallpaperInRotation(wpID)
    }

    @objc private func importFilesAction() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.title = "选择要导入的 .mpkg 或视频文件"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        var types: [UTType] = [.mpeg4Movie, .quickTimeMovie, .movie]
        if let mpkgType = UTType(filenameExtension: "mpkg") {
            types.append(mpkgType)
        }
        panel.allowedContentTypes = types

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        library.importFiles(panel.urls) { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .success(let count):
                AppLog.info("Imported \(count) wallpaper(s) via menu")
                self.screenManager.reloadLibraryAndSync()
                let alert = NSAlert()
                alert.messageText = "导入完成"
                alert.informativeText = "已成功导入并转换 \(count) 个动态壁纸。"
                alert.runModal()
            case .failure(let error):
                AppLog.error("Import failed: \(error.localizedDescription)")
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "导入失败"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc private func openFolderAction() {
        NSWorkspace.shared.open(library.libraryDir)
    }

    @objc private func rescanAction() {
        screenManager.reloadLibraryAndSync()
    }

    @objc private func toggleAutoPauseAction() {
        settings.pauseOnFullscreen.toggle()
        powerMonitor.refreshNow()
        onExternalSettingsChanged()
    }

    @objc private func toggleLaunchAtLoginAction() {
        LaunchAgentManager.setEnabled(!LaunchAgentManager.isEnabled)
        onExternalSettingsChanged()
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }

    private func truncate(_ str: String, limit: Int) -> String {
        if str.count <= limit { return str }
        let idx = str.index(str.startIndex, offsetBy: limit)
        return String(str[..<idx]) + "…"
    }
}
