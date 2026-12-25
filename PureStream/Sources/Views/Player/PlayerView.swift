import SwiftUI
import AVKit
import AVFoundation
import CoreMedia
import Combine

// MARK: - 播放控制器

@MainActor
final class StreamPlayerController: ObservableObject {
    let player = AVPlayer()

    @Published var selectedSourceIndex: Int
    @Published var selectedEpisodeIndex: Int
    @Published var playbackRate: Float = 1.0
    @Published var isLoading: Bool = true
    @Published var errorMessage: String?
    @Published var isUsingLocalProxy: Bool = false
    @Published var isDirectFallback: Bool = false
    @Published private(set) var proxySessionId: String = UUID().uuidString
    @Published private(set) var autoSkippedSeconds: Int = 0

    let request: PlaybackRequest
    let availableRates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]

    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var failObserver: AnyCancellable?
    private var didApplyAutoSkip: Bool = false

    init(request: PlaybackRequest) {
        self.request = request
        self.selectedSourceIndex = request.initialSourceIndex
        self.selectedEpisodeIndex = request.initialEpisodeIndex
        self.player.automaticallyWaitsToMinimizeStalling = true
        self.player.allowsExternalPlayback = true
    }

    var currentSource: VodPlaySource? {
        guard request.playSources.indices.contains(selectedSourceIndex) else { return nil }
        return request.playSources[selectedSourceIndex]
    }

    var currentEpisode: VodEpisode? {
        guard let source = currentSource,
              source.episodes.indices.contains(selectedEpisodeIndex) else { return nil }
        return source.episodes[selectedEpisodeIndex]
    }

    func startInitialPlayback() {
        loadCurrentEpisode(useLocalProxy: true)
    }

    func selectSource(index: Int) {
        guard request.playSources.indices.contains(index), index != selectedSourceIndex else { return }
        selectedSourceIndex = index
        let epCount = request.playSources[index].episodes.count
        selectedEpisodeIndex = min(selectedEpisodeIndex, max(0, epCount - 1))
        HapticManager.shared.selection()
        loadCurrentEpisode(useLocalProxy: true)
    }

    func selectEpisode(index: Int) {
        guard let source = currentSource, source.episodes.indices.contains(index) else { return }
        selectedEpisodeIndex = index
        HapticManager.shared.selection()
        loadCurrentEpisode(useLocalProxy: true)
    }

    func setRate(_ rate: Float) {
        playbackRate = rate
        player.defaultRate = rate
        if player.timeControlStatus == .playing || player.rate > 0 {
            player.rate = rate
        }
        HapticManager.shared.selection()
    }

    func retry(useLocalProxy: Bool) {
        HapticManager.shared.tap()
        loadCurrentEpisode(useLocalProxy: useLocalProxy)
    }

    func skipForward(seconds: Double = 15) {
        guard let item = player.currentItem else { return }
        let current = player.currentTime().seconds
        let baseSeconds = current.isFinite ? max(0, current) : 0
        var target = baseSeconds + seconds
        let duration = item.duration.seconds
        if duration.isFinite && duration > 1 {
            target = min(target, duration - 1)
        }
        let targetTime = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: targetTime, toleranceBefore: .zero, toleranceAfter: .zero)
        HapticManager.shared.tap()
    }

    /// 获取点播片头自动跳过秒数（优先读取源的最新设置，兼容从收藏/历史进入的场景）
    private var effectiveAutoSkipIntroSeconds: Int {
        guard request.kind == .vod else { return 0 }
        if let sourceId = request.vodItem?.sourceId,
           let liveSource = SourceManager.shared.sources.first(where: { $0.id == sourceId }) {
            return max(0, liveSource.autoSkipIntroSeconds)
        }
        return max(0, request.autoSkipIntroSeconds)
    }

    func loadCurrentEpisode(useLocalProxy: Bool) {
        clearObservers()
        errorMessage = nil
        isLoading = true
        isDirectFallback = !useLocalProxy
        didApplyAutoSkip = false
        autoSkippedSeconds = 0

        let newSessionId = UUID().uuidString
        proxySessionId = newSessionId
        LocalHLSProxy.shared.resetSessionStats(sessionId: newSessionId)

        guard let episode = currentEpisode,
              let rawURL = URL(string: episode.url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            isLoading = false
            errorMessage = "播放地址无效或暂无线路数据"
            return
        }

        // 确保后台音频会话激活（支持画中画 PiP）
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let shouldProxy = useLocalProxy && isLikelyHLS(url: rawURL)
        let finalURL: URL
        if shouldProxy {
            LocalHLSProxy.shared.ensureStarted()
            finalURL = LocalHLSProxy.shared.proxiedURL(
                for: rawURL,
                headers: request.headers,
                cleanAds: request.enableHLSAdClean,
                sessionId: newSessionId
            )
            isUsingLocalProxy = (finalURL != rawURL)
        } else {
            finalURL = rawURL
            isUsingLocalProxy = false
        }

        // 对 AVURLAsset 透传自定义 HTTP Header（AVURLAssetHTTPHeaderFieldsKey），确保分片直连也携带 Referer / UA
        var assetOptions: [String: Any] = [:]
        if !request.headers.isEmpty {
            assetOptions["AVURLAssetHTTPHeaderFieldsKey"] = request.headers
        }

        let asset = AVURLAsset(url: finalURL, options: assetOptions.isEmpty ? nil : assetOptions)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12

        observePlayerItem(item)
        player.replaceCurrentItem(with: item)
        player.defaultRate = playbackRate
        player.play()

        LibraryManager.shared.recordPlayback(
            request: request,
            sourceIndex: selectedSourceIndex,
            episodeIndex: selectedEpisodeIndex
        )
    }

    func cleanup() {
        clearObservers()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func isLikelyHLS(url: URL) -> Bool {
        let lower = url.absoluteString.lowercased()
        return lower.contains(".m3u8") || lower.contains("m3u8")
    }

    private func observePlayerItem(_ item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch observedItem.status {
                case .readyToPlay:
                    self.isLoading = false
                    self.errorMessage = nil
                    self.player.defaultRate = self.playbackRate
                    self.applyAutoSkipIntroIfNeeded(for: observedItem)
                    if self.player.timeControlStatus == .playing {
                        self.player.rate = self.playbackRate
                    }
                case .failed:
                    self.isLoading = false
                    let detail = observedItem.error?.localizedDescription ?? "流媒体无法解码或源连接超时"
                    self.errorMessage = "加载失败：\(detail)"
                    HapticManager.shared.error()
                case .unknown:
                    self.isLoading = true
                @unknown default:
                    break
                }
            }
        }

        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] observedPlayer, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch observedPlayer.timeControlStatus {
                case .waitingToPlayAtSpecifiedRate:
                    if self.errorMessage == nil {
                        self.isLoading = true
                    }
                case .playing:
                    self.isLoading = false
                    self.errorMessage = nil
                case .paused:
                    self.isLoading = false
                @unknown default:
                    break
                }
            }
        }

        failObserver = NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self else { return }
                let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                self.isLoading = false
                self.errorMessage = "播放中断：\(err?.localizedDescription ?? "网络连接异常")"
                HapticManager.shared.error()
            }
    }

    private func applyAutoSkipIntroIfNeeded(for item: AVPlayerItem) {
        guard !didApplyAutoSkip else { return }
        let skipSeconds = effectiveAutoSkipIntroSeconds
        guard skipSeconds > 0 else { return }

        let duration = item.duration.seconds
        // 仅当视频总时长未知或明显大于跳过秒数时才执行自动跳过，避免短视频误跳至结尾
        if duration.isFinite && duration > 0 && duration <= Double(skipSeconds) + 5.0 {
            didApplyAutoSkip = true
            return
        }

        didApplyAutoSkip = true
        autoSkippedSeconds = skipSeconds
        let target = CMTime(seconds: Double(skipSeconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func clearObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        failObserver?.cancel()
        failObserver = nil
    }
}

// MARK: - AVPlayerViewController 封装（硬件解码 + 系统 PiP 画中画）

private struct NativeAVPlayerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.showsPlaybackControls = true
        controller.entersFullScreenWhenPlaybackBegins = false
        controller.exitsFullScreenWhenPlaybackEnds = false
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .black
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}

// MARK: - 播放器主视图

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var libraryManager: LibraryManager
    @EnvironmentObject private var hlsProxy: LocalHLSProxy
    @StateObject private var controller: StreamPlayerController

    @State private var isLandscape: Bool = false
    @State private var showEpisodeSheetInLandscape: Bool = false

    init(request: PlaybackRequest) {
        _controller = StateObject(wrappedValue: StreamPlayerController(request: request))
    }

    private var isFavorite: Bool {
        libraryManager.isFavorite(id: controller.request.favoriteId)
    }

    private var proxyStatusText: String {
        let stats = hlsProxy.stats(for: controller.proxySessionId)
        var base: String
        if stats.cleanedSeconds >= 0.5 {
            let seconds = Int(stats.cleanedSeconds.rounded())
            base = "本地代理 · 已过滤 \(seconds) 秒"
        } else if stats.cleanedSegments > 0 {
            base = "本地代理 · 已过滤 \(stats.cleanedSegments) 分片"
        } else if controller.request.enableHLSAdClean {
            base = "本地代理 · 切片清洗"
        } else {
            base = "本地代理"
        }
        if controller.autoSkippedSeconds > 0 {
            base += " · 已跳片头 \(controller.autoSkippedSeconds)s"
        }
        return base
    }

    var body: some View {
        GeometryReader { geometry in
            let landscape = geometry.size.width > geometry.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                if landscape {
                    landscapeBody
                } else {
                    portraitBody
                }
            }
            .onChange(of: landscape) { newValue in
                isLandscape = newValue
            }
            .onAppear {
                isLandscape = landscape
            }
        }
        .statusBarHidden(isLandscape)
        .onAppear {
            AppDelegate.updateOrientation(lock: .allButUpsideDown)
            controller.startInitialPlayback()
        }
        .onDisappear {
            controller.cleanup()
            AppDelegate.updateOrientation(lock: .portrait, request: .portrait)
        }
        .sheet(isPresented: $showEpisodeSheetInLandscape) {
            episodePickerSheet
                .presentationDetents([.medium, .large])
        }
    }

    // MARK: - 横屏沉浸布局

    private var landscapeBody: some View {
        ZStack(alignment: .top) {
            videoSurface
                .ignoresSafeArea()

            HStack(spacing: 10) {
                Button {
                    closePlayer()
                } label: {
                    Image(systemName: "chevron.backward")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.request.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let ep = controller.currentEpisode, controller.request.kind == .vod {
                        Text("\(controller.currentSource?.name ?? "") · \(ep.title)")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                }

                Spacer()

                rateMenu(compact: true)

                if controller.request.kind == .vod {
                    Button {
                        controller.skipForward(seconds: 15)
                    } label: {
                        Text("+15s")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .padding(.horizontal, 11)
                            .frame(height: 32)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }

                if hasMultipleChoices {
                    Button {
                        showEpisodeSheetInLandscape = true
                    } label: {
                        Text("选集")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                }

                Button {
                    toggleOrientation()
                } label: {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
        }
    }

    // MARK: - 竖屏极简影院布局

    private var portraitBody: some View {
        VStack(spacing: 0) {
            // 顶部导航操作栏
            HStack(spacing: 12) {
                Button {
                    closePlayer()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.12), in: Circle())
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(controller.request.title)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if controller.isUsingLocalProxy {
                            Label(proxyStatusText, systemImage: "shield.lefthalf.filled")
                                .font(.caption2)
                                .foregroundStyle(PureTheme.liveDot)
                                .lineLimit(1)
                        } else {
                            let suffix = controller.autoSkippedSeconds > 0 ? " · 已跳片头 \(controller.autoSkippedSeconds)s" : ""
                            Text((controller.isDirectFallback ? "直连模式" : "原生硬件解码") + suffix)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                        }
                    }
                }

                Spacer()

                Button {
                    libraryManager.toggleFavorite(from: controller.request)
                    HapticManager.shared.impact()
                } label: {
                    Image(systemName: isFavorite ? "star.fill" : "star")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(isFavorite ? .yellow : .white.opacity(0.85))
                        .frame(width: 36, height: 36)
                        .background(Color.white.opacity(0.1), in: Circle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            // 16:9 播放器主视窗
            videoSurface
                .aspectRatio(16 / 9, contentMode: .fit)
                .background(Color.black)

            // 快捷控制条（均分自适应屏幕宽度，点播显示 4 按钮，直播自动隐藏 +15s 显示 3 按钮）
            HStack(spacing: 8) {
                rateMenu(compact: false)

                if controller.request.kind == .vod {
                    Button {
                        controller.skipForward(seconds: 15)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "goforward.15")
                                .font(.caption2.weight(.semibold))
                            Text("+15s")
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(Color.white.opacity(0.12), in: Capsule())
                    }
                }

                Button {
                    toggleOrientation()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "rotate.right")
                            .font(.caption2.weight(.medium))
                        Text("横屏")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Color.white.opacity(0.1), in: Capsule())
                }

                Button {
                    controller.retry(useLocalProxy: !controller.isUsingLocalProxy)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.caption2.weight(.medium))
                        Text(controller.isUsingLocalProxy ? "切直连" : "切代理")
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity)
                    .frame(height: 34)
                    .background(Color.white.opacity(0.1), in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Divider().overlay(Color.white.opacity(0.1))

            // 选线路与选集区 / 频道详情区
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if controller.request.playSources.count > 1 {
                        sourceSelectorSection
                    }

                    if let currentSource = controller.currentSource,
                       controller.request.kind == .vod || currentSource.episodes.count > 1 {
                        episodeGridSection(source: currentSource)
                    } else if let channel = controller.request.liveChannel {
                        liveChannelInfoCard(channel)
                    }

                    if let vod = controller.request.vodItem, !vod.summary.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("简介")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                            Text(vod.summary)
                                .font(.footnote)
                                .foregroundStyle(.white.opacity(0.6))
                                .lineSpacing(4)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(red: 22/255, green: 22/255, blue: 24/255), in: RoundedRectangle(cornerRadius: 14))
                    }
                }
                .padding(16)
            }
        }
    }

    // MARK: - 视频画布与状态浮层

    private var videoSurface: some View {
        ZStack {
            NativeAVPlayerRepresentable(player: controller.player)

            if controller.isLoading && controller.errorMessage == nil {
                VStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(1.1)
                    Text("正在缓冲流媒体…")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .allowsHitTesting(false)
            }

            if let errorMessage = controller.errorMessage {
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.orange)
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)

                    HStack(spacing: 12) {
                        Button {
                            controller.retry(useLocalProxy: true)
                        } label: {
                            Text("重试")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.black)
                                .padding(.horizontal, 18)
                                .padding(.vertical, 8)
                                .background(Color.white, in: Capsule())
                        }

                        if controller.isUsingLocalProxy {
                            Button {
                                controller.retry(useLocalProxy: false)
                            } label: {
                                Text("直连重试")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Color.white.opacity(0.18), in: Capsule())
                            }
                        }
                    }
                }
                .padding(20)
                .background(Color.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 16))
                .padding(20)
            }
        }
    }

    // MARK: - 倍速选择菜单

    private func rateMenu(compact: Bool) -> some View {
        Menu {
            ForEach(controller.availableRates, id: \.self) { rate in
                Button {
                    controller.setRate(rate)
                } label: {
                    HStack {
                        Text(formatRate(rate))
                        if abs(controller.playbackRate - rate) < 0.01 {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Text(formatRate(controller.playbackRate))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, compact ? 12 : 6)
                .frame(maxWidth: compact ? nil : CGFloat.infinity)
                .frame(height: compact ? 32 : 34)
                .background(
                    compact ? AnyShapeStyle(.ultraThinMaterial) : AnyShapeStyle(Color.white.opacity(0.1)),
                    in: Capsule()
                )
        }
    }

    private func formatRate(_ rate: Float) -> String {
        if rate == floor(rate) {
            return String(format: "%.1fx", rate)
        }
        return String(format: "%gx", rate)
    }

    // MARK: - 多线路与多集选择

    private var hasMultipleChoices: Bool {
        controller.request.playSources.count > 1 || (controller.currentSource?.episodes.count ?? 0) > 1
    }

    private var sourceSelectorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("切换线路")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white.opacity(0.85))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(controller.request.playSources.enumerated()), id: \.element.id) { idx, source in
                        let selected = idx == controller.selectedSourceIndex
                        Button {
                            controller.selectSource(index: idx)
                        } label: {
                            HStack(spacing: 4) {
                                Text(source.name)
                                if source.containsHLS {
                                    Text("HLS")
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(selected ? Color.black.opacity(0.2) : PureTheme.accent.opacity(0.25), in: Capsule())
                                }
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(selected ? .black : .white.opacity(0.85))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(selected ? Color.white : Color(red: 22/255, green: 22/255, blue: 24/255), in: Capsule())
                        }
                    }
                }
            }
        }
    }

    private func episodeGridSection(source: VodPlaySource) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("选集")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                Spacer()
                Text("共 \(source.episodes.count) 集")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.5))
            }

            let columns = [GridItem(.adaptive(minimum: 78), spacing: 8)]
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(Array(source.episodes.enumerated()), id: \.element.id) { idx, ep in
                    let selected = idx == controller.selectedEpisodeIndex
                    Button {
                        controller.selectEpisode(index: idx)
                    } label: {
                        Text(ep.title)
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? .black : .white.opacity(0.85))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 10)
                            .background(
                                selected ? Color.white : Color(red: 22/255, green: 22/255, blue: 24/255),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                    }
                }
            }
        }
    }

    private func liveChannelInfoCard(_ channel: LiveChannel) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(PureTheme.liveDot)
                    .frame(width: 8, height: 8)
                Text("直播频道信息")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 6) {
                infoRow(label: "所属分组", value: channel.group)
                infoRow(label: "来源配置", value: channel.sourceName)
                infoRow(label: "切片清洗", value: channel.enableHLSAdClean ? "已开启" : "已关闭")
                infoRow(label: "流媒体地址", value: channel.streamURL)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(red: 22/255, green: 22/255, blue: 24/255), in: RoundedRectangle(cornerRadius: 14))
    }

    private func infoRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.5))
                .frame(width: 68, alignment: .leading)
            Text(value)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
                .lineLimit(2)
        }
    }

    private var episodePickerSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if controller.request.playSources.count > 1 {
                        sourceSelectorSection
                    }
                    if let source = controller.currentSource {
                        episodeGridSection(source: source)
                    }
                }
                .padding(16)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("线路与选集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        showEpisodeSheetInLandscape = false
                    }
                }
            }
        }
    }

    // MARK: - 动作

    private func toggleOrientation() {
        HapticManager.shared.tap()
        if isLandscape {
            AppDelegate.updateOrientation(lock: .allButUpsideDown, request: .portrait)
        } else {
            AppDelegate.updateOrientation(lock: .allButUpsideDown, request: .landscapeRight)
        }
    }

    private func closePlayer() {
        HapticManager.shared.tap()
        dismiss()
    }
}
