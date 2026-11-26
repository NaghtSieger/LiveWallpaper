import SwiftUI

enum SidebarTab: String, CaseIterable, Identifiable {
    case gallery
    case displays
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gallery: return "壁纸画廊"
        case .displays: return "多屏控制"
        case .settings: return "播放与设置"
        }
    }

    var iconName: String {
        switch self {
        case .gallery: return "photo.on.rectangle.angled"
        case .displays: return "display.2"
        case .settings: return "slider.horizontal.3"
        }
    }
}

struct MainContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var hoverPreview: HoverPreviewController
    @State private var selectedTab: SidebarTab = .gallery

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                List(SidebarTab.allCases, selection: $selectedTab) { tab in
                    HStack {
                        Label(tab.title, systemImage: tab.iconName)
                        Spacer()
                        if tab == .gallery {
                            Text("\(appState.wallpapers.count)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.18), in: Capsule())
                        } else if tab == .displays {
                            Text("\(appState.screens.count)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.18), in: Capsule())
                        }
                    }
                    .tag(tab)
                }
                .navigationSplitViewColumnWidth(min: 185, ideal: 205, max: 240)
            } detail: {
                Group {
                    switch selectedTab {
                    case .gallery:
                        GalleryView(appState: appState, hoverPreview: hoverPreview)
                    case .displays:
                        MultiDisplayView(appState: appState)
                    case .settings:
                        SettingsView(appState: appState)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            nowPlayingBar
        }
        .frame(minWidth: 880, minHeight: 560)
        .onChange(of: selectedTab) { _, newTab in
            if newTab != .gallery {
                hoverPreview.stop()
            }
        }
    }

    private var nowPlayingBar: some View {
        let displayItem = appState.currentSyncedItem ?? appState.currentItemByScreen.values.first
        return HStack(spacing: 12) {
            if let item = displayItem {
                WallpaperThumbnailImage(
                    item: item,
                    videoURL: appState.library.url(for: item),
                    syncer: appState.screenManager.backdropSyncer
                )
                .frame(width: 54, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.secondary.opacity(0.2))
                    .frame(width: 54, height: 32)
            }

            VStack(alignment: .leading, spacing: 2) {
                if appState.isManuallyPaused {
                    Text("已暂停 · \(displayItem?.title ?? "未加载")")
                        .font(.subheadline.weight(.medium))
                } else if appState.multiDisplayMode == .independent {
                    Text("各屏独立轮换中（\(appState.screens.count) 屏）")
                        .font(.subheadline.weight(.medium))
                } else {
                    Text(displayItem?.title ?? "未加载壁纸")
                        .font(.subheadline.weight(.medium))
                }
                Text(appState.rotationIntervalMinutes > 0
                     ? "每 \(appState.rotationIntervalMinutes) 分钟\(appState.rotationOrder == .shuffle ? "随机" : "顺序")轮换"
                     : "自动轮换已关闭")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)

            Spacer()

            HStack(spacing: 10) {
                Button {
                    appState.previousWallpaper()
                } label: {
                    Image(systemName: "backward.end.fill")
                }
                .buttonStyle(.borderless)
                .help("上一张")

                Button {
                    appState.togglePlayPause()
                } label: {
                    Image(systemName: appState.isManuallyPaused ? "play.circle.fill" : "pause.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .help(appState.isManuallyPaused ? "继续播放" : "暂停播放")

                Button {
                    appState.nextWallpaper()
                } label: {
                    Image(systemName: "forward.end.fill")
                }
                .buttonStyle(.borderless)
                .help("下一张")

                Divider()
                    .frame(height: 18)

                Button {
                    appState.setMuted(!appState.isMuted)
                } label: {
                    Image(systemName: appState.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .foregroundStyle(appState.isMuted ? Color.secondary : Color.accentColor)
                }
                .buttonStyle(.borderless)
                .help(appState.isMuted ? "取消静音" : "静音")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(.bar)
    }
}
