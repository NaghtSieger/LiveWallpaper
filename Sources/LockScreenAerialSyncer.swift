import AVFoundation
import Cocoa
import CoreMedia
import Darwin
import Foundation

struct DisplayLockScreenAssignment: Equatable {
    let displayUUID: String
    let isMain: Bool
    let item: WallpaperItem
    let videoURL: URL
}

final class LockScreenAerialSyncer {
    static let preferredAssetID = "6D6834A4-2F0F-479A-B053-7D4DC5CB8EB7"

    let libraryDir: URL
    let aerialCacheDir: URL
    let backupDir: URL
    let videosDir: URL
    let entriesManifestURL: URL
    let indexPlistURL: URL
    let availableSlotIDs: [String]
    let slotSourceURLByID: [String: String]
    private let settings: SettingsStore
    private let syncQueue = DispatchQueue(label: "com.raphael.livewallpaper.lockscreen", qos: .utility)

    private var lastSyncedByDisplayUUID: [String: String] = [:]
    private var lastWrittenItemBySlot: [String: String] = [:]
    private var generation: UInt64 = 0

    init(libraryDir: URL, settings: SettingsStore) {
        self.libraryDir = libraryDir
        self.settings = settings
        self.aerialCacheDir = libraryDir.appendingPathComponent(".aerial_cache", isDirectory: true)
        self.backupDir = libraryDir.appendingPathComponent(".aerial_backup", isDirectory: true)

        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.wallpaper", isDirectory: true)
        self.videosDir = appSupport.appendingPathComponent("aerials/videos", isDirectory: true)
        self.entriesManifestURL = appSupport.appendingPathComponent("aerials/manifest/entries.json")
        self.indexPlistURL = appSupport.appendingPathComponent("Store/Index.plist")
        self.availableSlotIDs = Self.resolveAvailableSlotIDs(videosDir: videosDir, entriesManifestURL: entriesManifestURL)
        self.slotSourceURLByID = Self.resolveSlotSourceURLs(entriesManifestURL: entriesManifestURL)
    }

    var targetAssetID: String {
        availableSlotIDs.first ?? Self.preferredAssetID
    }

    private var createdSlotsURL: URL {
        backupDir.appendingPathComponent("created_slots.json")
    }

    private var backupPlistURL: URL {
        backupDir.appendingPathComponent("original_Index.plist")
    }

    var hasBackup: Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: backupPlistURL.path) || fm.fileExists(atPath: createdSlotsURL.path) {
            return true
        }
        if let files = try? fm.contentsOfDirectory(atPath: backupDir.path) {
            return files.contains { $0.hasPrefix("original_") && $0.hasSuffix(".mov") }
        }
        return false
    }

    func cachedMovURL(for item: WallpaperItem) -> URL {
        aerialCacheDir.appendingPathComponent("\(item.id).mov")
    }

    func removeCachedAerial(for itemID: String) {
        try? FileManager.default.removeItem(at: aerialCacheDir.appendingPathComponent("\(itemID).mov"))
        syncQueue.async { [weak self] in
            guard let self = self else { return }
            self.lastSyncedByDisplayUUID = self.lastSyncedByDisplayUUID.filter { $0.value != itemID }
            self.lastWrittenItemBySlot = self.lastWrittenItemBySlot.filter { $0.value != itemID }
        }
    }

    func syncLockScreen(to item: WallpaperItem, videoURL: URL) {
        syncLockScreen(assignments: [
            DisplayLockScreenAssignment(displayUUID: "DEFAULT", isMain: true, item: item, videoURL: videoURL)
        ])
    }

    func syncLockScreen(assignments: [DisplayLockScreenAssignment]) {
        guard settings.syncLockScreenAerial, !assignments.isEmpty else { return }
        guard FileManager.default.fileExists(atPath: indexPlistURL.path) else {
            AppLog.error("Wallpaper Store/Index.plist missing; skipping lock screen sync.")
            return
        }

        syncQueue.async { [weak self] in
            guard let self = self, self.settings.syncLockScreenAerial else { return }
            self.generation &+= 1
            let expectedGen = self.generation

            let desiredMap = Dictionary(assignments.map { ($0.displayUUID, $0.item.id) }, uniquingKeysWith: { _, latest in latest })
            let plan = Self.assignSlots(for: assignments, availableSlotIDs: self.availableSlotIDs)

            if desiredMap == self.lastSyncedByDisplayUUID &&
               plan.itemBySlotID.allSatisfy({
                   self.lastWrittenItemBySlot[$0.key] == $0.value.item.id &&
                   Self.hasHEVCTemporalLevelInfo(at: self.videosDir.appendingPathComponent("\($0.key).mov"))
               }) {
                self.ensureIndexPlistMatches(slotByDisplayUUID: plan.slotByDisplayUUID, defaultAssetID: plan.defaultSlotID)
                return
            }

            let fm = FileManager.default
            try? fm.createDirectory(at: self.videosDir, withIntermediateDirectories: true)

            for (slotID, assignment) in plan.itemBySlotID.sorted(by: { $0.key < $1.key }) {
                guard expectedGen == self.generation, self.settings.syncLockScreenAerial else { return }
                let slotURL = self.videosDir.appendingPathComponent("\(slotID).mov")
                self.backupSlotIfNeeded(assetID: slotID)

                guard let movURL = self.prepareAerialMovSync(for: assignment.item, videoURL: assignment.videoURL) else {
                    continue
                }
                guard expectedGen == self.generation, self.settings.syncLockScreenAerial else { return }

                let slotNeedsUpgrade = self.lastWrittenItemBySlot[slotID] != assignment.item.id ||
                    !fm.fileExists(atPath: slotURL.path) ||
                    !Self.hasHEVCTemporalLevelInfo(at: slotURL)
                if slotNeedsUpgrade {
                    do {
                        try Self.replaceFilePreserving0600(from: movURL, to: slotURL)
                        Self.ensureAerialXattrs(on: slotURL, sourceURL: self.slotSourceURLByID[slotID])
                        self.lastWrittenItemBySlot[slotID] = assignment.item.id
                    } catch {
                        AppLog.error("Failed updating Aerial slot \(slotID): \(error.localizedDescription)")
                    }
                } else {
                    Self.ensureAerialXattrs(on: slotURL, sourceURL: self.slotSourceURLByID[slotID])
                }
            }

            guard expectedGen == self.generation, self.settings.syncLockScreenAerial else { return }
            self.applyIndexPlistAndReload(
                slotByDisplayUUID: plan.slotByDisplayUUID,
                defaultAssetID: plan.defaultSlotID,
                desiredMap: desiredMap,
                slotCount: plan.itemBySlotID.count
            )
        }
    }

    func restoreOriginalLockScreen(completion: ((Bool) -> Void)? = nil) {
        syncQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion?(false) }
                return
            }
            self.generation &+= 1
            self.lastSyncedByDisplayUUID.removeAll()
            self.lastWrittenItemBySlot.removeAll()
            var restoredAnything = false
            let fm = FileManager.default

            if let backupFiles = try? fm.contentsOfDirectory(at: self.backupDir, includingPropertiesForKeys: nil) {
                for srcURL in backupFiles {
                    let name = srcURL.lastPathComponent
                    guard name.hasPrefix("original_") && name.hasSuffix(".mov") else { continue }
                    let assetID = String(name.dropFirst("original_".count).dropLast(".mov".count))
                    guard !assetID.isEmpty else { continue }
                    let dstURL = self.videosDir.appendingPathComponent("\(assetID).mov")
                    do {
                        try Self.replaceFilePreserving0600(from: srcURL, to: dstURL)
                        restoredAnything = true
                    } catch {
                        AppLog.error("Failed to restore Aerial slot \(assetID): \(error.localizedDescription)")
                    }
                }
            }

            let createdIDs = self.loadCreatedSlotIDs()
            for slotID in createdIDs {
                let dstURL = self.videosDir.appendingPathComponent("\(slotID).mov")
                if fm.fileExists(atPath: dstURL.path) {
                    try? fm.removeItem(at: dstURL)
                    restoredAnything = true
                }
            }
            if fm.fileExists(atPath: self.createdSlotsURL.path) {
                try? fm.removeItem(at: self.createdSlotsURL)
            }

            if fm.fileExists(atPath: self.backupPlistURL.path) {
                do {
                    try Self.replaceFilePreserving0600(from: self.backupPlistURL, to: self.indexPlistURL)
                    restoredAnything = true
                } catch {
                    AppLog.error("Failed to restore original Index.plist: \(error.localizedDescription)")
                }
            }

            if restoredAnything {
                Self.reloadWallpaperAgents()
                AppLog.info("Restored original lock screen Aerials and Index.plist.")
            }
            DispatchQueue.main.async {
                completion?(restoredAnything)
            }
        }
    }

    static func resolveAvailableSlotIDs(videosDir: URL, entriesManifestURL: URL) -> [String] {
        let fm = FileManager.default
        let existingLocalIDs: Set<String> = {
            guard let files = try? fm.contentsOfDirectory(
                at: videosDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { return [] }
            return Set(files.filter { $0.pathExtension.lowercased() == "mov" }.map {
                $0.deletingPathExtension().lastPathComponent
            })
        }()

        var standardCleanOrder: [String] = []
        if let data = try? Data(contentsOf: entriesManifestURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let assets = json["assets"] as? [[String: Any]] {
            for asset in assets {
                guard let aid = asset["id"] as? String, !aid.isEmpty else { continue }
                let includeInShuffle = (asset["includeInShuffle"] as? Bool) ?? false
                let hasGravity = asset["videoGravity"] != nil
                let hasVariant = asset["variant"] != nil
                if includeInShuffle && !hasGravity && !hasVariant {
                    standardCleanOrder.append(aid)
                }
            }
        }

        var ordered: [String] = []
        var seen: Set<String> = []
        func appendIfNew(_ id: String) {
            if !id.isEmpty && seen.insert(id).inserted {
                ordered.append(id)
            }
        }

        // Only allocate clean standard Aerials (no videoGravity="resize" distortion, no appearance variant).
        let standardSet = Set(standardCleanOrder)
        if existingLocalIDs.contains(preferredAssetID) && (standardSet.isEmpty || standardSet.contains(preferredAssetID)) {
            appendIfNew(preferredAssetID)
        }
        for id in existingLocalIDs.sorted() where standardSet.contains(id) {
            appendIfNew(id)
        }
        for id in standardCleanOrder where ordered.count < 8 {
            appendIfNew(id)
        }
        if ordered.isEmpty {
            for id in existingLocalIDs.sorted() {
                appendIfNew(id)
            }
        }
        if ordered.isEmpty {
            ordered.append(preferredAssetID)
        }
        return ordered
    }

    static func resolveSlotSourceURLs(entriesManifestURL: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: entriesManifestURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let assets = json["assets"] as? [[String: Any]] else {
            return [:]
        }
        var map: [String: String] = [:]
        for asset in assets {
            guard let aid = asset["id"] as? String, !aid.isEmpty else { continue }
            if let url = asset["url-4K-SDR-240FPS"] as? String, !url.isEmpty {
                map[aid] = url
            }
        }
        return map
    }

    static func readXattr(named name: String, at url: URL) -> String? {
        let length = getxattr(url.path, name, nil, 0, 0, 0)
        guard length > 0 else { return nil }
        var buffer = Data(count: length)
        let readCount = buffer.withUnsafeMutableBytes { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return getxattr(url.path, name, base, length, 0, 0)
        }
        guard readCount > 0 else { return nil }
        return String(data: buffer.prefix(readCount), encoding: .utf8)
    }

    @discardableResult
    static func writeXattr(named name: String, value: String, at url: URL) -> Bool {
        let data = Data(value.utf8)
        return data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            return setxattr(url.path, name, base, data.count, 0, 0) == 0
        }
    }

    static func applyAerialXattrs(to url: URL, sourceURL: String?, etag: String?) {
        if readXattr(named: "SourceURL", at: url) == nil, let src = sourceURL, !src.isEmpty {
            _ = writeXattr(named: "SourceURL", value: src, at: url)
        }
        if readXattr(named: "LastETag", at: url) == nil, let tag = etag, !tag.isEmpty {
            _ = writeXattr(named: "LastETag", value: tag, at: url)
        }
    }

    private static func ensureAerialXattrs(on url: URL, sourceURL: String?) {
        let needsSource = readXattr(named: "SourceURL", at: url) == nil
        let needsETag = readXattr(named: "LastETag", at: url) == nil
        guard needsSource || needsETag else { return }

        var resolvedETag: String?
        if needsETag {
            if let src = sourceURL {
                resolvedETag = fetchETagSync(for: src)
            }
            if resolvedETag == nil {
                resolvedETag = "\"livewallpaper-local\""
            }
        }
        applyAerialXattrs(to: url, sourceURL: sourceURL, etag: resolvedETag)
    }

    private static func fetchETagSync(for urlString: String) -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2.5)
        request.httpMethod = "HEAD"
        let sem = DispatchSemaphore(value: 0)
        var result: String?
        let task = URLSession.shared.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse {
                result = http.value(forHTTPHeaderField: "ETag")
            }
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 3.0)
        return result
    }

    static func assignSlots(
        for assignments: [DisplayLockScreenAssignment],
        availableSlotIDs: [String]
    ) -> (slotByDisplayUUID: [String: String], itemBySlotID: [String: DisplayLockScreenAssignment], defaultSlotID: String) {
        let slots = availableSlotIDs.isEmpty ? [preferredAssetID] : availableSlotIDs
        let orderedAssignments = assignments.sorted { lhs, rhs in
            if lhs.isMain != rhs.isMain { return lhs.isMain && !rhs.isMain }
            return lhs.displayUUID < rhs.displayUUID
        }

        var slotByItemID: [String: String] = [:]
        var itemBySlotID: [String: DisplayLockScreenAssignment] = [:]
        var slotByDisplayUUID: [String: String] = [:]
        var nextSlotIndex = 0

        for assignment in orderedAssignments {
            let chosenSlot: String
            if let existingSlot = slotByItemID[assignment.item.id] {
                chosenSlot = existingSlot
            } else {
                let idx = min(nextSlotIndex, slots.count - 1)
                chosenSlot = slots[idx]
                nextSlotIndex += 1
                slotByItemID[assignment.item.id] = chosenSlot
                itemBySlotID[chosenSlot] = assignment
            }
            slotByDisplayUUID[assignment.displayUUID] = chosenSlot
        }

        let mainSlot = orderedAssignments.first(where: { $0.isMain }).flatMap { slotByDisplayUUID[$0.displayUUID] }
        let defaultSlot = mainSlot ?? slotByDisplayUUID.values.sorted().first ?? slots[0]
        return (slotByDisplayUUID, itemBySlotID, defaultSlot)
    }

    static func patchIndexPlistData(_ data: Data, assetID: String) throws -> Data {
        try patchIndexPlistData(data, assetIDByDisplayUUID: [:], defaultAssetID: assetID)
    }

    static func patchIndexPlistData(
        _ data: Data,
        assetIDByDisplayUUID: [String: String],
        defaultAssetID: String
    ) throws -> Data {
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard var root = try PropertyListSerialization.propertyList(
            from: data,
            options: [.mutableContainersAndLeaves],
            format: &format
        ) as? [String: Any] else {
            throw NSError(domain: "LockScreenAerialSyncer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid Index.plist root"])
        }

        let now = Date()
        let existingOptions = extractExistingOptions(from: root)

        func makeChoiceDict(assetID: String) throws -> [String: Any] {
            let configPayload = try PropertyListSerialization.data(
                fromPropertyList: ["assetID": assetID],
                format: .binary,
                options: 0
            )
            var content: [String: Any] = [
                "Choices": [
                    [
                        "Configuration": configPayload,
                        "Files": [],
                        "Provider": "com.apple.wallpaper.choice.aerials"
                    ]
                ],
                "Shuffle": "$null"
            ]
            if let opts = existingOptions {
                content["EncodedOptionValues"] = opts
            } else {
                content["EncodedOptionValues"] = "$null"
            }
            return [
                "Content": content,
                "LastSet": now,
                "LastUse": now
            ]
        }

        func convertNodeToLinked(_ node: [String: Any], assetID: String) throws -> [String: Any] {
            var updated = node
            updated["Type"] = "linked"
            updated["Linked"] = try makeChoiceDict(assetID: assetID)
            updated.removeValue(forKey: "Desktop")
            updated.removeValue(forKey: "Idle")
            return updated
        }

        let uniqueSlots = Set(assetIDByDisplayUUID.values)
        if !assetIDByDisplayUUID.isEmpty && uniqueSlots.count > 1 {
            // Multiple displays have different wallpapers: removing AllSpacesAndDisplays
            // switches WallpaperAgent from global AllDisplays mode to PerDisplaySpace mode.
            root.removeValue(forKey: "AllSpacesAndDisplays")
        } else if let allSpaces = root["AllSpacesAndDisplays"] as? [String: Any] {
            root["AllSpacesAndDisplays"] = try convertNodeToLinked(allSpaces, assetID: defaultAssetID)
        } else {
            root["AllSpacesAndDisplays"] = try convertNodeToLinked([:], assetID: defaultAssetID)
        }

        if let sysDefault = root["SystemDefault"] as? [String: Any] {
            root["SystemDefault"] = try convertNodeToLinked(sysDefault, assetID: defaultAssetID)
        }

        var displays = (root["Displays"] as? [String: [String: Any]]) ?? [:]
        for (uuid, node) in displays {
            let aid = assetIDByDisplayUUID[uuid] ?? defaultAssetID
            displays[uuid] = try convertNodeToLinked(node, assetID: aid)
        }
        for (uuid, aid) in assetIDByDisplayUUID where displays[uuid] == nil {
            displays[uuid] = try convertNodeToLinked([:], assetID: aid)
        }
        if !displays.isEmpty {
            root["Displays"] = displays
        }

        if var spaces = root["Spaces"] as? [String: [String: Any]] {
            for (spaceKey, var spaceEntry) in spaces {
                var spaceDefaultAssetID = defaultAssetID
                if var spDisplays = spaceEntry["Displays"] as? [String: [String: Any]] {
                    for dKey in spDisplays.keys.sorted() {
                        let aid = assetIDByDisplayUUID[dKey] ?? defaultAssetID
                        if assetIDByDisplayUUID[dKey] != nil {
                            spaceDefaultAssetID = aid
                        }
                        if let dNode = spDisplays[dKey] {
                            spDisplays[dKey] = try convertNodeToLinked(dNode, assetID: aid)
                        }
                    }
                    spaceEntry["Displays"] = spDisplays
                }
                if let defNode = spaceEntry["Default"] as? [String: Any] {
                    spaceEntry["Default"] = try convertNodeToLinked(defNode, assetID: spaceDefaultAssetID)
                }
                spaces[spaceKey] = spaceEntry
            }
            root["Spaces"] = spaces
        }

        return try PropertyListSerialization.data(fromPropertyList: root, format: .binary, options: 0)
    }

    // MARK: - Private

    private static func extractExistingOptions(from root: [String: Any]) -> Data? {
        func optionData(from node: [String: Any]) -> Data? {
            for key in ["Linked", "Idle", "Desktop"] {
                if let dict = node[key] as? [String: Any],
                   let content = dict["Content"] as? [String: Any],
                   let opts = content["EncodedOptionValues"] as? Data {
                    return opts
                }
            }
            return nil
        }

        if let all = root["AllSpacesAndDisplays"] as? [String: Any],
           let opts = optionData(from: all) {
            return opts
        }
        if let sysDef = root["SystemDefault"] as? [String: Any],
           let opts = optionData(from: sysDef) {
            return opts
        }
        if let displays = root["Displays"] as? [String: [String: Any]] {
            for node in displays.values {
                if let opts = optionData(from: node) {
                    return opts
                }
            }
        }
        return nil
    }

    private func loadCreatedSlotIDs() -> Set<String> {
        guard let data = try? Data(contentsOf: createdSlotsURL),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(arr)
    }

    private func saveCreatedSlotIDs(_ ids: Set<String>) {
        let sorted = ids.sorted()
        if let data = try? JSONEncoder().encode(sorted) {
            try? data.write(to: createdSlotsURL, options: .atomic)
        }
    }

    private func backupSlotIfNeeded(assetID: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: backupDir, withIntermediateDirectories: true)

        if !fm.fileExists(atPath: backupPlistURL.path), fm.fileExists(atPath: indexPlistURL.path) {
            do {
                try fm.copyItem(at: indexPlistURL, to: backupPlistURL)
                AppLog.info("Backed up original Index.plist")
            } catch {
                AppLog.error("Failed to backup original Index.plist: \(error.localizedDescription)")
            }
        }

        let slotURL = videosDir.appendingPathComponent("\(assetID).mov")
        let slotBackupURL = backupDir.appendingPathComponent("original_\(assetID).mov")
        var created = loadCreatedSlotIDs()

        if fm.fileExists(atPath: slotURL.path) {
            if !fm.fileExists(atPath: slotBackupURL.path) && !created.contains(assetID) {
                do {
                    try fm.copyItem(at: slotURL, to: slotBackupURL)
                    AppLog.info("Backed up original Aerial mov to \(slotBackupURL.lastPathComponent)")
                } catch {
                    AppLog.error("Failed to backup Aerial slot \(assetID): \(error.localizedDescription)")
                }
            }
        } else if !created.contains(assetID) {
            created.insert(assetID)
            saveCreatedSlotIDs(created)
        }
    }

    /// Checks whether the first decoded video sample carries HEVC temporal level metadata required by WallpaperAerialsExtension during unlock ramp-down.
    static func hasHEVCTemporalLevelInfo(at url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let asset = AVURLAsset(url: url)
        guard let trackInfo = loadVideoTrackInfo(from: asset),
              let reader = try? AVAssetReader(asset: asset) else {
            return false
        }
        let output = AVAssetReaderTrackOutput(track: trackInfo.track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }

        for _ in 0..<8 {
            guard let sb = output.copyNextSampleBuffer() else { break }
            if CMSampleBufferGetNumSamples(sb) == 0 {
                continue
            }
            guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]],
                  let first = arr.first else {
                return false
            }
            return first[kCMSampleAttachmentKey_HEVCTemporalLevelInfo] != nil
        }
        return false
    }

    /// Parses profile, tier, level, and compatibility/constraint flags from the track's hvcC atom for HEVC temporal level metadata.
    static func extractHEVCTemporalLevelInfo(from formatDescription: CMFormatDescription) -> [CFString: Any] {
        var profileSpace = 0
        var tierFlag = 0
        var profileIndex = 1
        var compat = Data([0x60, 0x00, 0x00, 0x00])
        var constraint = Data([0xb0, 0x00, 0x00, 0x00, 0x00, 0x00])
        var levelIndex = 150

        if let ext = CMFormatDescriptionGetExtensions(formatDescription) as? [String: Any],
           let atoms = ext["SampleDescriptionExtensionAtoms"] as? [String: Any],
           let hvcc = atoms["hvcC"] as? Data,
           hvcc.count >= 13 {
            let b1 = hvcc[1]
            profileSpace = Int((b1 >> 6) & 0x03)
            tierFlag = Int((b1 >> 5) & 0x01)
            profileIndex = Int(b1 & 0x1F)
            compat = hvcc.subdata(in: 2..<6)
            constraint = hvcc.subdata(in: 6..<12)
            levelIndex = Int(hvcc[12])
        }

        return [
            kCMHEVCTemporalLevelInfoKey_TemporalLevel: 0,
            kCMHEVCTemporalLevelInfoKey_ProfileSpace: profileSpace,
            kCMHEVCTemporalLevelInfoKey_TierFlag: tierFlag,
            kCMHEVCTemporalLevelInfoKey_ProfileIndex: profileIndex,
            kCMHEVCTemporalLevelInfoKey_ProfileCompatibilityFlags: compat,
            kCMHEVCTemporalLevelInfoKey_ConstraintIndicatorFlags: constraint,
            kCMHEVCTemporalLevelInfoKey_LevelIndex: levelIndex
        ]
    }

    /// Losslessly remuxes an HEVC QuickTime movie while attaching HEVCTemporalLevelInfo so macOS Aerial unlock ramp-down never hits VideoSampleReadingErrors Code=4.
    static func injectHEVCTemporalLevelInfo(from sourceURL: URL, to destinationURL: URL) -> Bool {
        let asset = AVURLAsset(url: sourceURL)
        guard let trackInfo = loadVideoTrackInfo(from: asset),
              let formatDescription = trackInfo.formatDescription,
              let reader = try? AVAssetReader(asset: asset) else {
            return false
        }

        let readerOutput = AVAssetReaderTrackOutput(track: trackInfo.track, outputSettings: nil)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else { return false }
        reader.add(readerOutput)

        try? FileManager.default.removeItem(at: destinationURL)
        guard let writer = try? AVAssetWriter(outputURL: destinationURL, fileType: .mov) else {
            return false
        }
        writer.shouldOptimizeForNetworkUse = true

        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: formatDescription
        )
        videoInput.expectsMediaDataInRealTime = false
        videoInput.transform = trackInfo.preferredTransform
        guard writer.canAdd(videoInput) else { return false }
        writer.add(videoInput)

        guard reader.startReading(), writer.startWriting() else {
            reader.cancelReading()
            return false
        }

        let tlInfo = extractHEVCTemporalLevelInfo(from: formatDescription) as NSDictionary
        let tlCF: CFDictionary = tlInfo
        let tlKeyRaw = Unmanaged.passUnretained(kCMSampleAttachmentKey_HEVCTemporalLevelInfo).toOpaque()
        let tlValRaw = Unmanaged.passUnretained(tlCF).toOpaque()

        var sessionStarted = false
        var appendedCount = 0

        while let sb = readerOutput.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sb) == 0 {
                continue
            }
            if !sessionStarted {
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                writer.startSession(atSourceTime: pts.isValid ? pts : .zero)
                sessionStarted = true
            }
            if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
               CFArrayGetCount(arr) > 0,
               let rawDict = CFArrayGetValueAtIndex(arr, 0) {
                let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
                if !CFDictionaryContainsKey(dict, tlKeyRaw) {
                    CFDictionarySetValue(dict, tlKeyRaw, tlValRaw)
                }
            }
            while !videoInput.isReadyForMoreMediaData && writer.status == .writing {
                Thread.sleep(forTimeInterval: 0.002)
            }
            guard writer.status == .writing, videoInput.append(sb) else {
                reader.cancelReading()
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: destinationURL)
                return false
            }
            appendedCount += 1
        }

        if reader.status == .failed || !sessionStarted {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: destinationURL)
            return false
        }

        videoInput.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting {
            sem.signal()
        }
        sem.wait()

        guard writer.status == .completed && appendedCount > 0 else {
            try? FileManager.default.removeItem(at: destinationURL)
            return false
        }
        return true
    }

    private struct LoadedVideoTrackInfo {
        let track: AVAssetTrack
        let formatDescription: CMFormatDescription?
        let preferredTransform: CGAffineTransform
    }

    private static func loadVideoTrackInfo(from asset: AVURLAsset) -> LoadedVideoTrackInfo? {
        let sem = DispatchSemaphore(value: 0)
        var result: LoadedVideoTrackInfo?

        Task {
            do {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                if let track = tracks.first {
                    let descs = try await track.load(.formatDescriptions)
                    let transform = try await track.load(.preferredTransform)
                    result = LoadedVideoTrackInfo(
                        track: track,
                        formatDescription: descs.first,
                        preferredTransform: transform
                    )
                }
            } catch {
                result = nil
            }
            sem.signal()
        }
        sem.wait()
        return result
    }

    private static func isCachedMovFresh(sourceURL: URL, cachedURL: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard let srcDate = (try? sourceURL.resourceValues(forKeys: keys))?.contentModificationDate,
              let cacheDate = (try? cachedURL.resourceValues(forKeys: keys))?.contentModificationDate else {
            return true
        }
        return cacheDate >= srcDate
    }

    private func prepareAerialMovSync(for item: WallpaperItem, videoURL: URL) -> URL? {
        let fm = FileManager.default
        try? fm.createDirectory(at: aerialCacheDir, withIntermediateDirectories: true)
        let dest = cachedMovURL(for: item)
        if fm.fileExists(atPath: dest.path),
           Self.isCachedMovFresh(sourceURL: videoURL, cachedURL: dest),
           Self.hasHEVCTemporalLevelInfo(at: dest) {
            return dest
        }

        let rawTmp = aerialCacheDir.appendingPathComponent(".\(item.id)_raw_tmp.mov")
        let tmp = aerialCacheDir.appendingPathComponent(".\(item.id)_tmp.mov")
        try? fm.removeItem(at: rawTmp)
        try? fm.removeItem(at: tmp)

        let ffmpegPath = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/usr/bin/ffmpeg"]
            .first { fm.isExecutableFile(atPath: $0) } ?? "/usr/bin/ffmpeg"

        var args: [String] = ["-nostdin", "-y", "-v", "error", "-i", videoURL.path]
        if item.isPortrait {
            let filter = "split[bg][fg];[bg]scale=2560:1440:force_original_aspect_ratio=increase,crop=2560:1440,gblur=sigma=32,eq=brightness=-0.12[b];[fg]scale=-2:1440[f];[b][f]overlay=(W-w)/2:(H-h)/2"
            args += [
                "-filter_complex", filter,
                "-c:v", "hevc_videotoolbox", "-q:v", "78", "-tag:v", "hvc1",
                "-an", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
                "-movflags", "+faststart", rawTmp.path
            ]
        } else if item.codec == "hevc" {
            args += [
                "-c:v", "copy", "-an", "-tag:v", "hvc1", "-movflags", "+faststart", rawTmp.path
            ]
        } else {
            args += [
                "-c:v", "hevc_videotoolbox", "-q:v", "78", "-tag:v", "hvc1",
                "-an", "-color_primaries", "bt709", "-color_trc", "bt709", "-colorspace", "bt709",
                "-movflags", "+faststart", rawTmp.path
            ]
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ffmpegPath)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe

        do {
            try proc.run()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0, fm.fileExists(atPath: rawTmp.path) else {
                let errMsg = String(data: errData, encoding: .utf8) ?? ""
                AppLog.error("ffmpeg failed preparing Aerial mov for \(item.filename): \(errMsg)")
                try? fm.removeItem(at: rawTmp)
                return nil
            }

            let injected = Self.injectHEVCTemporalLevelInfo(from: rawTmp, to: tmp)
            try? fm.removeItem(at: rawTmp)
            guard injected, fm.fileExists(atPath: tmp.path) else {
                AppLog.error("Failed injecting HEVC temporal level info for \(item.filename)")
                try? fm.removeItem(at: tmp)
                return nil
            }

            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
            AppLog.info("Prepared Lock Screen Aerial mov for \(item.title)")
            return dest
        } catch {
            AppLog.error("Failed launching ffmpeg for Aerial mov: \(error.localizedDescription)")
            try? fm.removeItem(at: rawTmp)
            try? fm.removeItem(at: tmp)
            return nil
        }
    }

    private func applyIndexPlistAndReload(
        slotByDisplayUUID: [String: String],
        defaultAssetID: String,
        desiredMap: [String: String],
        slotCount: Int
    ) {
        do {
            let sourcePlistURL = FileManager.default.fileExists(atPath: indexPlistURL.path) ? indexPlistURL : backupPlistURL
            let raw = try Data(contentsOf: sourcePlistURL)
            let patched = try Self.patchIndexPlistData(
                raw,
                assetIDByDisplayUUID: slotByDisplayUUID,
                defaultAssetID: defaultAssetID
            )
            try patched.write(to: indexPlistURL, options: .atomic)
            lastSyncedByDisplayUUID = desiredMap
            Self.reloadWallpaperAgents()
            AppLog.info("Synced Lock Screen Aerial for \(desiredMap.count) display(s) across \(slotCount) slot(s)")
        } catch {
            AppLog.error("Failed applying Lock Screen Aerial: \(error.localizedDescription)")
        }
    }

    private func ensureIndexPlistMatches(slotByDisplayUUID: [String: String], defaultAssetID: String) {
        do {
            let raw = try Data(contentsOf: indexPlistURL)
            let isPerDisplayDistinct = Set(slotByDisplayUUID.values).count > 1
            if let root = try PropertyListSerialization.propertyList(from: raw, format: nil) as? [String: Any],
               let displays = root["Displays"] as? [String: [String: Any]] {
                let hasActiveAllSpaces = (root["AllSpacesAndDisplays"] as? [String: Any]) != nil
                let allDisplaysStateOK = isPerDisplayDistinct ? !hasActiveAllSpaces : hasActiveAllSpaces
                let allMatch = allDisplaysStateOK && slotByDisplayUUID.allSatisfy { uuid, expectedSlot in
                    guard let node = displays[uuid],
                          (node["Type"] as? String) == "linked",
                          let linked = node["Linked"] as? [String: Any],
                          let content = linked["Content"] as? [String: Any],
                          let choices = content["Choices"] as? [[String: Any]],
                          let cfgData = choices.first?["Configuration"] as? Data,
                          let cfg = try? PropertyListSerialization.propertyList(from: cfgData, format: nil) as? [String: Any],
                          (cfg["assetID"] as? String) == expectedSlot else {
                        return false
                    }
                    return true
                }
                if allMatch {
                    return
                }
            }
            let patched = try Self.patchIndexPlistData(
                raw,
                assetIDByDisplayUUID: slotByDisplayUUID,
                defaultAssetID: defaultAssetID
            )
            try patched.write(to: indexPlistURL, options: .atomic)
            Self.reloadWallpaperAgents()
        } catch {
            AppLog.error("Failed verifying Index.plist per-display state: \(error.localizedDescription)")
        }
    }

    private static func replaceFilePreserving0600(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        let dstDir = dst.deletingLastPathComponent()
        try fm.createDirectory(at: dstDir, withIntermediateDirectories: true)
        let tmp = dstDir.appendingPathComponent(".\(dst.lastPathComponent).swap")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: src, to: tmp)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try fm.replaceItemAt(dst, withItemAt: tmp)
    }

    private static func reloadWallpaperAgents() {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        proc.arguments = ["WallpaperAgent", "WallpaperAerialsExtension"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }
}
