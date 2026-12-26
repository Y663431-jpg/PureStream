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
    private let ioQueue = DispatchQueue(label: "com.purestream.library.io", qos: .utility)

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

    // MARK: - 播放历史与进度记忆

    func historyRecord(for recordId: String) -> HistoryRecord? {
        history.first { $0.id == recordId }
    }

    func historyRecord(forVod vod: VodItem) -> HistoryRecord? {
        history.first { $0.id == "vod_\(vod.id)" }
    }

    func recordPlayback(
        request: PlaybackRequest,
        sourceIndex: Int,
        episodeIndex: Int,
        position: Double? = nil,
        duration: Double? = nil
    ) {
        let episodeTitle: String
        if request.playSources.indices.contains(sourceIndex),
           request.playSources[sourceIndex].episodes.indices.contains(episodeIndex) {
            episodeTitle = request.playSources[sourceIndex].episodes[episodeIndex].title
        } else {
            episodeTitle = request.kind == .live ? "直播" : "正片"
        }

        let recordId = request.favoriteId
        let existing = history.first { $0.id == recordId }
        let sameEpisode = existing?.episodeIndex == episodeIndex && existing?.sourceIndex == sourceIndex
        let resolvedPosition = position ?? (sameEpisode ? (existing?.playbackPosition ?? 0) : 0)
        let resolvedDuration = duration ?? (sameEpisode ? (existing?.duration ?? 0) : 0)

        let record = HistoryRecord(
            id: recordId,
            kind: request.kind,
            title: request.title,
            subtitle: request.subtitle,
            coverURL: request.coverURL,
            sourceIndex: sourceIndex,
            episodeIndex: episodeIndex,
            episodeTitle: episodeTitle,
            playbackPosition: resolvedPosition,
            duration: resolvedDuration,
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

    func updatePlaybackProgress(
        recordId: String,
        sourceIndex: Int,
        episodeIndex: Int,
        episodeTitle: String,
        position: Double,
        duration: Double
    ) {
        guard position.isFinite, position >= 0 else { return }
        guard let idx = history.firstIndex(where: { $0.id == recordId }) else { return }
        var updated = history[idx]
        updated.sourceIndex = sourceIndex
        updated.episodeIndex = episodeIndex
        if !episodeTitle.isEmpty {
            updated.episodeTitle = episodeTitle
        }
        updated.playbackPosition = position
        if duration.isFinite && duration > 0 {
            updated.duration = duration
        }
        updated.watchedAt = Date()
        history[idx] = updated
        saveHistory()
    }

    static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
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
        let snapshot = favorites
        let targetURL = favoritesURL
        ioQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: targetURL, options: .atomic)
            }
        }
    }

    private func saveHistory() {
        let snapshot = history
        let targetURL = historyURL
        ioQueue.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: targetURL, options: .atomic)
            }
        }
    }
}
