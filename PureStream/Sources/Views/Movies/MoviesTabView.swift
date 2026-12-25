import SwiftUI

struct MoviesTabView: View {
    @EnvironmentObject private var sourceManager: SourceManager
    @EnvironmentObject private var libraryManager: LibraryManager

    let onPlay: (PlaybackRequest) -> Void

    @State private var selectedSourceId: UUID?
    @State private var searchText: String = ""
    @State private var activeKeyword: String = ""
    @State private var categories: [VodCategory] = []
    @State private var selectedCategoryId: String?

    @State private var items: [VodItem] = []
    @State private var currentPage: Int = 1
    @State private var totalPages: Int = 1
    @State private var isLoadingInitial: Bool = false
    @State private var isLoadingMore: Bool = false
    @State private var errorMessage: String?

    @State private var selectedVodForDetail: VodItem?

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    private var cmsSources: [MediaSource] {
        sourceManager.enabledCMSSources
    }

    private var activeSource: MediaSource? {
        if let id = selectedSourceId,
           let matched = cmsSources.first(where: { $0.id == id }) {
            return matched
        }
        return cmsSources.first
    }

    var body: some View {
        NavigationStack {
            ZStack {
                PureTheme.background.ignoresSafeArea()

                if cmsSources.isEmpty {
                    emptyCMSSourceState
                } else {
                    VStack(spacing: 0) {
                        if !categories.isEmpty && activeKeyword.isEmpty {
                            categoryBar
                        }
                        movieGridContent
                    }
                }
            }
            .navigationTitle("影片")
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "输入关键词搜索当前 CMS 源")
            .onSubmit(of: .search) {
                activeKeyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                Task { await reloadVideos() }
            }
            .onChange(of: searchText) { newValue in
                if newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !activeKeyword.isEmpty {
                    activeKeyword = ""
                    Task { await reloadVideos() }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if !cmsSources.isEmpty {
                        Menu {
                            ForEach(cmsSources) { source in
                                Button {
                                    selectedSourceId = source.id
                                    selectedCategoryId = nil
                                    categories = []
                                    HapticManager.shared.selection()
                                    Task { await loadSourceAndVideos() }
                                } label: {
                                    HStack {
                                        Text(source.name)
                                        if activeSource?.id == source.id {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(activeSource?.name ?? "切换源")
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .adaptiveGlassCapsule()
                        }
                    }
                }
            }
            .sheet(item: $selectedVodForDetail) { vod in
                VodDetailSheet(vod: vod) { sourceIndex, episodeIndex in
                    selectedVodForDetail = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        onPlay(.vod(vod, sourceIndex: sourceIndex, episodeIndex: episodeIndex))
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .task {
                if selectedSourceId == nil {
                    selectedSourceId = cmsSources.first?.id
                }
                if items.isEmpty && activeSource != nil {
                    await loadSourceAndVideos()
                }
            }
            .onChange(of: sourceManager.sources) { _ in
                if let current = selectedSourceId,
                   !cmsSources.contains(where: { $0.id == current }) {
                    selectedSourceId = cmsSources.first?.id
                    categories = []
                    selectedCategoryId = nil
                } else if selectedSourceId == nil {
                    selectedSourceId = cmsSources.first?.id
                }
                if activeSource != nil {
                    Task { await loadSourceAndVideos() }
                } else {
                    items = []
                    categories = []
                }
            }
        }
    }

    private var emptyCMSSourceState: some View {
        VStack(spacing: 14) {
            Image(systemName: "film.stack")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text("尚未添加标准 CMS 影片源")
                .font(.headline)
                .foregroundStyle(.primary)
            Text("请前往「设置 → 源管理」新增标准苹果 CMS（MacCMS）JSON 接口地址。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                categoryChip(title: "全部", isSelected: selectedCategoryId == nil) {
                    selectedCategoryId = nil
                    HapticManager.shared.selection()
                    Task { await reloadVideos() }
                }

                ForEach(categories) { category in
                    categoryChip(title: category.name, isSelected: selectedCategoryId == category.id) {
                        selectedCategoryId = category.id
                        HapticManager.shared.selection()
                        Task { await reloadVideos() }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func categoryChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? PureTheme.invertedText : .primary)
                .padding(.horizontal, 13)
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

    @ViewBuilder
    private var movieGridContent: some View {
        if isLoadingInitial && items.isEmpty {
            VStack(spacing: 12) {
                ProgressView()
                Text("正在获取影片列表…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if items.isEmpty {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(errorMessage ?? "当前条件暂无影片数据")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                    Button("重试加载") {
                        Task { await reloadVideos() }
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
                await reloadVideos()
            }
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(items) { vod in
                        VodPosterCard(
                            vod: vod,
                            isFavorite: libraryManager.isFavorite(id: "vod_\(vod.id)"),
                            onTap: {
                                HapticManager.shared.tap()
                                selectedVodForDetail = vod
                            },
                            onQuickPlay: {
                                onPlay(.vod(vod, sourceIndex: 0, episodeIndex: 0))
                            },
                            onToggleFavorite: {
                                libraryManager.toggleFavorite(vod: vod)
                                HapticManager.shared.impact()
                            }
                        )
                        .onAppear {
                            if vod.id == items.last?.id {
                                Task { await loadNextPageIfNeeded() }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)

                // 触底分页状态指示
                Group {
                    if isLoadingMore {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("正在加载第 \(currentPage + 1) 页…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 20)
                    } else if currentPage >= totalPages {
                        Text("已加载全部 \(items.count) 部影片")
                            .font(.caption2)
                            .foregroundStyle(.secondary.opacity(0.7))
                            .padding(.vertical, 20)
                    } else {
                        Color.clear
                            .frame(height: 24)
                            .onAppear {
                                Task { await loadNextPageIfNeeded() }
                            }
                    }
                }
            }
            .refreshable {
                await reloadVideos()
            }
        }
    }

    // MARK: - CMS 数据请求与触底分页

    private func loadSourceAndVideos() async {
        guard let source = activeSource else { return }
        if let fetchedCategories = try? await sourceManager.fetchCMSCategories(from: source),
           !fetchedCategories.isEmpty {
            categories = fetchedCategories
        }
        await reloadVideos()
    }

    private func reloadVideos() async {
        guard let source = activeSource else { return }
        isLoadingInitial = true
        errorMessage = nil
        currentPage = 1
        defer { isLoadingInitial = false }

        do {
            let result = try await sourceManager.fetchCMSVideos(
                from: source,
                page: 1,
                keyword: activeKeyword,
                categoryId: selectedCategoryId
            )
            items = result.items
            currentPage = result.page
            totalPages = result.pageCount
            if categories.isEmpty && !result.categories.isEmpty {
                categories = result.categories
            }
        } catch {
            errorMessage = "加载失败：\(error.localizedDescription)"
            items = []
        }
    }

    private func loadNextPageIfNeeded() async {
        guard let source = activeSource,
              !isLoadingInitial,
              !isLoadingMore,
              currentPage < totalPages else {
            return
        }

        isLoadingMore = true
        defer { isLoadingMore = false }

        let nextPage = currentPage + 1
        do {
            let result = try await sourceManager.fetchCMSVideos(
                from: source,
                page: nextPage,
                keyword: activeKeyword,
                categoryId: selectedCategoryId
            )
            let existingIds = Set(items.map(\.id))
            let newItems = result.items.filter { !existingIds.contains($0.id) }
            items.append(contentsOf: newItems)
            currentPage = nextPage
            totalPages = result.pageCount
        } catch {
            // 分页失败静默保留已有列表，不清空数据
        }
    }
}

// MARK: - 影片海报卡片

private struct VodPosterCard: View {
    let vod: VodItem
    let isFavorite: Bool
    let onTap: () -> Void
    let onQuickPlay: () -> Void
    let onToggleFavorite: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    CachedAsyncImage(
                        urlString: vod.coverURL,
                        headers: vod.headers,
                        contentMode: .fill,
                        placeholderIcon: "film"
                    )
                    .frame(maxWidth: .infinity)
                    .aspectRatio(2.0 / 3.0, contentMode: .fill)
                    .clipped()

                    if !vod.badgeText.isEmpty {
                        Text(vod.badgeText)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.black.opacity(0.68), in: Capsule())
                            .padding(8)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(vod.title)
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

                    Text(vod.typeName.isEmpty ? vod.updateTime : vod.typeName)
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
                onQuickPlay()
            } label: {
                Label("直接播放", systemImage: "play.fill")
            }
            Button {
                onToggleFavorite()
            } label: {
                Label(isFavorite ? "取消收藏" : "加入收藏", systemImage: isFavorite ? "star.slash" : "star")
            }
        }
    }
}
