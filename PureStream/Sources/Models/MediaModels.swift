import Foundation

// MARK: - 源类型

enum SourceType: String, Codable, CaseIterable, Identifiable, Hashable {
    case m3u = "m3u"
    case cms = "cms"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .m3u: return "M3U 直播源"
        case .cms: return "标准 CMS 源"
        }
    }

    var shortLabel: String {
        switch self {
        case .m3u: return "M3U"
        case .cms: return "CMS"
        }
    }
}

// MARK: - 源配置

struct MediaSource: Identifiable, Codable, Hashable {
    var id: UUID
    var name: String
    var type: SourceType
    var url: String
    var isEnabled: Bool
    var userAgent: String
    var referer: String
    var enableHLSAdClean: Bool
    var autoSkipIntroSeconds: Int
    var isBuiltIn: Bool
    var createdAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        type: SourceType,
        url: String,
        isEnabled: Bool = true,
        userAgent: String = "",
        referer: String = "",
        enableHLSAdClean: Bool = true,
        autoSkipIntroSeconds: Int = 0,
        isBuiltIn: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.url = url
        self.isEnabled = isEnabled
        self.userAgent = userAgent
        self.referer = referer
        self.enableHLSAdClean = enableHLSAdClean
        self.autoSkipIntroSeconds = max(0, autoSkipIntroSeconds)
        self.isBuiltIn = isBuiltIn
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id, name, type, url, isEnabled, userAgent, referer
        case enableHLSAdClean, autoSkipIntroSeconds, isBuiltIn, createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        type = try container.decode(SourceType.self, forKey: .type)
        url = try container.decode(String.self, forKey: .url)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        userAgent = try container.decodeIfPresent(String.self, forKey: .userAgent) ?? ""
        referer = try container.decodeIfPresent(String.self, forKey: .referer) ?? ""
        enableHLSAdClean = try container.decodeIfPresent(Bool.self, forKey: .enableHLSAdClean) ?? true
        autoSkipIntroSeconds = max(0, try container.decodeIfPresent(Int.self, forKey: .autoSkipIntroSeconds) ?? 0)
        isBuiltIn = try container.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    var customHeaders: [String: String] {
        var result: [String: String] = [:]
        let trimmedUA = userAgent.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedUA.isEmpty {
            result["User-Agent"] = trimmedUA
        }
        let trimmedReferer = referer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedReferer.isEmpty {
            result["Referer"] = trimmedReferer
        }
        return result
    }
}

// MARK: - 直播频道模型

struct LiveChannel: Identifiable, Codable, Hashable {
    var id: String
    var sourceId: UUID
    var sourceName: String
    var name: String
    var group: String
    var logoURL: String?
    var streamURL: String
    var headers: [String: String]
    var enableHLSAdClean: Bool

    init(
        sourceId: UUID,
        sourceName: String,
        name: String,
        group: String,
        logoURL: String?,
        streamURL: String,
        headers: [String: String],
        enableHLSAdClean: Bool
    ) {
        self.id = "\(sourceId.uuidString)_\(name)_\(streamURL)"
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.name = name
        self.group = group.isEmpty ? "默认分组" : group
        self.logoURL = logoURL?.isEmpty == true ? nil : logoURL
        self.streamURL = streamURL
        self.headers = headers
        self.enableHLSAdClean = enableHLSAdClean
    }
}

// MARK: - CMS 影片模型

struct VodCategory: Identifiable, Codable, Hashable {
    var id: String
    var name: String
}

struct VodEpisode: Identifiable, Codable, Hashable {
    var id: String
    var title: String
    var url: String

    init(id: String = UUID().uuidString, title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }
}

struct VodPlaySource: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var episodes: [VodEpisode]

    init(id: String = UUID().uuidString, name: String, episodes: [VodEpisode]) {
        self.id = id
        self.name = name
        self.episodes = episodes
    }

    var containsHLS: Bool {
        episodes.contains { $0.url.lowercased().contains(".m3u8") }
    }
}

struct VodItem: Identifiable, Codable, Hashable {
    var id: String
    var vodId: String
    var sourceId: UUID
    var sourceName: String
    var title: String
    var coverURL: String?
    var typeName: String
    var remarks: String
    var updateTime: String
    var year: String
    var area: String
    var summary: String
    var playSources: [VodPlaySource]
    var headers: [String: String]
    var enableHLSAdClean: Bool
    var autoSkipIntroSeconds: Int

    init(
        id: String,
        vodId: String,
        sourceId: UUID,
        sourceName: String,
        title: String,
        coverURL: String?,
        typeName: String,
        remarks: String,
        updateTime: String,
        year: String,
        area: String,
        summary: String,
        playSources: [VodPlaySource],
        headers: [String: String],
        enableHLSAdClean: Bool,
        autoSkipIntroSeconds: Int = 0
    ) {
        self.id = id
        self.vodId = vodId
        self.sourceId = sourceId
        self.sourceName = sourceName
        self.title = title
        self.coverURL = coverURL
        self.typeName = typeName
        self.remarks = remarks
        self.updateTime = updateTime
        self.year = year
        self.area = area
        self.summary = summary
        self.playSources = playSources
        self.headers = headers
        self.enableHLSAdClean = enableHLSAdClean
        self.autoSkipIntroSeconds = max(0, autoSkipIntroSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case id, vodId, sourceId, sourceName, title, coverURL
        case typeName, remarks, updateTime, year, area, summary
        case playSources, headers, enableHLSAdClean, autoSkipIntroSeconds
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        vodId = try container.decode(String.self, forKey: .vodId)
        sourceId = try container.decode(UUID.self, forKey: .sourceId)
        sourceName = try container.decode(String.self, forKey: .sourceName)
        title = try container.decode(String.self, forKey: .title)
        coverURL = try container.decodeIfPresent(String.self, forKey: .coverURL)
        typeName = try container.decodeIfPresent(String.self, forKey: .typeName) ?? ""
        remarks = try container.decodeIfPresent(String.self, forKey: .remarks) ?? ""
        updateTime = try container.decodeIfPresent(String.self, forKey: .updateTime) ?? ""
        year = try container.decodeIfPresent(String.self, forKey: .year) ?? ""
        area = try container.decodeIfPresent(String.self, forKey: .area) ?? ""
        summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
        playSources = try container.decodeIfPresent([VodPlaySource].self, forKey: .playSources) ?? []
        headers = try container.decodeIfPresent([String: String].self, forKey: .headers) ?? [:]
        enableHLSAdClean = try container.decodeIfPresent(Bool.self, forKey: .enableHLSAdClean) ?? true
        autoSkipIntroSeconds = max(0, try container.decodeIfPresent(Int.self, forKey: .autoSkipIntroSeconds) ?? 0)
    }

    var badgeText: String {
        if !remarks.isEmpty { return remarks }
        if !typeName.isEmpty { return typeName }
        return updateTime
    }
}

struct VodPageResult {
    let items: [VodItem]
    let page: Int
    let pageCount: Int
    let total: Int
    let categories: [VodCategory]
}

// MARK: - 收藏与历史记录

enum MediaKind: String, Codable, Hashable {
    case live
    case vod
}

struct FavoriteItem: Identifiable, Codable, Hashable {
    var id: String
    var kind: MediaKind
    var title: String
    var subtitle: String
    var coverURL: String?
    var savedAt: Date
    var liveChannel: LiveChannel?
    var vodItem: VodItem?

    static func from(channel: LiveChannel) -> FavoriteItem {
        FavoriteItem(
            id: "live_\(channel.id)",
            kind: .live,
            title: channel.name,
            subtitle: channel.group,
            coverURL: channel.logoURL,
            savedAt: Date(),
            liveChannel: channel,
            vodItem: nil
        )
    }

    static func from(vod: VodItem) -> FavoriteItem {
        FavoriteItem(
            id: "vod_\(vod.id)",
            kind: .vod,
            title: vod.title,
            subtitle: vod.badgeText.isEmpty ? vod.sourceName : vod.badgeText,
            coverURL: vod.coverURL,
            savedAt: Date(),
            liveChannel: nil,
            vodItem: vod
        )
    }
}

struct HistoryRecord: Identifiable, Codable, Hashable {
    var id: String
    var kind: MediaKind
    var title: String
    var subtitle: String
    var coverURL: String?
    var sourceIndex: Int
    var episodeIndex: Int
    var episodeTitle: String
    var playbackPosition: Double
    var duration: Double
    var watchedAt: Date
    var liveChannel: LiveChannel?
    var vodItem: VodItem?

    init(
        id: String,
        kind: MediaKind,
        title: String,
        subtitle: String,
        coverURL: String?,
        sourceIndex: Int,
        episodeIndex: Int,
        episodeTitle: String,
        playbackPosition: Double = 0,
        duration: Double = 0,
        watchedAt: Date,
        liveChannel: LiveChannel?,
        vodItem: VodItem?
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.coverURL = coverURL
        self.sourceIndex = sourceIndex
        self.episodeIndex = episodeIndex
        self.episodeTitle = episodeTitle
        self.playbackPosition = max(0, playbackPosition)
        self.duration = max(0, duration)
        self.watchedAt = watchedAt
        self.liveChannel = liveChannel
        self.vodItem = vodItem
    }

    enum CodingKeys: String, CodingKey {
        case id, kind, title, subtitle, coverURL
        case sourceIndex, episodeIndex, episodeTitle
        case playbackPosition, duration, watchedAt
        case liveChannel, vodItem
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        kind = try container.decode(MediaKind.self, forKey: .kind)
        title = try container.decode(String.self, forKey: .title)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle) ?? ""
        coverURL = try container.decodeIfPresent(String.self, forKey: .coverURL)
        sourceIndex = try container.decodeIfPresent(Int.self, forKey: .sourceIndex) ?? 0
        episodeIndex = try container.decodeIfPresent(Int.self, forKey: .episodeIndex) ?? 0
        episodeTitle = try container.decodeIfPresent(String.self, forKey: .episodeTitle) ?? ""
        playbackPosition = max(0, try container.decodeIfPresent(Double.self, forKey: .playbackPosition) ?? 0)
        duration = max(0, try container.decodeIfPresent(Double.self, forKey: .duration) ?? 0)
        watchedAt = try container.decodeIfPresent(Date.self, forKey: .watchedAt) ?? Date()
        liveChannel = try container.decodeIfPresent(LiveChannel.self, forKey: .liveChannel)
        vodItem = try container.decodeIfPresent(VodItem.self, forKey: .vodItem)
    }

    var progressRatio: Double {
        guard duration > 1, playbackPosition > 0 else { return 0 }
        return min(1, max(0, playbackPosition / duration))
    }
}

// MARK: - 播放请求上下文

struct PlaybackRequest: Identifiable, Hashable {
    let id: String
    let kind: MediaKind
    let title: String
    let subtitle: String
    let coverURL: String?
    let playSources: [VodPlaySource]
    let initialSourceIndex: Int
    let initialEpisodeIndex: Int
    let initialPositionSeconds: Double
    let headers: [String: String]
    let enableHLSAdClean: Bool
    let autoSkipIntroSeconds: Int
    let liveChannel: LiveChannel?
    let vodItem: VodItem?

    var favoriteId: String {
        switch kind {
        case .live:
            return "live_\(liveChannel?.id ?? id)"
        case .vod:
            return "vod_\(vodItem?.id ?? id)"
        }
    }

    static func live(_ channel: LiveChannel) -> PlaybackRequest {
        let ep = VodEpisode(id: channel.id, title: "直播流", url: channel.streamURL)
        let source = VodPlaySource(id: channel.sourceId.uuidString, name: channel.sourceName, episodes: [ep])
        return PlaybackRequest(
            id: "play_live_\(channel.id)",
            kind: .live,
            title: channel.name,
            subtitle: channel.group,
            coverURL: channel.logoURL,
            playSources: [source],
            initialSourceIndex: 0,
            initialEpisodeIndex: 0,
            initialPositionSeconds: 0,
            headers: channel.headers,
            enableHLSAdClean: channel.enableHLSAdClean,
            autoSkipIntroSeconds: 0,
            liveChannel: channel,
            vodItem: nil
        )
    }

    static func vod(
        _ item: VodItem,
        sourceIndex: Int = 0,
        episodeIndex: Int = 0,
        positionSeconds: Double = 0
    ) -> PlaybackRequest {
        let safeSourceIdx = max(0, min(sourceIndex, max(0, item.playSources.count - 1)))
        let episodeCount = item.playSources.indices.contains(safeSourceIdx) ? item.playSources[safeSourceIdx].episodes.count : 0
        let safeEpIdx = max(0, min(episodeIndex, max(0, episodeCount - 1)))
        return PlaybackRequest(
            id: "play_vod_\(item.id)_\(safeSourceIdx)_\(safeEpIdx)_\(Int(positionSeconds))",
            kind: .vod,
            title: item.title,
            subtitle: item.badgeText,
            coverURL: item.coverURL,
            playSources: item.playSources,
            initialSourceIndex: safeSourceIdx,
            initialEpisodeIndex: safeEpIdx,
            initialPositionSeconds: max(0, positionSeconds),
            headers: item.headers,
            enableHLSAdClean: item.enableHLSAdClean,
            autoSkipIntroSeconds: item.autoSkipIntroSeconds,
            liveChannel: nil,
            vodItem: item
        )
    }
}

// MARK: - 源测试结果

struct SourceTestResult {
    let success: Bool
    let statusCode: Int?
    let latencyMs: Int
    let message: String
}
