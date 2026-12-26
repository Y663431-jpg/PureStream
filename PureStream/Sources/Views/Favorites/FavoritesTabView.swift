import SwiftUI

private enum LibrarySegment: String, CaseIterable, Identifiable {
    case favorites = "我的收藏"
    case history = "播放历史"

    var id: String { rawValue }
}

struct FavoritesTabView: View {
    @EnvironmentObject private var libraryManager: LibraryManager

    let onPlay: (PlaybackRequest) -> Void

    @State private var segment: LibrarySegment = .favorites
    @State private var showClearHistoryConfirm: Bool = false
    @State private var selectedVodForDetail: VodItem?
    @State private var pendingPlayback: PlaybackRequest?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        NavigationStack {
            ZStack {
                PureTheme.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    Picker("列表切换", selection: $segment) {
                        ForEach(LibrarySegment.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .onChange(of: segment) { _ in
                        HapticManager.shared.selection()
                    }

                    if segment == .favorites {
                        favoritesContent
                    } else {
                        historyContent
                    }
                }
            }
            .navigationTitle("收藏")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if segment == .history && !libraryManager.history.isEmpty {
                        Button("清空") {
                            showClearHistoryConfirm = true
                        }
                        .foregroundStyle(.red)
                    }
                }
            }
            .confirmationDialog("确认清空所有播放历史？", isPresented: $showClearHistoryConfirm, titleVisibility: .visible) {
                Button("清空历史记录", role: .destructive) {
                    libraryManager.clearHistory()
                    HapticManager.shared.impact()
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(item: $selectedVodForDetail, onDismiss: {
                if let next = pendingPlayback {
                    pendingPlayback = nil
                    onPlay(next)
                }
            }) { vod in
                VodDetailSheet(vod: vod) { sourceIndex, episodeIndex, position in
                    pendingPlayback = .vod(
                        vod,
                        sourceIndex: sourceIndex,
                        episodeIndex: episodeIndex,
                        positionSeconds: position
                    )
                    selectedVodForDetail = nil
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    @ViewBuilder
    private var favoritesContent: some View {
        if libraryManager.favorites.isEmpty {
            emptyState(
                icon: "star",
                title: "还没有收藏内容",
                subtitle: "在直播频道、影片卡片长按或播放页点击星标即可加入收藏夹。"
            )
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(libraryManager.favorites) { item in
                        FavoriteGridCard(
                            item: item,
                            onTap: {
                                playFavorite(item)
                            },
                            onShowDetail: item.vodItem != nil ? {
                                selectedVodForDetail = item.vodItem
                            } : nil,
                            onRemove: {
                                libraryManager.removeFavorite(id: item.id)
                                HapticManager.shared.impact()
                            }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                .padding(.bottom, 24)
            }
        }
    }

    @ViewBuilder
    private var historyContent: some View {
        if libraryManager.history.isEmpty {
            emptyState(
                icon: "clock.arrow.circlepath",
                title: "暂无播放历史",
                subtitle: "播放过的直播频道与影片会自动保存在本机，方便下次续看。"
            )
        } else {
            List {
                ForEach(libraryManager.history) { record in
                    Button {
                        playHistory(record)
                    } label: {
                        HStack(spacing: 12) {
                            PureTheme.elevatedSurface
                                .frame(width: 88, height: 55)
                                .overlay {
                                    CachedAsyncImage(
                                        urlString: record.coverURL,
                                        headers: record.liveChannel?.headers ?? record.vodItem?.headers ?? [:],
                                        contentMode: .fill,
                                        placeholderIcon: record.kind == .live ? "play.tv" : "film"
                                    )
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .clipped()

                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                HStack(spacing: 6) {
                                    Text(historyProgressSubtitle(for: record))
                                        .font(.caption)
                                        .foregroundStyle(PureTheme.accent)
                                        .lineLimit(1)
                                    Text("·")
                                        .foregroundStyle(.secondary)
                                    Text(Self.relativeTime(record.watchedAt))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }

                                if record.kind == .vod && record.progressRatio > 0.01 {
                                    ProgressView(value: record.progressRatio)
                                        .tint(PureTheme.accent)
                                        .scaleEffect(x: 1, y: 0.7, anchor: .center)
                                }
                            }

                            Spacer(minLength: 4)

                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(PureTheme.cardBackground)
                }
                .onDelete { offsets in
                    for index in offsets {
                        let record = libraryManager.history[index]
                        libraryManager.removeHistory(id: record.id)
                    }
                    HapticManager.shared.impact()
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
    }

    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 38, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func historyProgressSubtitle(for record: HistoryRecord) -> String {
        if record.kind == .live {
            return "直播"
        }
        if record.playbackPosition >= 5 {
            return "续看：\(record.episodeTitle) · \(LibraryManager.formatTime(record.playbackPosition))"
        }
        return "续看：\(record.episodeTitle)"
    }

    private func playFavorite(_ item: FavoriteItem) {
        if let channel = item.liveChannel {
            onPlay(.live(channel))
        } else if let vod = item.vodItem {
            if let record = libraryManager.historyRecord(forVod: vod) {
                onPlay(.vod(
                    vod,
                    sourceIndex: record.sourceIndex,
                    episodeIndex: record.episodeIndex,
                    positionSeconds: record.playbackPosition
                ))
            } else {
                onPlay(.vod(vod, sourceIndex: 0, episodeIndex: 0))
            }
        }
    }

    private func playHistory(_ record: HistoryRecord) {
        if let channel = record.liveChannel {
            onPlay(.live(channel))
        } else if let vod = record.vodItem {
            onPlay(.vod(
                vod,
                sourceIndex: record.sourceIndex,
                episodeIndex: record.episodeIndex,
                positionSeconds: record.playbackPosition
            ))
        }
    }

    private static func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - 收藏双列卡片（与直播/影片保持一致的 16:10 占位裁切 + 图文上下分离）

private struct FavoriteGridCard: View {
    let item: FavoriteItem
    let onTap: () -> Void
    let onShowDetail: (() -> Void)?
    let onRemove: () -> Void

    private var subtitleText: String {
        let tag = item.kind == .live ? "直播" : "影片"
        if item.subtitle.isEmpty {
            return tag
        }
        return "\(tag) · \(item.subtitle)"
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                PureTheme.elevatedSurface
                    .aspectRatio(16.0 / 10.0, contentMode: .fit)
                    .overlay {
                        CachedAsyncImage(
                            urlString: item.coverURL,
                            headers: item.liveChannel?.headers ?? item.vodItem?.headers ?? [:],
                            contentMode: .fill,
                            placeholderIcon: item.kind == .live ? "play.tv" : "film"
                        )
                    }
                    .clipped()

                VStack(alignment: .leading, spacing: 6) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2, reservesSpace: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text(subtitleText)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(PureTheme.cardBackground)
            }
            .frame(maxWidth: .infinity)
            .background(PureTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .clipped()
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onTap()
            } label: {
                Label("立即播放", systemImage: "play.fill")
            }
            if let onShowDetail {
                Button {
                    onShowDetail()
                } label: {
                    Label("详情与选集", systemImage: "list.bullet.rectangle")
                }
            }
            Button(role: .destructive) {
                onRemove()
            } label: {
                Label("移出收藏", systemImage: "star.slash")
            }
        }
    }
}
