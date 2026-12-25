import SwiftUI

struct SettingsTabView: View {
    @EnvironmentObject private var sourceManager: SourceManager
    @EnvironmentObject private var lockManager: AppLockManager
    @EnvironmentObject private var haptics: HapticManager
    @EnvironmentObject private var hlsProxy: LocalHLSProxy

    @AppStorage("PureStream.AppearanceMode.v1") private var appearanceRaw: String = AppearanceMode.system.rawValue

    @State private var cacheSizeText: String = "计算中…"
    @State private var isClearingCache: Bool = false
    @State private var showCacheClearedToast: Bool = false

    private var appearanceBinding: Binding<AppearanceMode> {
        Binding(
            get: { AppearanceMode(rawValue: appearanceRaw) ?? .system },
            set: { newMode in
                appearanceRaw = newMode.rawValue
                HapticManager.shared.selection()
            }
        )
    }

    var body: some View {
        NavigationStack {
            ZStack {
                PureTheme.background.ignoresSafeArea()

                List {
                    // 源管理入口
                    Section {
                        NavigationLink {
                            SourceManagementView()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "server.rack")
                                    .font(.system(size: 18))
                                    .foregroundStyle(PureTheme.accent)
                                    .frame(width: 28)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text("源管理")
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(.primary)
                                    Text("已配置 \(sourceManager.sources.count) 个源（M3U \(sourceManager.enabledM3USources.count) / CMS \(sourceManager.enabledCMSSources.count) 已启用）")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowBackground(PureTheme.cardBackground)
                    } header: {
                        Text("媒体源")
                    }

                    // 本地 HLS 代理状态
                    Section {
                        HStack {
                            Label("本地代理服务", systemImage: "shield.lefthalf.filled")
                                .foregroundStyle(.primary)
                            Spacer()
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(hlsProxy.isRunning ? PureTheme.liveDot : Color.orange)
                                    .frame(width: 8, height: 8)
                                Text(hlsProxy.isRunning ? "127.0.0.1:\(hlsProxy.listeningPort)" : "未启动")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .listRowBackground(PureTheme.cardBackground)

                        HStack {
                            Label("本次已清洗异常插播段", systemImage: "scissors")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(hlsProxy.totalCleanedBlocks) 段")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .listRowBackground(PureTheme.cardBackground)
                    } header: {
                        Text("本地 HLS 代理引擎")
                    } footer: {
                        Text("仅监听本机回环地址 127.0.0.1，用于注入自定义 Referer/UA、重写相对分片为直连绝对地址，并过滤异常插播短分段。")
                    }

                    // 隐私安全
                    Section {
                        Toggle(isOn: $lockManager.isLockEnabled) {
                            Label(lockManager.biometryDisplayName, systemImage: "faceid")
                                .foregroundStyle(.primary)
                        }
                        .onChange(of: lockManager.isLockEnabled) { _ in
                            HapticManager.shared.selection()
                        }
                        .listRowBackground(PureTheme.cardBackground)
                    } header: {
                        Text("隐私保护")
                    } footer: {
                        Text("开启后，App 切入后台自动覆盖模糊遮罩，重新回到前台需通过系统生物识别或设备密码解锁。")
                    }

                    // 外观与触感
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("外观模式", systemImage: "circle.lefthalf.filled")
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                            Picker("外观模式", selection: appearanceBinding) {
                                ForEach(AppearanceMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(PureTheme.cardBackground)

                        Toggle(isOn: $haptics.isEnabled) {
                            Label("触感反馈", systemImage: "iphone.radiowaves.left.and.right")
                                .foregroundStyle(.primary)
                        }
                        .listRowBackground(PureTheme.cardBackground)
                    } header: {
                        Text("界面与交互")
                    }

                    // 存储与缓存
                    Section {
                        Button {
                            clearImageCache()
                        } label: {
                            HStack {
                                Label("清理图片缓存", systemImage: "trash")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if isClearingCache {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Text(showCacheClearedToast ? "已清空" : cacheSizeText)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(showCacheClearedToast ? PureTheme.liveDot : .secondary)
                                }
                            }
                        }
                        .disabled(isClearingCache)
                        .listRowBackground(PureTheme.cardBackground)
                    } header: {
                        Text("存储管理")
                    }

                    // 关于
                    Section {
                        HStack {
                            Text("版本")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("PureStream 1.0.0（纯单机本地版）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .listRowBackground(PureTheme.cardBackground)
                    } header: {
                        Text("关于")
                    }
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("设置")
            .task {
                cacheSizeText = await ImageCacheManager.shared.formattedCacheSize()
            }
        }
    }

    private func clearImageCache() {
        isClearingCache = true
        HapticManager.shared.impact()
        Task {
            await ImageCacheManager.shared.clearAllCache()
            cacheSizeText = await ImageCacheManager.shared.formattedCacheSize()
            isClearingCache = false
            showCacheClearedToast = true
            HapticManager.shared.success()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            showCacheClearedToast = false
        }
    }
}
