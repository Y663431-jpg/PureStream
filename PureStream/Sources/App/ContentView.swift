import SwiftUI

enum MainTab: Hashable {
    case live
    case movies
    case favorites
    case settings
}

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var lockManager: AppLockManager
    @EnvironmentObject private var hlsProxy: LocalHLSProxy

    @State private var selectedTab: MainTab = .live
    @State private var activePlayback: PlaybackRequest?

    var body: some View {
        ZStack {
            // 原生 SwiftUI TabView，底部 TabBar 采用纯黑不透明背景防止浅色封面透出
            TabView(selection: $selectedTab) {
                Group {
                    LiveTabView(onPlay: startPlayback)
                        .tabItem {
                            Label("直播", systemImage: "dot.radiowaves.left.and.right")
                        }
                        .tag(MainTab.live)

                    MoviesTabView(onPlay: startPlayback)
                        .tabItem {
                            Label("影片", systemImage: "film.stack")
                        }
                        .tag(MainTab.movies)

                    FavoritesTabView(onPlay: startPlayback)
                        .tabItem {
                            Label("收藏", systemImage: "star")
                        }
                        .tag(MainTab.favorites)

                    SettingsTabView()
                        .tabItem {
                            Label("设置", systemImage: "gearshape")
                        }
                        .tag(MainTab.settings)
                }
                .toolbarBackground(.visible, for: .tabBar)
                .toolbarBackground(PureTheme.tabBarBackground, for: .tabBar)
            }
            .blur(radius: lockManager.isPrivacyShieldActive ? 22 : 0)
            .allowsHitTesting(!lockManager.isPrivacyShieldActive)

            if lockManager.isPrivacyShieldActive {
                privacyLockOverlay
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: lockManager.isPrivacyShieldActive)
        .fullScreenCover(item: $activePlayback) { request in
            PlayerView(request: request)
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                hlsProxy.ensureStarted()
                lockManager.handleSceneDidBecomeActive()
            case .inactive:
                lockManager.handleSceneWillResignActive()
            case .background:
                lockManager.handleSceneDidEnterBackground()
            @unknown default:
                break
            }
        }
        .onAppear {
            if lockManager.isLocked {
                lockManager.handleSceneDidBecomeActive()
            }
        }
    }

    private func startPlayback(_ request: PlaybackRequest) {
        HapticManager.shared.tap()
        activePlayback = request
    }

    private var privacyLockOverlay: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 48, weight: .light))
                    .foregroundStyle(.primary)

                VStack(spacing: 6) {
                    Text("PureStream 已锁定")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("已启用隐私保护，验证身份后继续")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let error = lockManager.lastErrorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                Button {
                    Task {
                        await lockManager.authenticate()
                    }
                } label: {
                    HStack(spacing: 8) {
                        if lockManager.isAuthenticating {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "faceid")
                        }
                        Text(lockManager.isAuthenticating ? "正在验证…" : "点击解锁")
                            .fontWeight(.semibold)
                    }
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                    .adaptiveGlassCapsule()
                }
                .disabled(lockManager.isAuthenticating)
            }
            .padding(32)
        }
    }
}
