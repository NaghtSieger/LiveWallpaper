import AVFoundation
import Cocoa
import CoreVideo
import QuartzCore

final class PlaybackSource {
    let item: WallpaperItem
    let player: AVQueuePlayer
    private var looper: AVPlayerLooper?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var statusObservation: NSKeyValueObservation?
    private var itemObservation: NSKeyValueObservation?
    private var readyCallbacks: [() -> Void] = []
    private var isReady = false
    private(set) var isPlaying = false
    private(set) var isStopped = false

    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedFrameID: UInt64 = 0

    init(item: WallpaperItem, url: URL, isMuted: Bool, volume: Float, enableVideoOutput: Bool = false) {
        self.item = item
        let asset = AVURLAsset(url: url)
        let templateItem = AVPlayerItem(asset: asset)
        self.player = AVQueuePlayer()
        self.player.actionAtItemEnd = .none
        self.player.automaticallyWaitsToMinimizeStalling = false
        self.player.isMuted = isMuted
        self.player.volume = volume
        self.looper = AVPlayerLooper(player: self.player, templateItem: templateItem)

        self.statusObservation = self.player.observe(\.currentItem?.status, options: [.initial, .new]) { [weak self] player, _ in
            guard let self = self, let currentItem = player.currentItem else { return }
            switch currentItem.status {
            case .readyToPlay:
                DispatchQueue.main.async {
                    self.markReady()
                }
            case .failed:
                let errDesc = currentItem.error?.localizedDescription ?? "unknown error"
                AppLog.error("Player item failed for \(self.item.filename): \(errDesc)")
                DispatchQueue.main.async {
                    self.markReady()
                }
            case .unknown:
                break
            @unknown default:
                break
            }
        }

        if enableVideoOutput {
            setVideoOutputEnabled(true)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.markReady()
        }
    }

    deinit {
        stop()
    }

    var isVideoOutputEnabled: Bool {
        videoOutput != nil
    }

    func setVideoOutputEnabled(_ enabled: Bool) {
        guard !isStopped else { return }
        if enabled {
            guard videoOutput == nil else { return }
            let outputAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: outputAttrs)
            self.videoOutput = output

            if let current = player.currentItem, !current.outputs.contains(output) {
                current.add(output)
            }
            self.itemObservation = player.observe(\.currentItem, options: [.new]) { [weak self] player, _ in
                guard let self = self, !self.isStopped, let out = self.videoOutput, let current = player.currentItem else {
                    return
                }
                if !current.outputs.contains(out) {
                    current.add(out)
                }
            }
        } else {
            itemObservation?.invalidate()
            itemObservation = nil
            if let out = videoOutput {
                for playerItem in player.items() {
                    if playerItem.outputs.contains(out) {
                        playerItem.remove(out)
                    }
                }
            }
            videoOutput = nil
            cachedPixelBuffer = nil
        }
    }

    func sharedPixelBuffer(lastSeenFrameID: UInt64) -> (buffer: CVPixelBuffer, frameID: UInt64, isNew: Bool)? {
        guard !isStopped, let out = videoOutput else { return nil }
        let itemTime = out.itemTime(forHostTime: CACurrentMediaTime())
        if itemTime.isValid, out.hasNewPixelBuffer(forItemTime: itemTime),
           let pb = out.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) {
            cachedPixelBuffer = pb
            cachedFrameID &+= 1
        }
        guard let buf = cachedPixelBuffer else { return nil }
        return (buf, cachedFrameID, cachedFrameID != lastSeenFrameID)
    }

    func whenReady(_ callback: @escaping () -> Void) {
        if isStopped { return }
        if isReady {
            callback()
        } else {
            readyCallbacks.append(callback)
        }
    }

    func applyAudio(isMuted: Bool, volume: Float) {
        player.isMuted = isMuted
        player.volume = volume
    }

    func play() {
        guard !isStopped else { return }
        isPlaying = true
        player.play()
    }

    func pause() {
        isPlaying = false
        player.pause()
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        isPlaying = false
        statusObservation?.invalidate()
        statusObservation = nil
        readyCallbacks.removeAll()
        setVideoOutputEnabled(false)
        player.pause()
        looper?.disableLooping()
        looper = nil
        player.removeAllItems()
    }

    private func markReady() {
        guard !isReady, !isStopped else { return }
        isReady = true
        statusObservation?.invalidate()
        statusObservation = nil
        let callbacks = readyCallbacks
        readyCallbacks.removeAll()
        for cb in callbacks {
            cb()
        }
    }
}

private final class PlayerLayerView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        configureLayerQuality()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        configureLayerQuality()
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
        configureLayerQuality()
        return fallback
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureLayerQuality()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        configureLayerQuality()
    }

    private func configureLayerQuality() {
        guard let avLayer = layer as? AVPlayerLayer else { return }
        avLayer.minificationFilter = .trilinear
        avLayer.magnificationFilter = .linear
        avLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
    }
}

final class WallpaperSlotView: NSView {
    private let bgView = PlayerLayerView(frame: .zero)
    private let blurView = NSVisualEffectView(frame: .zero)
    private let dimView = NSView(frame: .zero)
    private let fgView = PlayerLayerView(frame: .zero)
    private var metalView: MetalVideoView?

    private weak var currentSource: PlaybackSource?
    private var currentScaleMode: ScaleMode = .smartBlurPortrait
    private var currentSharpness: Float = 0.0
    private var isRenderingActive: Bool = true

    var isBlurBackdropActive: Bool {
        !blurView.isHidden && !(fgView.isHidden && (metalView?.isHidden ?? true))
    }

    var hasMetalViewAllocated: Bool {
        metalView != nil
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    private func setupViews() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor

        bgView.frame = bounds
        bgView.autoresizingMask = [.width, .height]
        bgView.playerLayer.videoGravity = .resizeAspectFill
        addSubview(bgView)

        blurView.frame = bounds
        blurView.autoresizingMask = [.width, .height]
        blurView.blendingMode = .withinWindow
        blurView.material = .fullScreenUI
        blurView.state = .active
        blurView.wantsLayer = true
        blurView.isHidden = true
        addSubview(blurView)

        dimView.frame = bounds
        dimView.autoresizingMask = [.width, .height]
        dimView.wantsLayer = true
        dimView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        dimView.isHidden = true
        addSubview(dimView)

        fgView.frame = bounds
        fgView.autoresizingMask = [.width, .height]
        fgView.playerLayer.videoGravity = .resizeAspect
        fgView.isHidden = true
        addSubview(fgView)
    }

    static func shouldUseBlurBackdrop(videoIsPortrait: Bool, viewSize: CGSize, scaleMode: ScaleMode) -> Bool {
        switch scaleMode {
        case .smartBlurPortrait:
            let viewIsPortrait = viewSize.height > viewSize.width
            return videoIsPortrait != viewIsPortrait
        case .aspectFitBlur:
            return true
        case .aspectFill:
            return false
        }
    }

    func configure(source: PlaybackSource?, scaleMode: ScaleMode, sharpness: Float = 0.0, active: Bool = true) {
        currentSource = source
        currentScaleMode = scaleMode
        currentSharpness = sharpness
        isRenderingActive = active
        applyConfiguration()
    }

    func updateScaleMode(_ scaleMode: ScaleMode) {
        currentScaleMode = scaleMode
        applyConfiguration()
    }

    func updateSharpness(_ sharpness: Float) {
        currentSharpness = sharpness
        applyConfiguration()
    }

    func setRenderingActive(_ active: Bool) {
        isRenderingActive = active
        if let mv = metalView, !mv.isHidden {
            mv.setActive(active)
        }
    }

    private func teardownMetalView() {
        if let mv = metalView {
            mv.configure(source: nil, contentModeFill: true, sharpness: 0, active: false)
            mv.removeFromSuperview()
            metalView = nil
        }
    }

    private func ensureMetalView() -> MetalVideoView? {
        if let mv = metalView { return mv }
        guard let created = MetalVideoView.makeIfSupported(frame: bounds) else { return nil }
        created.autoresizingMask = [.width, .height]
        addSubview(created)
        metalView = created
        return created
    }

    private func applyConfiguration() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let source = currentSource, !source.isStopped else {
            bgView.playerLayer.player = nil
            fgView.playerLayer.player = nil
            blurView.isHidden = true
            dimView.isHidden = true
            fgView.isHidden = true
            teardownMetalView()
            return
        }

        let useBlur = Self.shouldUseBlurBackdrop(
            videoIsPortrait: source.item.isPortrait,
            viewSize: bounds.size,
            scaleMode: currentScaleMode
        )
        let wantMetal = currentSharpness > 0.001

        if useBlur {
            bgView.playerLayer.player = source.player
            blurView.isHidden = false
            dimView.isHidden = false

            if wantMetal, let mv = ensureMetalView() {
                fgView.playerLayer.player = nil
                fgView.isHidden = true
                mv.isHidden = false
                mv.configure(source: source, contentModeFill: false, sharpness: currentSharpness, active: isRenderingActive)
            } else {
                teardownMetalView()
                fgView.playerLayer.player = source.player
                fgView.isHidden = false
            }
        } else {
            blurView.isHidden = true
            dimView.isHidden = true
            fgView.playerLayer.player = nil
            fgView.isHidden = true

            if wantMetal, let mv = ensureMetalView() {
                bgView.playerLayer.player = nil
                mv.isHidden = false
                mv.configure(source: source, contentModeFill: true, sharpness: currentSharpness, active: isRenderingActive)
            } else {
                teardownMetalView()
                bgView.playerLayer.player = source.player
            }
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bgView.frame = bounds
        blurView.frame = bounds
        dimView.frame = bounds
        fgView.frame = bounds
        metalView?.frame = bounds
        CATransaction.commit()

        if currentSource != nil && currentScaleMode == .smartBlurPortrait {
            applyConfiguration()
        }
    }
}

final class DesktopVideoWindow: NSWindow {
    static let desktopWindowLevel = Int(CGWindowLevelForKey(.desktopWindow))

    private let activeSlot = WallpaperSlotView(frame: .zero)
    private let incomingSlot = WallpaperSlotView(frame: .zero)
    private var transitionGeneration = 0
    private(set) weak var currentSource: PlaybackSource?

    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        level = NSWindow.Level(rawValue: Self.desktopWindowLevel)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        ignoresMouseEvents = true
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        canHide = false
        isReleasedWhenClosed = false

        let root = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor

        activeSlot.frame = root.bounds
        activeSlot.autoresizingMask = [.width, .height]
        incomingSlot.frame = root.bounds
        incomingSlot.autoresizingMask = [.width, .height]
        incomingSlot.alphaValue = 0
        incomingSlot.isHidden = true

        root.addSubview(activeSlot)
        root.addSubview(incomingSlot)
        contentView = root

        setFrame(screen.frame, display: true)
    }

    func display(
        source: PlaybackSource,
        scaleMode: ScaleMode,
        sharpness: Float,
        active: Bool,
        animated: Bool,
        completion: (() -> Void)? = nil
    ) {
        transitionGeneration += 1
        let gen = transitionGeneration

        if !animated || currentSource == nil {
            source.whenReady { [weak self] in
                guard let self = self, gen == self.transitionGeneration, !source.isStopped else {
                    completion?()
                    return
                }
                self.activeSlot.configure(source: source, scaleMode: scaleMode, sharpness: sharpness, active: active)
                self.activeSlot.alphaValue = 1
                self.incomingSlot.configure(source: nil, scaleMode: scaleMode, sharpness: sharpness, active: false)
                self.incomingSlot.alphaValue = 0
                self.incomingSlot.isHidden = true
                self.currentSource = source
                completion?()
            }
            return
        }

        source.whenReady { [weak self] in
            guard let self = self, gen == self.transitionGeneration, !source.isStopped else {
                completion?()
                return
            }
            self.incomingSlot.configure(source: source, scaleMode: scaleMode, sharpness: sharpness, active: active)
            self.incomingSlot.alphaValue = 0
            self.incomingSlot.isHidden = false

            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.8
                ctx.allowsImplicitAnimation = true
                self.incomingSlot.animator().alphaValue = 1.0
            }, completionHandler: { [weak self] in
                guard let self = self else {
                    completion?()
                    return
                }
                if gen == self.transitionGeneration {
                    self.activeSlot.configure(source: source, scaleMode: scaleMode, sharpness: sharpness, active: active)
                    self.incomingSlot.configure(source: nil, scaleMode: scaleMode, sharpness: sharpness, active: false)
                    self.incomingSlot.alphaValue = 0
                    self.incomingSlot.isHidden = true
                    self.currentSource = source
                }
                completion?()
            })
        }
    }

    func updateScaleMode(_ scaleMode: ScaleMode) {
        activeSlot.updateScaleMode(scaleMode)
        if !incomingSlot.isHidden {
            incomingSlot.updateScaleMode(scaleMode)
        }
    }

    func updateSharpness(_ sharpness: Float) {
        activeSlot.updateSharpness(sharpness)
        if !incomingSlot.isHidden {
            incomingSlot.updateSharpness(sharpness)
        }
    }

    func setRenderingActive(_ active: Bool) {
        activeSlot.setRenderingActive(active)
        if !incomingSlot.isHidden {
            incomingSlot.setRenderingActive(active)
        }
    }

    func clear() {
        transitionGeneration += 1
        activeSlot.configure(source: nil, scaleMode: .smartBlurPortrait, sharpness: 0, active: false)
        incomingSlot.configure(source: nil, scaleMode: .smartBlurPortrait, sharpness: 0, active: false)
        incomingSlot.isHidden = true
        currentSource = nil
    }
}
