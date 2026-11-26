import SwiftUI
import UniformTypeIdentifiers

struct WallpaperCoverContainer<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                content()
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
    }
}

struct WallpaperThumbnailContent: View {
    let image: NSImage?
    let isPortrait: Bool

    var body: some View {
        let showPortraitFit = isPortrait || ((image?.size.height ?? 0) > (image?.size.width ?? 0))
        Color.clear
            .overlay {
                if let image = image {
                    if showPortraitFit {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .blur(radius: 16)
                            .overlay(Color.black.opacity(0.28))
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                } else {
                    Color.black.opacity(0.35)
                }
            }
            .overlay {
                if let image = image, showPortraitFit {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .shadow(color: .black.opacity(0.45), radius: 8)
                } else if image == nil {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .clipped()
    }
}

struct WallpaperThumbnailImage: View {
    let item: WallpaperItem
    let videoURL: URL
    let syncer: StaticBackdropSyncer

    @State private var image: NSImage?

    var body: some View {
        WallpaperThumbnailContent(image: image, isPortrait: item.isPortrait)
            .onAppear {
                loadThumbnail()
            }
            .onChange(of: item.id) { _, _ in
                image = nil
                loadThumbnail()
            }
    }

    private func loadThumbnail() {
        syncer.loadOrGenerateThumbnail(for: item, videoURL: videoURL) { loaded in
            self.image = loaded
        }
    }
}

struct GalleryView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var hoverPreview: HoverPreviewController

    @State private var searchText: String = ""
    @State private var isDropTargeted: Bool = false
    @State private var itemPendingTrash: WallpaperItem? = nil

    private var filteredWallpapers: [WallpaperItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty { return appState.wallpapers }
        return appState.wallpapers.filter {
            $0.title.lowercased().contains(query) || $0.filename.lowercased().contains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbarView
            Divider()
            if appState.isInterpolating {
                interpolationBanner
            }
            if appState.isImporting || appState.importStatusMessage != nil {
                statusBanner
            }
            galleryGridArea
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .overlay {
            if isDropTargeted {
                dropOverlay
            }
        }
        .alert("移至废纸篓", isPresented: Binding(
            get: { itemPendingTrash != nil },
            set: { if !$0 { itemPendingTrash = nil } }
        )) {
            Button("取消", role: .cancel) {
                itemPendingTrash = nil
            }
            Button("移至废纸篓", role: .destructive) {
                if let target = itemPendingTrash {
                    appState.removeWallpaper(target)
                }
                itemPendingTrash = nil
            }
        } message: {
            if let target = itemPendingTrash {
                Text("确定将「\(target.title)」移至废纸篓吗？你可以随时在系统废纸篓中恢复该文件。")
            }
        }
    }

    private var toolbarView: some View {
        HStack(spacing: 12) {
            Picker("应用目标", selection: $appState.selectedGalleryTargetScreenKey) {
                Text("全部屏幕").tag(String?.none)
                ForEach(appState.screens, id: \.key) { info in
                    Text(info.displayName).tag(Optional(info.key))
                }
            }
            .pickerStyle(.menu)
            .frame(maxWidth: 260)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索壁纸标题…", text: $searchText)
                    .textFieldStyle(.plain)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
            )

            if FrameInterpolator.isAvailable && !appState.eligibleForInterpolation.isEmpty {
                Button {
                    appState.interpolateAllEligible()
                } label: {
                    Label("一键补帧 (\(appState.eligibleForInterpolation.count))", systemImage: "wand.and.stars")
                }
                .buttonStyle(.bordered)
                .disabled(appState.isInterpolating || appState.isImporting)
                .help("使用 Apple 原生硬件光流将低于 \(appState.interpolationTargetFPS)fps 的壁纸离线升帧至 \(appState.interpolationTargetFPS)fps")
            }

            Button {
                openImportPanel()
            } label: {
                Label("导入 .mpkg / 视频…", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .disabled(appState.isImporting || appState.isInterpolating)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var interpolationBanner: some View {
        HStack(spacing: 12) {
            ProgressView(value: appState.interpolationProgress)
                .frame(width: 150)
            Text("正在硬件补帧 (\(min(appState.interpolationCompletedCount + 1, max(1, appState.interpolationTotalCount)))/\(appState.interpolationTotalCount))：\(appState.interpolationCurrentTitle)")
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer()
            Text("\(Int((appState.interpolationProgress * 100).rounded()))%")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button("取消") {
                appState.cancelInterpolation()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.1))
    }

    private var statusBanner: some View {
        HStack(spacing: 10) {
            if appState.isImporting {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: appState.importIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(appState.importIsError ? Color.orange : Color.green)
            }
            Text(appState.importStatusMessage ?? "")
                .font(.callout)
                .lineLimit(2)
            Spacer()
            if !appState.isImporting {
                Button {
                    appState.importStatusMessage = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(appState.importIsError ? Color.orange.opacity(0.12) : Color.accentColor.opacity(0.1))
    }

    private var galleryGridArea: some View {
        ScrollView {
            if filteredWallpapers.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(appState.wallpapers.isEmpty ? "暂无动态壁纸，拖拽 .mpkg 或点击右上角导入" : "没有匹配「\(searchText)」的壁纸")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 340)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 220, maximum: 290), spacing: 16)], spacing: 16) {
                    ForEach(filteredWallpapers, id: \.id) { item in
                        WallpaperCardView(
                            item: item,
                            appState: appState,
                            hoverPreview: hoverPreview,
                            onRequestTrash: { itemPendingTrash = item }
                        )
                    }
                }
                .padding(16)
            }
        }
    }

    private var dropOverlay: some View {
        RoundedRectangle(cornerRadius: 12)
            .strokeBorder(style: StrokeStyle(lineWidth: 2.5, dash: [8, 6]))
            .foregroundStyle(Color.accentColor)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.down.doc.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(Color.accentColor)
                    Text("松开以导入 .mpkg 或视频壁纸")
                        .font(.headline)
                }
            }
            .padding(12)
    }

    private func openImportPanel() {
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
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            appState.importURLs(panel.urls)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                } else if let url = item as? URL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
            }
        }

        group.notify(queue: .main) {
            if !urls.isEmpty {
                appState.importURLs(urls)
            }
        }
        return !providers.isEmpty
    }
}

private struct CardHoverOverlayView: View {
    let item: WallpaperItem
    @ObservedObject var hoverPreview: HoverPreviewController

    var body: some View {
        if hoverPreview.activeWallpaperID == item.id, let player = hoverPreview.player {
            HoverVideoView(player: player, isPortrait: item.isPortrait)
                .transition(.opacity)
        }
    }
}

private struct WallpaperCardView: View {
    let item: WallpaperItem
    @ObservedObject var appState: AppState
    let hoverPreview: HoverPreviewController
    let onRequestTrash: () -> Void

    @State private var isHovered = false

    private var isPlaying: Bool { appState.isPlaying(item) }
    private var inRotation: Bool { !appState.disabledWallpaperIDs.contains(item.id) }
    private var videoURL: URL { appState.library.url(for: item) }
    private var isInterpolated: Bool { item.isInterpolated || appState.hasOriginalBackup(item) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WallpaperCoverContainer {
                WallpaperThumbnailImage(
                    item: item,
                    videoURL: videoURL,
                    syncer: appState.screenManager.backdropSyncer
                )
                .overlay {
                    CardHoverOverlayView(item: item, hoverPreview: hoverPreview)
                }
                .overlay {
                    VStack {
                        HStack(spacing: 6) {
                            if isPlaying {
                                Label("播放中", systemImage: "play.fill")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor, in: Capsule())
                                    .foregroundStyle(.white)
                            }
                            if item.isPortrait {
                                Text("竖屏")
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            if item.hasAudio {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.caption2)
                                    .padding(5)
                                    .background(.ultraThinMaterial, in: Circle())
                            }
                            Spacer()
                        }
                        Spacer()
                        HStack {
                            Spacer()
                            Text("\(item.resolutionText) · \(Int(item.fps.rounded()))fps\(isInterpolated ? " ✦" : "")")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4))
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(8)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 9)
                    .stroke(isPlaying ? Color.accentColor : (isHovered ? Color.primary.opacity(0.28) : Color.primary.opacity(0.1)), lineWidth: isPlaying ? 2.5 : 1)
            )
            .contentShape(Rectangle())
            .onTapGesture {
                appState.applyWallpaper(item, toScreenKey: appState.selectedGalleryTargetScreenKey)
            }
            .onHover { hovering in
                isHovered = hovering
                if hovering {
                    hoverPreview.scheduleHover(item: item, url: videoURL)
                } else {
                    hoverPreview.cancelHover(for: item.id)
                }
            }

            HStack(spacing: 6) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                Button {
                    appState.toggleWallpaperInRotation(item)
                } label: {
                    Image(systemName: inRotation ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(inRotation ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
                .help(inRotation ? "已加入自动轮换（点击移除）" : "未参与轮换（点击加入）")
            }
            .padding(.horizontal, 2)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            Button("立即应用到全部屏幕") {
                appState.applyWallpaper(item, toScreenKey: nil)
            }
            Menu("固定到指定屏幕") {
                ForEach(appState.screens, id: \.key) { info in
                    Button(info.displayName) {
                        appState.applyWallpaper(item, toScreenKey: info.key)
                    }
                }
            }
            Divider()
            Button(inRotation ? "移出自动轮换" : "加入自动轮换") {
                appState.toggleWallpaperInRotation(item)
            }
            Button("在访达中显示") {
                appState.revealInFinder(item)
            }
            if FrameInterpolator.isAvailable {
                Menu("硬件光流补帧") {
                    if item.fps < 59.5 {
                        Button("补帧到 60fps") {
                            appState.interpolateItem(item, targetFPS: 60)
                        }
                        .disabled(appState.isInterpolating)
                    }
                    if item.fps < 119.5 {
                        Button("补帧到 120fps") {
                            appState.interpolateItem(item, targetFPS: 120)
                        }
                        .disabled(appState.isInterpolating)
                    }
                }
                .disabled(appState.isInterpolating || (item.fps >= 119.5))
            }
            if appState.hasOriginalBackup(item) {
                Button("还原原帧率 (\(Int((item.originalFps ?? 30).rounded()))fps)") {
                    appState.revertItemToOriginal(item)
                }
                .disabled(appState.isInterpolating)
            }
            Divider()
            Button("移至废纸篓…", role: .destructive) {
                onRequestTrash()
            }
        }
    }
}
