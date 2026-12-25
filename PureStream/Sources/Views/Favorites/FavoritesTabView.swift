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

    var body: some View {
        NavigationStack {
            ZStack {
                PureTheme.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    // 原生分段控件，保留系统默认材质与水滴滑动手感
                    Picker("列表切换", selection: $segment) {
                        ForEach(LibrarySegment.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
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
            List {
                ForEach(libraryManager.favorites) { item in
                    Button {
                        playFavorite(item)
                    } label: {
                        HStack(spacing: 12) {
                            CachedAsyncImage(
                                urlString: item.coverURL,
                                headers: item.liveChannel?.headers ?? item.vodItem?.headers ?? [:],
                                contentMode: item.kind == .live ? .fit : .fill,
                                placeholderIcon: item.kind == .live ? "play.tv" : "film"
                            )
                            .frame(width: 60, height: 60)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(item.kind == .live ? "直播" : "影片")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(item.kind == .live ? PureTheme.liveDot : PureTheme.accent)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(
                                            (item.kind == .live ? PureTheme.liveDot : PureTheme.accent).opacity(0.15),
                                            in: Capsule()
                                        )
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                }

                                Text(item.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            Spacer()

                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 22))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                    .listRowBackground(PureTheme.cardBackground)
                }
                .onDelete { offsets in
                    for index in offsets {
                        let item = libraryManager.favorites[index]
                        libraryManager.removeFavorite(id: item.id)
                    }
                    HapticManager.shared.impact()
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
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
                            CachedAsyncImage(
                                urlString: record.coverURL,
                                headers: record.liveChannel?.headers ?? record.vodItem?.headers ?? [:],
                                contentMode: record.kind == .live ? .fit : .fill,
                                placeholderIcon: record.kind == .live ? "play.tv" : "film"
                            )
                            .frame(width: 60, height: 60)
                            .background(Color.primary.opacity(0.05))
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

                            VStack(alignment: .leading, spacing: 4) {
                                Text(record.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                HStack(spacing: 6) {
                                    Text(record.kind == .live ? "直播" : "续看：\(record.episodeTitle)")
                                        .font(.caption)
                                        .foregroundStyle(PureTheme.accent)
                                        .lineLimit(1)
                                    Text("·")
                                        .foregroundStyle(.secondary)
                                    Text(Self.relativeTime(record.watchedAt))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Spacer()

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

    private func playFavorite(_ item: FavoriteItem) {
        if let channel = item.liveChannel {
            onPlay(.live(channel))
        } else if let vod = item.vodItem {
            onPlay(.vod(vod, sourceIndex: 0, episodeIndex: 0))
        }
    }

    private func playHistory(_ record: HistoryRecord) {
        if let channel = record.liveChannel {
            onPlay(.live(channel))
        } else if let vod = record.vodItem {
            onPlay(.vod(vod, sourceIndex: record.sourceIndex, episodeIndex: record.episodeIndex))
        }
    }

    private static func relativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
