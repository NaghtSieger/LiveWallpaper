import CoreGraphics
import SwiftUI

enum DisplayTopologyLayout {
    static func normalizedRects(
        screens: [(String, CGRect)],
        canvasSize: CGSize,
        padding: CGFloat = 20
    ) -> [String: CGRect] {
        guard !screens.isEmpty, canvasSize.width > 0, canvasSize.height > 0 else { return [:] }

        let minX = screens.map { $0.1.minX }.min() ?? 0
        let maxX = screens.map { $0.1.maxX }.max() ?? 1
        let minY = screens.map { $0.1.minY }.min() ?? 0
        let maxY = screens.map { $0.1.maxY }.max() ?? 1

        let totalW = max(1, maxX - minX)
        let totalH = max(1, maxY - minY)

        let availW = max(1, canvasSize.width - padding * 2)
        let availH = max(1, canvasSize.height - padding * 2)
        let scale = min(availW / totalW, availH / totalH)

        let scaledW = totalW * scale
        let scaledH = totalH * scale
        let originX = (canvasSize.width - scaledW) / 2.0
        let originY = (canvasSize.height - scaledH) / 2.0

        var result: [String: CGRect] = [:]
        for (key, frame) in screens {
            let x = originX + (frame.minX - minX) * scale
            let y = originY + (maxY - frame.maxY) * scale
            let w = frame.width * scale
            let h = frame.height * scale
            result[key] = CGRect(x: x, y: y, width: w, height: h)
        }
        return result
    }
}

struct MultiDisplayView: View {
    @ObservedObject var appState: AppState
    @State private var selectedScreenKey: String? = nil

    private var activeScreenInfo: ScreenInfo? {
        if let key = selectedScreenKey, let match = appState.screens.first(where: { $0.key == key }) {
            return match
        }
        return appState.screens.first(where: { $0.isMain }) ?? appState.screens.first
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("多屏模式")
                    .font(.headline)
                Spacer()
                Picker("多屏模式", selection: Binding(
                    get: { appState.multiDisplayMode },
                    set: { appState.setMultiDisplayMode($0) }
                )) {
                    Text("所有屏幕同步（省电）").tag(MultiDisplayMode.synced)
                    Text("各屏独立轮换").tag(MultiDisplayMode.independent)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)

            // Proportional Display Topology Canvas
            GeometryReader { geo in
                let rects = DisplayTopologyLayout.normalizedRects(
                    screens: appState.screens.map { ($0.key, $0.frame) },
                    canvasSize: geo.size,
                    padding: 20
                )
                ZStack(alignment: .topLeading) {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                        )

                    ForEach(appState.screens, id: \.key) { info in
                        if let rect = rects[info.key] {
                            displayTile(info: info, rect: rect)
                        }
                    }
                }
            }
            .frame(minHeight: 240, maxHeight: 300)
            .padding(.horizontal, 20)

            // Selected screen inspector
            if let info = activeScreenInfo {
                selectedScreenInspector(info: info)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
            }
        }
        .onAppear {
            if selectedScreenKey == nil {
                selectedScreenKey = appState.screens.first(where: { $0.isMain })?.key ?? appState.screens.first?.key
            }
        }
    }

    @ViewBuilder
    private func displayTile(info: ScreenInfo, rect: CGRect) -> some View {
        let isSelected = (activeScreenInfo?.key == info.key)
        let isEnabled = !appState.disabledScreenIDs.contains(info.key)
        let isPinned = appState.pinnedWallpaperByScreen[info.key] != nil
        let currentItem = appState.currentItemByScreen[info.key]

        ZStack {
            if isEnabled, let item = currentItem {
                WallpaperThumbnailImage(
                    item: item,
                    videoURL: appState.library.url(for: item),
                    syncer: appState.screenManager.backdropSyncer
                )
            } else {
                Color.black.opacity(0.65)
            }

            Color.black.opacity(isEnabled ? 0.22 : 0.55)

            VStack(spacing: 4) {
                Text(info.isMain ? "主屏" : "副屏")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.ultraThinMaterial, in: Capsule())

                Text("\(Int(info.frame.width.rounded()))×\(Int(info.frame.height.rounded()))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))

                Text(!isEnabled ? "已关闭" : (isPinned ? "已固定" : (appState.multiDisplayMode == .synced ? "同步中" : "独立轮换")))
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(isEnabled ? (isPinned ? Color.orange : Color.accentColor) : Color.gray, in: Capsule())
                    .foregroundStyle(.white)
            }
            .padding(6)
        }
        .frame(width: max(40, rect.width - 8), height: max(40, rect.height - 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.accentColor : Color.white.opacity(0.25), lineWidth: isSelected ? 3 : 1)
        )
        .shadow(color: .black.opacity(0.25), radius: 6)
        .position(x: rect.midX, y: rect.midY)
        .onTapGesture {
            selectedScreenKey = info.key
        }
    }

    @ViewBuilder
    private func selectedScreenInspector(info: ScreenInfo) -> some View {
        let isEnabled = !appState.disabledScreenIDs.contains(info.key)
        let pinnedID = appState.pinnedWallpaperByScreen[info.key]
        let currentItem = appState.currentItemByScreen[info.key]

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.displayName)
                        .font(.headline)
                    if !isEnabled {
                        Text("动态壁纸已关闭（显示系统静态壁纸）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if let current = currentItem {
                        Text("\(pinnedID != nil ? "固定播放" : "自动轮换")：\(current.title)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if isEnabled && pinnedID != nil {
                    Button("跟随自动轮换") {
                        appState.unpinScreen(info.key)
                    }
                }
                Toggle("启用该屏动态壁纸", isOn: Binding(
                    get: { isEnabled },
                    set: { _ in appState.toggleScreenEnabled(info.key) }
                ))
                .toggleStyle(.switch)
            }

            Divider()

            Text("点选壁纸以固定到此显示器：")
                .font(.subheadline.weight(.medium))

            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 10) {
                    ForEach(appState.wallpapers, id: \.id) { wp in
                        let isPinnedThis = (pinnedID == wp.id)
                        VStack(alignment: .leading, spacing: 4) {
                            WallpaperThumbnailImage(
                                item: wp,
                                videoURL: appState.library.url(for: wp),
                                syncer: appState.screenManager.backdropSyncer
                            )
                            .frame(width: 128, height: 72)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(isPinnedThis ? Color.orange : Color.primary.opacity(0.12), lineWidth: isPinnedThis ? 2.5 : 1)
                            )
                            Text(wp.title)
                                .font(.caption2)
                                .lineLimit(1)
                                .frame(width: 128, alignment: .leading)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            appState.applyWallpaper(wp, toScreenKey: info.key)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}
