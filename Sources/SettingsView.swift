import SwiftUI

struct SettingsView: View {
    @ObservedObject var appState: AppState

    var body: some View {
        Form {
            Section("自动轮换") {
                Picker("轮换间隔", selection: Binding(
                    get: { appState.rotationIntervalMinutes },
                    set: { appState.setRotationInterval($0) }
                )) {
                    Text("关闭（固定当前）").tag(0)
                    Text("每 1 分钟").tag(1)
                    Text("每 5 分钟").tag(5)
                    Text("每 15 分钟").tag(15)
                    Text("每 30 分钟").tag(30)
                    Text("每 60 分钟").tag(60)
                }

                Picker("轮换顺序", selection: Binding(
                    get: { appState.rotationOrder },
                    set: { appState.setRotationOrder($0) }
                )) {
                    Text("随机轮换").tag(RotationOrder.shuffle)
                    Text("顺序轮换").tag(RotationOrder.sequential)
                }
            }

            Section("画面与音频") {
                Picker("画面适配模式", selection: Binding(
                    get: { appState.scaleMode },
                    set: { appState.setScaleMode($0) }
                )) {
                    Text("智能适配（竖屏模糊背景）").tag(ScaleMode.smartBlurPortrait)
                    Text("全部等比铺满裁切 (Fill)").tag(ScaleMode.aspectFill)
                    Text("全部模糊背景居中 (Fit)").tag(ScaleMode.aspectFitBlur)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("2K / 4K 实时锐化 (Metal CAS)")
                        Slider(
                            value: Binding(
                                get: { Double(appState.sharpness) },
                                set: { appState.setSharpness(Float($0)) }
                            ),
                            in: 0...1
                        )
                        Text(appState.sharpness <= 0.001 ? "关闭" : "\(Int((appState.sharpness * 100).rounded()))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 42, alignment: .trailing)
                    }
                    Text("针对 2K 外接屏与偏软片源进行对比度自适应锐化，调至 0% 则使用零拷贝原生渲染。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Picker("离线补帧目标帧率", selection: Binding(
                        get: { appState.interpolationTargetFPS },
                        set: { appState.setInterpolationTargetFPS($0) }
                    )) {
                        Text("60 fps（推荐，匹配当前屏幕）").tag(60)
                        Text("120 fps（高刷屏备用）").tag(120)
                    }
                    Text("使用 Apple Silicon 原生 VideoToolbox 光流离线生成高帧率壁纸，原片备份于 .originals/，可随时无损还原。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Toggle("静音播放", isOn: Binding(
                    get: { appState.isMuted },
                    set: { appState.setMuted($0) }
                ))

                HStack {
                    Text("音量")
                    Slider(
                        value: Binding(
                            get: { Double(appState.volume) },
                            set: { appState.setVolume(Float($0)) }
                        ),
                        in: 0...1
                    )
                    .disabled(appState.isMuted)
                    Text("\(Int((appState.volume * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }
            }

            Section("节能与智能暂停") {
                Toggle("全屏应用或锁屏时自动暂停", isOn: Binding(
                    get: { appState.pauseOnFullscreen },
                    set: { appState.setPauseOnFullscreen($0) }
                ))
                Toggle("系统低电量模式下自动暂停", isOn: Binding(
                    get: { appState.pauseOnLowPower },
                    set: { appState.setPauseOnLowPower($0) }
                ))
            }

            Section("锁屏动态与多桌面衔接") {
                Toggle("锁屏动态同步（无需 sudo，按 ⌘⌃Q 锁屏即刻动起来）", isOn: Binding(
                    get: { appState.syncLockScreenAerial },
                    set: { appState.setSyncLockScreenAerial($0) }
                ))
                Text("利用用户级系统航拍通道同步当前壁纸（已自动备份原版视频与设置），使锁屏与调度中心预览均保持动态一致。")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 12) {
                    Button("还原原版锁屏与航拍") {
                        appState.restoreOriginalLockScreen()
                    }
                    .disabled(!appState.hasLockScreenBackup)
                    Spacer()
                }

                if !appState.syncLockScreenAerial {
                    Divider()
                    Toggle("同步静态底图（关闭锁屏同步时消除切桌面闪现）", isOn: Binding(
                        get: { appState.syncStaticBackdrop },
                        set: { appState.setSyncStaticBackdrop($0) }
                    ))
                    HStack {
                        Button("恢复原系统静态壁纸") {
                            appState.restoreOriginalBackdrops()
                        }
                        .disabled(!appState.hasOriginalBackdropBackup)
                        Spacer()
                    }
                }
            }

            Section("系统与目录") {
                Toggle("登录 macOS 时自动启动", isOn: Binding(
                    get: { appState.launchAtLogin },
                    set: { appState.setLaunchAtLogin($0) }
                ))

                HStack(spacing: 12) {
                    Button("打开壁纸文件夹") {
                        appState.openLibraryFolder()
                    }
                    Button("重新扫描壁纸库") {
                        appState.rescanLibrary()
                    }
                    Button("查看运行日志") {
                        appState.openLogFile()
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
