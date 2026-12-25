import Foundation
import Combine

@MainActor
final class LibraryManager: ObservableObject {
    static let shared = LibraryManager()

    @Published private(set) var favorites: [FavoriteItem] = []
    @Published private(set) var history: [HistoryRecord] = []

    private let favoritesURL: URL
    private let historyURL: URL
    private let maxHistoryCount = 100

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = appSupport.appendingPathComponent("PureStream", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        self.favoritesURL = folder.appendingPathComponent("favorites.json")
        self.historyURL = folder.appendingPathComponent("history.json")

        loadAll()
    }

    // MARK: - 收藏夹

    func isFavorite(id: String) -> Bool {
        favorites.contains { $0.id == id }
    }

    func toggleFavorite(channel: LiveChannel) {
        let item = FavoriteItem.from(channel: channel)
        toggleFavorite(item)
    }

    func toggleFavorite(vod: VodItem) {
        let item = FavoriteItem.from(vod: vod)
        toggleFavorite(item)
    }

    func toggleFavorite(from request: PlaybackRequest) {
        if let channel = request.liveChannel {
            toggleFavorite(channel: channel)
        } else if let vod = request.vodItem {
            toggleFavorite(vod: vod)
        }
    }

    private func toggleFavorite(_ item: FavoriteItem) {
        if let index = favorites.firstIndex(where: { $0.id == item.id }) {
            favorites.remove(at: index)
        } else {
            favorites.insert(item, at: 0)
        }
        saveFavorites()
    }

    func removeFavorite(id: String) {
        favorites.removeAll { $0.id == id }
        saveFavorites()
    }

    // MARK: - 播放历史

    func recordPlayback(request: PlaybackRequest, sourceIndex: Int, episodeIndex: Int) {
        let episodeTitle: String
        if request.playSources.indices.contains(sourceIndex),
           request.playSources[sourceIndex].episodes.indices.contains(episodeIndex) {
            episodeTitle = request.playSources[sourceIndex].episodes[episodeIndex].title
        } else {
            episodeTitle = request.kind == .live ? "直播" : "正片"
        }

        let recordId = request.favoriteId
        let record = HistoryRecord(
            id: recordId,
            kind: request.kind,
            title: request.title,
            subtitle: request.subtitle,
            coverURL: request.coverURL,
            sourceIndex: sourceIndex,
            episodeIndex: episodeIndex,
            episodeTitle: episodeTitle,
            watchedAt: Date(),
            liveChannel: request.liveChannel,
            vodItem: request.vodItem
        )

        history.removeAll { $0.id == recordId }
        history.insert(record, at: 0)
        if history.count > maxHistoryCount {
            history = Array(history.prefix(maxHistoryCount))
        }
        saveHistory()
    }

    func removeHistory(id: String) {
        history.removeAll { $0.id == id }
        saveHistory()
    }

    func clearHistory() {
        history.removeAll()
        saveHistory()
    }

    // MARK: - 本地 JSON 持久化

    private func loadAll() {
        if let data = try? Data(contentsOf: favoritesURL),
           let decoded = try? JSONDecoder().decode([FavoriteItem].self, from: data) {
            favorites = decoded
        }
        if let data = try? Data(contentsOf: historyURL),
           let decoded = try? JSONDecoder().decode([HistoryRecord].self, from: data) {
            history = decoded
        }
    }

    private func saveFavorites() {
        if let data = try? JSONEncoder().encode(favorites) {
            try? data.write(to: favoritesURL, options: .atomic)
        }
    }

    private func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: historyURL, options: .atomic)
        }
    }
}
