import AVFoundation
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ObjectiveC
import VideoToolbox

enum FrameInterpolationError: LocalizedError {
    case unsupportedOS
    case hardwareUnsupported
    case cancelled
    case invalidVideoTrack
    case readerFailed(String)
    case writerFailed(String)
    case processorFailed(String)
    case backupNotFound

    var errorDescription: String? {
        switch self {
        case .unsupportedOS:
            return "原生硬件光流补帧需要 macOS 15.4 或更高版本。"
        case .hardwareUnsupported:
            return "当前硬件不支持 VideoToolbox 光流补帧。"
        case .cancelled:
            return "已取消补帧。"
        case .invalidVideoTrack:
            return "无法读取有效视频轨道或分辨率无效。"
        case .readerFailed(let msg):
            return "视频解码失败：\(msg)"
        case .writerFailed(let msg):
            return "视频编码写入失败：\(msg)"
        case .processorFailed(let msg):
            return "硬件光流处理失败：\(msg)"
        case .backupNotFound:
            return "未找到该壁纸的原始视频备份。"
        }
    }
}

struct PlannedFrameOutput: Equatable {
    let pts: CMTime
    /// `nil` means pass through the source frame directly without optical-flow blending.
    let phase: Float?
}

enum FrameInterpolator {
    private static var isRunningInVirtualMachine: Bool {
        var hvPresent: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.hv_vmm_present", &hvPresent, &size, nil, 0) == 0 else {
            return false
        }
        return hvPresent == 1
    }

    static var isAvailable: Bool {
        guard #available(macOS 15.4, *), !isRunningInVirtualMachine else { return false }
        let cls: AnyClass = VTFrameRateConversionConfiguration.self
        for name in ["isSupported", "processorSupported"] {
            let sel = NSSelectorFromString(name)
            if let method = class_getClassMethod(cls, sel) {
                let imp = method_getImplementation(method)
                typealias BoolClassGetter = @convention(c) (AnyClass, Selector) -> Bool
                let getter = unsafeBitCast(imp, to: BoolClassGetter.self)
                return getter(cls, sel)
            }
        }
        return false
    }

    static func frameStep(targetFPS: Int) -> CMTime {
        let clamped = max(1, targetFPS)
        if 600 % clamped == 0 {
            return CMTime(value: Int64(600 / clamped), timescale: 600)
        }
        return CMTime(value: 1, timescale: CMTimeScale(clamped))
    }

    static func planIntervalOutputs(
        t0: CMTime,
        t1: CMTime,
        startPTS: CMTime,
        step: CMTime,
        nextOutputIndex: inout Int64
    ) -> [PlannedFrameOutput] {
        let dt = t1.seconds - t0.seconds
        guard dt > 0.0001 else { return [] }

        var result: [PlannedFrameOutput] = []
        let cutoff = t1.seconds - 0.0005

        while true {
            let candidate = CMTimeAdd(startPTS, CMTimeMultiply(step, multiplier: Int32(nextOutputIndex)))
            if candidate.seconds >= cutoff {
                break
            }
            let rawPhase = Float((candidate.seconds - t0.seconds) / dt)
            if rawPhase > 0.999 {
                break
            }
            if rawPhase < 0.001 {
                result.append(PlannedFrameOutput(pts: candidate, phase: nil))
            } else {
                let clamped = min(0.999, max(0.001, rawPhase))
                result.append(PlannedFrameOutput(pts: candidate, phase: clamped))
            }
            nextOutputIndex += 1
        }
        return result
    }

    static func targetBitRate(width: Int, height: Int, targetFPS: Int) -> Int {
        let raw = Double(max(1, width * height)) * Double(max(1, targetFPS)) * 0.17
        return max(12_000_000, min(65_000_000, Int(raw.rounded())))
    }

    static func interpolateVideo(
        inputURL: URL,
        outputURL: URL,
        targetFPS: Int,
        isCancelled: @escaping () -> Bool,
        onProgress: @escaping (Double) -> Void
    ) throws {
        guard #available(macOS 15.4, *) else {
            throw FrameInterpolationError.unsupportedOS
        }
        guard Self.isAvailable else {
            throw FrameInterpolationError.hardwareUnsupported
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        let asset = AVURLAsset(url: inputURL)
        let metadata = try loadAssetMetadata(asset: asset)
        let width = metadata.codedWidth
        let height = metadata.codedHeight
        guard width > 0 && height > 0 else {
            throw FrameInterpolationError.invalidVideoTrack
        }

        guard let config = VTFrameRateConversionConfiguration(
            frameWidth: width,
            frameHeight: height,
            usePrecomputedFlow: false,
            qualityPrioritization: .quality,
            revision: .revision1
        ) else {
            throw FrameInterpolationError.hardwareUnsupported
        }

        let videoReader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(
            track: metadata.videoTrack,
            outputSettings: config.sourcePixelBufferAttributes
        )
        videoOutput.alwaysCopiesSampleData = false
        guard videoReader.canAdd(videoOutput) else {
            throw FrameInterpolationError.readerFailed("无法添加视频解码输出。")
        }
        videoReader.add(videoOutput)

        var audioReader: AVAssetReader?
        var audioOutput: AVAssetReaderTrackOutput?
        if let audioTrack = metadata.audioTrack {
            let aReader = try AVAssetReader(asset: asset)
            let aOut = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            aOut.alwaysCopiesSampleData = false
            if aReader.canAdd(aOut) {
                aReader.add(aOut)
                audioReader = aReader
                audioOutput = aOut
            }
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let bitrate = targetBitRate(width: width, height: height, targetFPS: targetFPS)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate,
                AVVideoExpectedSourceFrameRateKey: targetFPS,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel
            ]
        ]

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = metadata.preferredTransform
        guard writer.canAdd(videoInput) else {
            throw FrameInterpolationError.writerFailed("无法添加 HEVC 视频编码器输入。")
        }
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: config.destinationPixelBufferAttributes
        )

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let aIn = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: metadata.audioFormatHint
            )
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            } else {
                audioReader = nil
                audioOutput = nil
            }
        }

        guard videoReader.startReading() else {
            throw FrameInterpolationError.readerFailed(videoReader.error?.localizedDescription ?? "无法启动视频解码器。")
        }
        if let aReader = audioReader, !aReader.startReading() {
            throw FrameInterpolationError.readerFailed(aReader.error?.localizedDescription ?? "无法启动音频解码器。")
        }
        guard writer.startWriting() else {
            videoReader.cancelReading()
            audioReader?.cancelReading()
            throw FrameInterpolationError.writerFailed(writer.error?.localizedDescription ?? "无法启动视频写入器。")
        }

        var cleanupOnExit = true
        defer {
            if cleanupOnExit {
                videoReader.cancelReading()
                audioReader?.cancelReading()
                writer.cancelWriting()
                try? fm.removeItem(at: outputURL)
            }
        }

        guard let firstSample = videoOutput.copyNextSampleBuffer(),
              let firstBuffer = CMSampleBufferGetImageBuffer(firstSample) else {
            if videoReader.status == .failed, let err = videoReader.error {
                throw FrameInterpolationError.readerFailed(err.localizedDescription)
            }
            throw FrameInterpolationError.invalidVideoTrack
        }

        let startPTS = CMSampleBufferGetPresentationTimeStamp(firstSample)
        writer.startSession(atSourceTime: startPTS)

        let audioGroup = DispatchGroup()
        if let aOut = audioOutput, let aIn = audioInput {
            audioGroup.enter()
            let audioQueue = DispatchQueue(label: "com.raphael.livewallpaper.interpolate.audio", qos: .utility)
            var finished = false
            aIn.requestMediaDataWhenReady(on: audioQueue) {
                while aIn.isReadyForMoreMediaData && !finished {
                    if isCancelled() {
                        finished = true
                        aIn.markAsFinished()
                        audioGroup.leave()
                        return
                    }
                    if let sample = aOut.copyNextSampleBuffer() {
                        if !aIn.append(sample) {
                            finished = true
                            aIn.markAsFinished()
                            audioGroup.leave()
                            return
                        }
                    } else {
                        finished = true
                        aIn.markAsFinished()
                        audioGroup.leave()
                        return
                    }
                }
            }
        }

        var destPool: CVPixelBufferPool?
        let poolStatus = CVPixelBufferPoolCreate(
            nil,
            [kCVPixelBufferPoolMinimumBufferCountKey: 8] as CFDictionary,
            config.destinationPixelBufferAttributes as CFDictionary,
            &destPool
        )
        guard poolStatus == kCVReturnSuccess, let pool = destPool else {
            throw FrameInterpolationError.processorFailed("无法创建像素缓冲池 (\(poolStatus))。")
        }

        let processor = VTFrameProcessor()
        do {
            try processor.startSession(configuration: config)
        } catch {
            throw FrameInterpolationError.processorFailed(error.localizedDescription)
        }
        defer { processor.endSession() }

        let step = frameStep(targetFPS: targetFPS)
        let totalDuration = max(0.001, metadata.durationSeconds)
        var nextOutputIndex: Int64 = 0
        var prevBuffer = firstBuffer
        var prevPTS = startPTS

        while true {
            if isCancelled() {
                throw FrameInterpolationError.cancelled
            }

            var nextSampleOpt: CMSampleBuffer?
            autoreleasepool {
                nextSampleOpt = videoOutput.copyNextSampleBuffer()
            }
            guard let nextSample = nextSampleOpt else {
                break
            }
            guard let nextBuffer = CMSampleBufferGetImageBuffer(nextSample) else {
                continue
            }
            let nextPTS = CMSampleBufferGetPresentationTimeStamp(nextSample)
            if CMTimeCompare(nextPTS, prevPTS) <= 0 {
                continue
            }

            try autoreleasepool {
                let planned = planIntervalOutputs(
                    t0: prevPTS,
                    t1: nextPTS,
                    startPTS: startPTS,
                    step: step,
                    nextOutputIndex: &nextOutputIndex
                )

                var passthroughs: [PlannedFrameOutput] = []
                var interpolated: [PlannedFrameOutput] = []
                for entry in planned {
                    if entry.phase == nil {
                        passthroughs.append(entry)
                    } else {
                        interpolated.append(entry)
                    }
                }

                for entry in passthroughs {
                    try appendPixelBuffer(
                        prevBuffer,
                        pts: entry.pts,
                        to: adaptor,
                        input: videoInput,
                        writer: writer,
                        isCancelled: isCancelled
                    )
                }

                if !interpolated.isEmpty {
                    guard let srcFrame = VTFrameProcessorFrame(buffer: prevBuffer, presentationTimeStamp: prevPTS),
                          let nxtFrame = VTFrameProcessorFrame(buffer: nextBuffer, presentationTimeStamp: nextPTS) else {
                        throw FrameInterpolationError.processorFailed("无法包装 IOSurface 源视频帧。")
                    }

                    var destBuffers: [CVPixelBuffer] = []
                    var destFrames: [VTFrameProcessorFrame] = []
                    var phases: [Float] = []
                    destBuffers.reserveCapacity(interpolated.count)
                    destFrames.reserveCapacity(interpolated.count)
                    phases.reserveCapacity(interpolated.count)

                    for entry in interpolated {
                        var outPB: CVPixelBuffer?
                        let status = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
                        guard status == kCVReturnSuccess, let unwrappedPB = outPB else {
                            throw FrameInterpolationError.processorFailed("分配输出像素缓冲失败 (\(status))。")
                        }
                        guard let frame = VTFrameProcessorFrame(buffer: unwrappedPB, presentationTimeStamp: entry.pts) else {
                            throw FrameInterpolationError.processorFailed("无法包装输出帧。")
                        }
                        destBuffers.append(unwrappedPB)
                        destFrames.append(frame)
                        phases.append(entry.phase ?? 0.5)
                    }

                    guard let params = VTFrameRateConversionParameters(
                        sourceFrame: srcFrame,
                        nextFrame: nxtFrame,
                        opticalFlow: nil,
                        interpolationPhase: phases,
                        submissionMode: .sequential,
                        destinationFrames: destFrames
                    ) else {
                        throw FrameInterpolationError.processorFailed("无法构建 VTFrameRateConversionParameters。")
                    }

                    let sem = DispatchSemaphore(value: 0)
                    var procErr: Error?
                    processor.process(parameters: params) { _, err in
                        procErr = err
                        sem.signal()
                    }
                    sem.wait()
                    if let procErr = procErr {
                        throw FrameInterpolationError.processorFailed(procErr.localizedDescription)
                    }

                    for (idx, entry) in interpolated.enumerated() {
                        let outPB = destBuffers[idx]
                        CVBufferPropagateAttachments(prevBuffer, outPB)
                        try appendPixelBuffer(
                            outPB,
                            pts: entry.pts,
                            to: adaptor,
                            input: videoInput,
                            writer: writer,
                            isCancelled: isCancelled
                        )
                    }
                }
            }

            prevBuffer = nextBuffer
            prevPTS = nextPTS
            let frac = min(0.98, max(0.0, (prevPTS.seconds - startPTS.seconds) / totalDuration))
            onProgress(frac)
        }

        if videoReader.status == .failed, let err = videoReader.error {
            throw FrameInterpolationError.readerFailed(err.localizedDescription)
        }

        // Tail ticks covered by the final source frame, bounded to one source frame interval.
        let endSeconds = startPTS.seconds + totalDuration
        let maxTailFrames = max(1, Int(ceil(Double(targetFPS) / max(1.0, metadata.nominalFPS))))
        var tailWritten = 0
        while tailWritten < maxTailFrames {
            if isCancelled() { throw FrameInterpolationError.cancelled }
            let candidate = CMTimeAdd(startPTS, CMTimeMultiply(step, multiplier: Int32(nextOutputIndex)))
            if candidate.seconds >= endSeconds - 0.0005 {
                break
            }
            try appendPixelBuffer(
                prevBuffer,
                pts: candidate,
                to: adaptor,
                input: videoInput,
                writer: writer,
                isCancelled: isCancelled
            )
            nextOutputIndex += 1
            tailWritten += 1
        }

        videoInput.markAsFinished()
        audioGroup.wait()

        if isCancelled() {
            throw FrameInterpolationError.cancelled
        }

        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            finishSem.signal()
        }
        finishSem.wait()

        guard writer.status == .completed else {
            throw FrameInterpolationError.writerFailed(writer.error?.localizedDescription ?? "未知编码写入错误。")
        }

        cleanupOnExit = false
        onProgress(1.0)
    }

    private struct LoadedAssetMetadata {
        let videoTrack: AVAssetTrack
        let codedWidth: Int
        let codedHeight: Int
        let preferredTransform: CGAffineTransform
        let nominalFPS: Double
        let durationSeconds: Double
        let audioTrack: AVAssetTrack?
        let audioFormatHint: CMFormatDescription?
    }

    private static func loadAssetMetadata(asset: AVURLAsset) throws -> LoadedAssetMetadata {
        let sem = DispatchSemaphore(value: 0)
        var loaded: LoadedAssetMetadata?
        var loadError: Error?

        Task {
            do {
                let vTracks = try await asset.loadTracks(withMediaType: .video)
                guard let vTrack = vTracks.first else {
                    throw FrameInterpolationError.invalidVideoTrack
                }
                let naturalSize = try await vTrack.load(.naturalSize)
                let transform = try await vTrack.load(.preferredTransform)
                let rate = try await vTrack.load(.nominalFrameRate)
                let dur = try await asset.load(.duration)
                let aTracks = try await asset.loadTracks(withMediaType: .audio)
                let aTrack = aTracks.first
                var aHint: CMFormatDescription?
                if let aTrack = aTrack {
                    let descs = try await aTrack.load(.formatDescriptions)
                    aHint = descs.first
                }
                loaded = LoadedAssetMetadata(
                    videoTrack: vTrack,
                    codedWidth: max(0, Int(naturalSize.width.rounded())),
                    codedHeight: max(0, Int(naturalSize.height.rounded())),
                    preferredTransform: transform,
                    nominalFPS: rate > 0 ? Double(rate) : 30.0,
                    durationSeconds: dur.isNumeric ? max(0.0, dur.seconds) : 0.0,
                    audioTrack: aTrack,
                    audioFormatHint: aHint
                )
            } catch {
                loadError = error
            }
            sem.signal()
        }
        sem.wait()

        if let loadError = loadError {
            throw loadError
        }
        guard let result = loaded else {
            throw FrameInterpolationError.invalidVideoTrack
        }
        return result
    }

    private static func appendPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        to adaptor: AVAssetWriterInputPixelBufferAdaptor,
        input: AVAssetWriterInput,
        writer: AVAssetWriter,
        isCancelled: () -> Bool
    ) throws {
        while !input.isReadyForMoreMediaData {
            if isCancelled() {
                throw FrameInterpolationError.cancelled
            }
            if writer.status == .failed || writer.status == .cancelled {
                throw FrameInterpolationError.writerFailed(writer.error?.localizedDescription ?? "写入器意外终止。")
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        if !adaptor.append(pixelBuffer, withPresentationTime: pts) {
            throw FrameInterpolationError.writerFailed(writer.error?.localizedDescription ?? "无法写入视频帧。")
        }
    }
}

final class FrameInterpolationManager {
    private let queue = DispatchQueue(label: "com.raphael.livewallpaper.interpolate", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    private func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func resetCancel() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }

    func interpolate(
        items: [WallpaperItem],
        library: WallpaperLibrary,
        targetFPS: Int,
        onItemStart: @escaping (Int, Int, WallpaperItem) -> Void,
        onProgress: @escaping (Double) -> Void,
        onItemFinished: @escaping (WallpaperItem) -> Void,
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        guard !items.isEmpty else {
            completion(.success(0))
            return
        }
        resetCancel()
        let libraryDir = library.libraryDir

        queue.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            do {
                try fm.createDirectory(at: library.originalsDir, withIntermediateDirectories: true)
                var completedCount = 0

                for (index, item) in items.enumerated() {
                    if self.isCancelled() {
                        throw FrameInterpolationError.cancelled
                    }
                    onItemStart(index, items.count, item)

                    let activeURL = item.fileURL(in: libraryDir)
                    let backupURL = library.originalBackupURL(for: item)
                    let hasBackup = fm.fileExists(atPath: backupURL.path)
                    let sourceURL = hasBackup ? backupURL : activeURL
                    let tempURL = libraryDir.appendingPathComponent(".\(item.id)_interp_\(UUID().uuidString).mp4")

                    try FrameInterpolator.interpolateVideo(
                        inputURL: sourceURL,
                        outputURL: tempURL,
                        targetFPS: targetFPS,
                        isCancelled: { [weak self] in self?.isCancelled() ?? true },
                        onProgress: { frac in
                            let overall = (Double(index) + frac) / Double(items.count)
                            onProgress(overall)
                        }
                    )

                    if !hasBackup {
                        let tmpBackupURL = library.originalsDir.appendingPathComponent(".\(item.filename).bak_tmp")
                        if fm.fileExists(atPath: tmpBackupURL.path) {
                            try? fm.removeItem(at: tmpBackupURL)
                        }
                        try fm.copyItem(at: activeURL, to: tmpBackupURL)
                        _ = try fm.replaceItemAt(backupURL, withItemAt: tmpBackupURL)
                    }

                    _ = try fm.replaceItemAt(activeURL, withItemAt: tempURL)

                    let probed = library.probeVideoMetadata(for: activeURL)
                    let origFps = item.originalFps ?? item.fps
                    let updated = WallpaperItem(
                        id: item.id,
                        filename: item.filename,
                        title: item.title,
                        width: probed.width,
                        height: probed.height,
                        fps: probed.fps,
                        duration: probed.duration,
                        codec: "hevc",
                        codecTag: "hvc1",
                        hasAudio: probed.hasAudio,
                        isPortrait: probed.height > probed.width,
                        source: item.source,
                        originalFps: origFps
                    )

                    let updateSem = DispatchSemaphore(value: 0)
                    var updateErr: Error?
                    DispatchQueue.main.async {
                        do {
                            try library.updateItem(updated)
                            onItemFinished(updated)
                        } catch {
                            updateErr = error
                        }
                        updateSem.signal()
                    }
                    updateSem.wait()
                    if let updateErr = updateErr {
                        throw updateErr
                    }

                    completedCount += 1
                    AppLog.info("Interpolated \(item.filename) -> \(Int(probed.fps.rounded()))fps (original: \(Int(origFps.rounded()))fps)")
                }

                onProgress(1.0)
                DispatchQueue.main.async {
                    completion(.success(completedCount))
                }
            } catch {
                DispatchQueue.main.async {
                    completion(.failure(error))
                }
            }
        }
    }

    func revert(item: WallpaperItem, library: WallpaperLibrary) throws -> WallpaperItem {
        let fm = FileManager.default
        let backupURL = library.originalBackupURL(for: item)
        guard fm.fileExists(atPath: backupURL.path) else {
            throw FrameInterpolationError.backupNotFound
        }

        let activeURL = library.url(for: item)
        let tempCopy = library.libraryDir.appendingPathComponent(".\(item.id)_revert_\(UUID().uuidString).mp4")
        if fm.fileExists(atPath: tempCopy.path) {
            try? fm.removeItem(at: tempCopy)
        }
        try fm.copyItem(at: backupURL, to: tempCopy)
        _ = try fm.replaceItemAt(activeURL, withItemAt: tempCopy)
        try? fm.removeItem(at: backupURL)

        let probed = library.probeVideoMetadata(for: activeURL)
        let restored = WallpaperItem(
            id: item.id,
            filename: item.filename,
            title: item.title,
            width: probed.width,
            height: probed.height,
            fps: item.originalFps ?? probed.fps,
            duration: probed.duration,
            codec: nil,
            codecTag: nil,
            hasAudio: probed.hasAudio,
            isPortrait: probed.height > probed.width,
            source: item.source,
            originalFps: nil
        )
        try library.updateItem(restored)
        AppLog.info("Reverted \(item.filename) back to original \(Int(restored.fps.rounded()))fps")
        return restored
    }
}
