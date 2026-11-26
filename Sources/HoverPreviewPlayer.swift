import AVFoundation
import Cocoa
import SwiftUI

final class HoverPreviewController: ObservableObject {
    @Published private(set) var activeWallpaperID: String?
    private(set) var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var pendingWork: DispatchWorkItem?
    private var pendingID: String?

    func scheduleHover(item: WallpaperItem, url: URL) {
        if activeWallpaperID == item.id || pendingID == item.id {
            return
        }
        pendingWork?.cancel()
        pendingID = item.id

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.pendingID == item.id else { return }
            self.startPreview(item: item, url: url)
        }
        pendingWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func cancelHover(for id: String) {
        if pendingID == id {
            pendingWork?.cancel()
            pendingWork = nil
            pendingID = nil
        }
        if activeWallpaperID == id {
            stop()
        }
    }

    func stop() {
        pendingWork?.cancel()
        pendingWork = nil
        pendingID = nil
        activeWallpaperID = nil
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player?.removeAllItems()
        player = nil
    }

    private func startPreview(item: WallpaperItem, url: URL) {
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player?.removeAllItems()

        let asset = AVURLAsset(url: url)
        let template = AVPlayerItem(asset: asset)
        let qPlayer = AVQueuePlayer()
        qPlayer.actionAtItemEnd = .none
        qPlayer.automaticallyWaitsToMinimizeStalling = false
        qPlayer.isMuted = true
        let newLooper = AVPlayerLooper(player: qPlayer, templateItem: template)

        self.player = qPlayer
        self.looper = newLooper
        self.activeWallpaperID = item.id
        qPlayer.play()
    }
}

final class HoverPlayerNSView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func makeBackingLayer() -> CALayer {
        AVPlayerLayer()
    }

    var playerLayer: AVPlayerLayer {
        if let avLayer = layer as? AVPlayerLayer {
            return avLayer
        }
        let fallback = AVPlayerLayer()
        layer = fallback
        return fallback
    }
}

struct HoverVideoView: NSViewRepresentable {
    let player: AVQueuePlayer?
    let isPortrait: Bool

    func makeNSView(context: Context) -> HoverPlayerNSView {
        let view = HoverPlayerNSView(frame: .zero)
        view.playerLayer.videoGravity = isPortrait ? .resizeAspect : .resizeAspectFill
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: HoverPlayerNSView, context: Context) {
        nsView.playerLayer.videoGravity = isPortrait ? .resizeAspect : .resizeAspectFill
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }
}
