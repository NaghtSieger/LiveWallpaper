import Cocoa
import SwiftUI

final class MainWindowController: NSObject, NSWindowDelegate {
    private let appState: AppState
    private let hoverPreview: HoverPreviewController
    private var window: NSWindow?
    private var hasPositionedOnce = false

    init(appState: AppState, hoverPreview: HoverPreviewController) {
        self.appState = appState
        self.hoverPreview = hoverPreview
        super.init()
    }

    @MainActor
    func showWindow() {
        appState.refresh()
        NSApp.setActivationPolicy(.regular)

        if window == nil {
            let rootView = MainContentView(appState: appState, hoverPreview: hoverPreview)
            let hosting = NSHostingController(rootView: rootView)
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1060, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            win.title = "LiveWallpaper"
            win.titlebarAppearsTransparent = true
            win.isReleasedWhenClosed = false
            win.minSize = NSSize(width: 880, height: 560)
            win.contentViewController = hosting
            win.delegate = self
            self.window = win
        }

        guard let win = window else { return }
        if !hasPositionedOnce {
            win.center()
            hasPositionedOnce = true
        }
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        hoverPreview.stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            if self?.window?.isVisible != true {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}
