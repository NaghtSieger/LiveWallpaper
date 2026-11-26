import AVFoundation
import Cocoa
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

final class StaticBackdropSyncer {
    let thumbnailsDir: URL
    private let settings: SettingsStore
    private let imageCache = NSCache<NSString, NSImage>()
    private let workQueue = DispatchQueue(label: "com.raphael.livewallpaper.thumbnails", qos: .utility, attributes: .concurrent)
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(libraryDir: URL, settings: SettingsStore) {
        self.thumbnailsDir = libraryDir.appendingPathComponent(".thumbnails", isDirectory: true)
        self.settings = settings
        self.imageCache.countLimit = 40
        self.imageCache.totalCostLimit = 64 * 1024 * 1024
        try? FileManager.default.createDirectory(at: thumbnailsDir, withIntermediateDirectories: true)
    }

    func thumbnailURL(for item: WallpaperItem) -> URL {
        thumbnailsDir.appendingPathComponent("\(item.id)_thumb.jpg")
    }

    func backdropURL(for item: WallpaperItem) -> URL {
        thumbnailsDir.appendingPathComponent("\(item.id)_backdrop.jpg")
    }

    func removeCachedImages(for itemID: String) {
        imageCache.removeObject(forKey: itemID as NSString)
        let thumb = thumbnailsDir.appendingPathComponent("\(itemID)_thumb.jpg")
        let backdrop = thumbnailsDir.appendingPathComponent("\(itemID)_backdrop.jpg")
        try? FileManager.default.removeItem(at: thumb)
        try? FileManager.default.removeItem(at: backdrop)
    }

    func loadOrGenerateThumbnail(for item: WallpaperItem, videoURL: URL, completion: @escaping (NSImage?) -> Void) {
        if let cached = imageCache.object(forKey: item.id as NSString) {
            completion(cached)
            return
        }

        let thumbURL = thumbnailURL(for: item)
        workQueue.async { [weak self] in
            guard let self = self else { return }
            if FileManager.default.fileExists(atPath: thumbURL.path),
               let img = NSImage(contentsOf: thumbURL) {
                self.imageCache.setObject(img, forKey: item.id as NSString)
                DispatchQueue.main.async { completion(img) }
                return
            }

            Self.extractFrame(from: videoURL, maxDimension: 640) { cgImage in
                guard let cgImage = cgImage else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }
                try? FileManager.default.createDirectory(at: self.thumbnailsDir, withIntermediateDirectories: true)
                Self.writeJPEG(cgImage: cgImage, to: thumbURL, quality: 0.84)
                let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                self.imageCache.setObject(nsImage, forKey: item.id as NSString)
                DispatchQueue.main.async { completion(nsImage) }
            }
        }
    }

    func generateBackdropIfNeeded(for item: WallpaperItem, videoURL: URL, completion: @escaping (URL?) -> Void) {
        let destURL = backdropURL(for: item)
        if FileManager.default.fileExists(atPath: destURL.path) {
            completion(destURL)
            return
        }

        workQueue.async { [weak self] in
            guard let self = self else { return }
            if FileManager.default.fileExists(atPath: destURL.path) {
                DispatchQueue.main.async { completion(destURL) }
                return
            }

            Self.extractFrame(from: videoURL, maxDimension: 2560) { cgImage in
                guard let cgImage = cgImage else {
                    DispatchQueue.main.async { completion(nil) }
                    return
                }

                let finalCG: CGImage
                if item.isPortrait, let composed = Self.composePortraitBackdrop(from: cgImage) {
                    finalCG = composed
                } else {
                    finalCG = cgImage
                }

                try? FileManager.default.createDirectory(at: self.thumbnailsDir, withIntermediateDirectories: true)
                let wrote = Self.writeJPEG(cgImage: finalCG, to: destURL, quality: 0.9)
                DispatchQueue.main.async {
                    completion(wrote ? destURL : nil)
                }
            }
        }
    }

    func syncBackdrop(item: WallpaperItem, videoURL: URL, for info: ScreenInfo) {
        guard settings.syncStaticBackdrop else { return }
        let screen = info.screen
        let screenKey = info.key
        let currentURL = NSWorkspace.shared.desktopImageURL(for: screen)
        Self.backupOriginalBackdropIfNeeded(screenKey: screenKey, currentDesktopURL: currentURL, settings: settings)

        generateBackdropIfNeeded(for: item, videoURL: videoURL) { backdropURL in
            guard let backdropURL = backdropURL, self.settings.syncStaticBackdrop else { return }
            // Confirm screen is still connected
            guard NSScreen.screens.contains(where: { $0 === screen }) else { return }
            let activeURL = NSWorkspace.shared.desktopImageURL(for: screen)
            if activeURL?.standardizedFileURL == backdropURL.standardizedFileURL {
                return
            }
            let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: true
            ]
            do {
                try NSWorkspace.shared.setDesktopImageURL(backdropURL, for: screen, options: options)
            } catch {
                AppLog.error("Failed to sync static backdrop for \(screenKey): \(error.localizedDescription)")
            }
        }
    }

    @discardableResult
    func restoreOriginalBackdrops(screens: [ScreenInfo]) -> Int {
        let backups = settings.originalDesktopBackdrops
        var restored = 0
        for info in screens {
            guard let path = backups[info.key] else { continue }
            let fileURL = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            let options: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: true
            ]
            do {
                try NSWorkspace.shared.setDesktopImageURL(fileURL, for: info.screen, options: options)
                restored += 1
            } catch {
                AppLog.error("Failed to restore desktop image for \(info.key): \(error.localizedDescription)")
            }
        }
        return restored
    }

    static func backupOriginalBackdropIfNeeded(
        screenKey: String,
        currentDesktopURL: URL?,
        settings: SettingsStore
    ) {
        var existing = settings.originalDesktopBackdrops
        guard existing[screenKey] == nil, let url = currentDesktopURL else { return }
        guard !url.path.contains("/.thumbnails/") else { return }
        existing[screenKey] = url.path
        settings.originalDesktopBackdrops = existing
    }

    static func composePortraitBackdrop(
        from cgImage: CGImage,
        targetSize: CGSize = CGSize(width: 2560, height: 1440)
    ) -> CGImage? {
        let targetRect = CGRect(origin: .zero, size: targetSize)
        let inputCI = CIImage(cgImage: cgImage)
        let srcSize = inputCI.extent.size
        guard srcSize.width > 0, srcSize.height > 0 else { return nil }

        // Background: aspect-fill + Gaussian blur + subtle dark dim
        let fillScale = max(targetSize.width / srcSize.width, targetSize.height / srcSize.height)
        let bgScaled = inputCI.transformed(by: CGAffineTransform(scaleX: fillScale, y: fillScale))
        let bgOffsetX = (targetSize.width - bgScaled.extent.width) / 2.0 - bgScaled.extent.origin.x
        let bgOffsetY = (targetSize.height - bgScaled.extent.height) / 2.0 - bgScaled.extent.origin.y
        let bgCentered = bgScaled.transformed(by: CGAffineTransform(translationX: bgOffsetX, y: bgOffsetY))

        let blurred = bgCentered
            .clampedToExtent()
            .applyingGaussianBlur(sigma: 42)
            .cropped(to: targetRect)

        let dimOverlay = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0.28)).cropped(to: targetRect)
        let darkenedBG = dimOverlay.composited(over: blurred)

        // Foreground: aspect-fit sharp centered image
        let fitScale = min(targetSize.width / srcSize.width, targetSize.height / srcSize.height)
        let fgScaled = inputCI.transformed(by: CGAffineTransform(scaleX: fitScale, y: fitScale))
        let fgOffsetX = (targetSize.width - fgScaled.extent.width) / 2.0 - fgScaled.extent.origin.x
        let fgOffsetY = (targetSize.height - fgScaled.extent.height) / 2.0 - fgScaled.extent.origin.y
        let fgCentered = fgScaled.transformed(by: CGAffineTransform(translationX: fgOffsetX, y: fgOffsetY))

        let composed = fgCentered.composited(over: darkenedBG).cropped(to: targetRect)
        return ciContext.createCGImage(composed, from: targetRect)
    }

    private static func extractFrame(from videoURL: URL, maxDimension: CGFloat, completion: @escaping (CGImage?) -> Void) {
        let asset = AVURLAsset(url: videoURL)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxDimension, height: maxDimension)
        gen.generateCGImageAsynchronously(for: CMTime(seconds: 0.5, preferredTimescale: 600)) { img, _, err in
            if let img = img {
                completion(img)
            } else {
                // Fallback to t = 0 for very short clips
                gen.generateCGImageAsynchronously(for: .zero) { img0, _, err0 in
                    if img0 == nil {
                        AppLog.error("Thumbnail extract failed for \(videoURL.lastPathComponent): \(err0?.localizedDescription ?? err?.localizedDescription ?? "unknown")")
                    }
                    completion(img0)
                }
            }
        }
    }

    @discardableResult
    private static func writeJPEG(cgImage: CGImage, to url: URL, quality: CGFloat) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return false
        }
        let props = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(dest, cgImage, props)
        return CGImageDestinationFinalize(dest)
    }
}
