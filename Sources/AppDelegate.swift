import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var library: WallpaperLibrary!
    private var settings: SettingsStore!
    private var screenManager: ScreenManager!
    private var powerMonitor: PowerAndActivityMonitor!
    private var appState: AppState!
    private var hoverPreview: HoverPreviewController!
    private var mainWindowController: MainWindowController!
    private var menuBarController: MenuBarController!

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let bundleID = Bundle.main.bundleIdentifier {
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            if running.contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
                DistributedNotificationCenter.default().postNotificationName(
                    SettingsStore.openMainWindowNotification,
                    object: nil,
                    userInfo: nil,
                    deliverImmediately: true
                )
                AppLog.info("Another instance is already running; requested main window focus and exiting duplicate.")
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(.accessory)
        AppLog.info("LiveWallpaper starting up...")

        settings = SettingsStore()
        library = WallpaperLibrary()
        screenManager = ScreenManager(library: library, settings: settings)
        powerMonitor = PowerAndActivityMonitor(settings: settings, screenManager: screenManager)

        MainActor.assumeIsolated {
            appState = AppState(
                library: library,
                settings: settings,
                screenManager: screenManager,
                powerMonitor: powerMonitor
            )
            hoverPreview = HoverPreviewController()
            mainWindowController = MainWindowController(appState: appState, hoverPreview: hoverPreview)
        }

        menuBarController = MenuBarController(
            library: library,
            settings: settings,
            screenManager: screenManager,
            powerMonitor: powerMonitor,
            onOpenMainWindow: { [weak self] in
                Task { @MainActor in
                    self?.mainWindowController?.showWindow()
                }
            },
            onExternalSettingsChanged: { [weak self] in
                Task { @MainActor in
                    self?.appState?.refresh()
                }
            }
        )

        screenManager.onStateChanged = { [weak self] in
            self?.menuBarController.refreshMenuIfOpen()
            Task { @MainActor in
                self?.appState?.refresh()
            }
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleOpenMainWindowNotification),
            name: SettingsStore.openMainWindowNotification,
            object: nil
        )

        screenManager.start()
        powerMonitor.start()
        AppLog.info("LiveWallpaper started on \(screenManager.connectedScreens().count) display(s).")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated {
            mainWindowController?.showWindow()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        DistributedNotificationCenter.default().removeObserver(self)
        hoverPreview?.stop()
        powerMonitor?.stop()
        AppLog.info("LiveWallpaper terminated.")
    }

    @objc private func handleOpenMainWindowNotification() {
        Task { @MainActor [weak self] in
            self?.mainWindowController?.showWindow()
        }
    }
}
