import SwiftUI

struct LiveTabView: View {
    @EnvironmentObject private var sourceManager: SourceManager
    @EnvironmentObject private var libraryManager: LibraryManager

    let onPlay: (PlaybackRequest) -> Void

    @State private var searchText: String = ""
    @State private var selectedGroup: String = "全部"
    @State private var hasLoadedOnce: Bool = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var groups: [String] {
        var seen = Set<String>()
        var ordered: [String] = ["全部"]
        for channel in sourceManager.liveChannels {
            if !seen.contains(channel.group) {
                seen.insert(channel.group)
                ordered.append(channel.group)
            }
        }
        return ordered
    }

    private var filteredChannels: [LiveChannel] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sourceManager.liveChannels.filter { channel in
            let matchesGroup = (selectedGroup == "全部" || channel.group == selectedGroup)
            let matchesSearch = keyword.isEmpty
                || channel.name.lowercased().contains(keyword)
                || channel.group.lowercased().contains(keyword)
                || channel.sourceName.lowercased().contains(keyword)
            return matchesGroup && matchesSearch
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                PureTheme.background.ignoresSafeArea()

                VStack(spacing: 0) {
                    if groups.count > 1 {
                        groupFilterBar
                    }

                    contentArea
                }
            }
            .navigationTitle("直播")
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索频道名称或分组")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        HapticManager.shared.tap()
                        Task {
                            await sourceManager.refreshLiveChannels()
                        }
                    } label: {
                        if sourceManager.isLoadingLive {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(sourceManager.isLoadingLive)
                }
            }
            .task {
                if !hasLoadedOnce {
                    hasLoadedOnce = true
                    await sourceManager.refreshLiveChannels()
                }
            }
            .onChange(of: sourceManager.sources) { _ in
                Task {
                    await sourceManager.refreshLiveChannels()
                }
            }
        }
    }

    private var groupFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(groups, id: \.self) { group in
                    let isSelected = (selectedGroup == group)
                    Button {
                        selectedGroup = group
                        HapticManager.shared.selection()
                    } label: {
                        Text(group)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? PureTheme.invertedText : .primary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background {
                                if isSelected {
                                    Capsule().fill(Color.primary)
                                } else {
                                    Capsule()
                                        .fill(PureTheme.cardBackground)
                                        .overlay(Capsule().strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7))
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var contentArea: some View {
        if sourceManager.isLoadingLive && sourceManager.liveChannels.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在解析直播源…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredChannels.isEmpty {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: "tv.slash")
                        .font(.system(size: 38, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(sourceManager.liveErrorMessage ?? (searchText.isEmpty ? "暂无可播放频道" : "未找到匹配的频道"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("重新加载") {
                        Task {
                            await sourceManager.refreshLiveChannels()
                        }
                    }
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .adaptiveGlassCapsule()
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 90)
            }
            .refreshable {
                await sourceManager.refreshLiveChannels()
            }
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(filteredChannels) { channel in
                        LiveChannelCard(
                            channel: channel,
                            isFavorite: libraryManager.isFavorite(id: "live_\(channel.id)"),
                            onTap: {
                                onPlay(.live(channel))
                            },
                            onToggleFavorite: {
                                libraryManager.toggleFavorite(channel: channel)
                                HapticManager.shared.impact()
                            }
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .padding(.bottom, 24)
            }
            .refreshable {
                await sourceManager.refreshLiveChannels()
            }
        }
    }
}

// MARK: - 直播频道极简卡片

private struct LiveChannelCard: View {
    let channel: LiveChannel
    let isFavorite: Bool
    let onTap: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topLeading) {
                    CachedAsyncImage(
                        urlString: channel.logoURL,
                        headers: channel.headers,
                        contentMode: .fit,
                        placeholderIcon: "play.tv"
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 98)
                    .background(Color.primary.opacity(0.04))
                    .clipped()

                    // 左上角「在线」状态标识
                    HStack(spacing: 4) {
                        Circle()
                            .fill(PureTheme.liveDot)
                            .frame(width: 6, height: 6)
                        Text("在线")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.62), in: Capsule())
                    .padding(8)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(channel.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 2)
                        if isFavorite {
                            Image(systemName: "star.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.yellow)
                        }
                    }

                    Text(channel.group)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
            }
            .background(PureTheme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(PureTheme.hairlineBorder, lineWidth: 0.7)
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                onTap()
            } label: {
                Label("立即播放", systemImage: "play.fill")
            }
            Button {
                onToggleFavorite()
            } label: {
                Label(isFavorite ? "取消收藏" : "加入收藏", systemImage: isFavorite ? "star.slash" : "star")
            }
        }
    }
}
