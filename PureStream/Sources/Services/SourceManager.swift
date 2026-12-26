import Foundation
import Combine

@MainActor
final class SourceManager: ObservableObject {
    static let shared = SourceManager()

    @Published private(set) var sources: [MediaSource] = []
    @Published private(set) var liveChannels: [LiveChannel] = []
    @Published var isLoadingLive: Bool = false
    @Published var liveErrorMessage: String?

    private let storageKey = "PureStream.MediaSources.v1"
    private let session: URLSession

    private init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 18
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
        loadSources()
    }

    // MARK: - 源列表持久化

    var enabledM3USources: [MediaSource] {
        sources.filter { $0.isEnabled && $0.type == .m3u }
    }

    var enabledCMSSources: [MediaSource] {
        sources.filter { $0.isEnabled && $0.type == .cms }
    }

    private func loadSources() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([MediaSource].self, from: data),
           !decoded.isEmpty {
            self.sources = decoded
            return
        }

        // 首次启动默认内置 1 条苹果官方公开测试 HLS 流（bipbop）供开箱即用验证
        let builtInBipBop = MediaSource(
            name: "Apple BipBop 官方测试流",
            type: .m3u,
            url: "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8",
            isEnabled: true,
            userAgent: "",
            referer: "",
            enableHLSAdClean: true,
            isBuiltIn: true
        )
        self.sources = [builtInBipBop]
        saveSources()
    }

    private func saveSources() {
        if let data = try? JSONEncoder().encode(sources) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func addSource(_ source: MediaSource) {
        sources.append(source)
        saveSources()
    }

    func updateSource(_ source: MediaSource) {
        guard let index = sources.firstIndex(where: { $0.id == source.id }) else { return }
        sources[index] = source
        saveSources()
    }

    func deleteSource(id: UUID) {
        sources.removeAll { $0.id == id }
        saveSources()
    }

    func toggleSource(id: UUID) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].isEnabled.toggle()
        saveSources()
    }

    // MARK: - 加载全部已启用的 M3U 直播源

    func refreshLiveChannels() async {
        let targets = enabledM3USources
        guard !targets.isEmpty else {
            liveChannels = []
            liveErrorMessage = "暂未启用任何 M3U 直播源，请前往「设置 → 源管理」添加。"
            return
        }

        isLoadingLive = true
        liveErrorMessage = nil
        defer { isLoadingLive = false }

        // 并发拉取全部已启用的 M3U 直播源，避免单个慢源串行阻塞其他源
        var resultsByIndex: [Int: [LiveChannel]] = [:]
        var errorsByIndex: [Int: String] = [:]

        await withTaskGroup(of: (Int, Result<[LiveChannel], Error>).self) { group in
            for (index, source) in targets.enumerated() {
                group.addTask {
                    do {
                        let channels = try await self.fetchLiveChannels(from: source)
                        return (index, .success(channels))
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }

            for await (index, outcome) in group {
                switch outcome {
                case .success(let channels):
                    resultsByIndex[index] = channels
                case .failure(let error):
                    errorsByIndex[index] = "\(targets[index].name)：\(error.localizedDescription)"
                }
            }
        }

        var collected: [LiveChannel] = []
        var errors: [String] = []
        for idx in targets.indices {
            if let list = resultsByIndex[idx] {
                collected.append(contentsOf: list)
            }
            if let err = errorsByIndex[idx] {
                errors.append(err)
            }
        }

        if !collected.isEmpty || self.liveChannels.isEmpty {
            self.liveChannels = collected
        }
        if collected.isEmpty && !errors.isEmpty {
            self.liveErrorMessage = errors.joined(separator: "\n")
        }
    }

    func fetchLiveChannels(from source: MediaSource) async throws -> [LiveChannel] {
        guard let url = URL(string: source.url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw SourceError.invalidURL
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        for (key, value) in source.customHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw SourceError.httpStatus(http.statusCode)
        }

        let text = decodeText(from: data)
        return Self.parseLivePlaylist(content: text, source: source)
    }

    // MARK: - M3U / M3U8 / TXT 直播列表解析

    nonisolated static func parseLivePlaylist(content: String, source: MediaSource) -> [LiveChannel] {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let upperContent = normalized.uppercased()

        // 情况 1：本身就是一个直接可播放的 HLS 流（Master Playlist 或 Media Playlist），如 Apple BipBop
        let isDirectHLSStream = upperContent.contains("#EXTM3U")
            && (upperContent.contains("#EXT-X-STREAM-INF") || upperContent.contains("#EXT-X-TARGETDURATION"))
            && !upperContent.contains("TVG-")
            && !upperContent.contains("GROUP-TITLE")

        if isDirectHLSStream {
            return [
                LiveChannel(
                    sourceId: source.id,
                    sourceName: source.name,
                    name: source.name,
                    group: source.isBuiltIn ? "官方测试" : "直连频道",
                    logoURL: nil,
                    streamURL: source.url.trimmingCharacters(in: .whitespacesAndNewlines),
                    headers: source.customHeaders,
                    enableHLSAdClean: source.enableHLSAdClean
                )
            ]
        }

        // 情况 2：标准 M3U 播放列表（含 #EXTINF）
        if upperContent.contains("#EXTINF") {
            return parseStandardM3U(lines: rawLines, source: source)
        }

        // 情况 3：逗号分隔 TXT 格式（频道名,流地址 / 分组名,#genre#）
        let txtChannels = parseTXTPlaylist(lines: rawLines, source: source)
        if !txtChannels.isEmpty {
            return txtChannels
        }

        // 兜底：若源 URL 本身像是直接的媒体流链接
        let lowerURL = source.url.lowercased()
        if lowerURL.contains(".m3u8") || lowerURL.contains(".flv") || lowerURL.contains(".mp4") {
            return [
                LiveChannel(
                    sourceId: source.id,
                    sourceName: source.name,
                    name: source.name,
                    group: "直连频道",
                    logoURL: nil,
                    streamURL: source.url.trimmingCharacters(in: .whitespacesAndNewlines),
                    headers: source.customHeaders,
                    enableHLSAdClean: source.enableHLSAdClean
                )
            ]
        }

        return []
    }

    private nonisolated static func parseStandardM3U(lines: [String], source: MediaSource) -> [LiveChannel] {
        var channels: [LiveChannel] = []
        var pendingName: String?
        var pendingGroup: String = "默认分组"
        var pendingLogo: String?

        for line in lines {
            if line.hasPrefix("#EXTINF") {
                pendingGroup = extractAttribute(named: "group-title", from: line) ?? "默认分组"
                pendingLogo = extractAttribute(named: "tvg-logo", from: line)

                if let commaIndex = line.lastIndex(of: ",") {
                    let tail = String(line[line.index(after: commaIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !tail.isEmpty {
                        pendingName = tail
                    } else {
                        pendingName = extractAttribute(named: "tvg-name", from: line) ?? "未命名频道"
                    }
                } else {
                    pendingName = extractAttribute(named: "tvg-name", from: line) ?? "未命名频道"
                }
            } else if line.hasPrefix("#") {
                continue
            } else if isValidStreamURL(line) {
                let channelName = pendingName ?? "频道 \(channels.count + 1)"
                channels.append(
                    LiveChannel(
                        sourceId: source.id,
                        sourceName: source.name,
                        name: channelName,
                        group: pendingGroup,
                        logoURL: pendingLogo,
                        streamURL: line,
                        headers: source.customHeaders,
                        enableHLSAdClean: source.enableHLSAdClean
                    )
                )
                pendingName = nil
                pendingGroup = "默认分组"
                pendingLogo = nil
            }
        }
        return channels
    }

    private nonisolated static func parseTXTPlaylist(lines: [String], source: MediaSource) -> [LiveChannel] {
        var channels: [LiveChannel] = []
        var currentGroup = "默认分组"

        for line in lines {
            if line.hasPrefix("#") || line.hasPrefix("//") {
                continue
            }
            guard let commaIndex = line.firstIndex(of: ",") else { continue }
            let left = String(line[..<commaIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
            let right = String(line[line.index(after: commaIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)

            if right.lowercased() == "#genre#" {
                if !left.isEmpty {
                    currentGroup = left
                }
                continue
            }

            // 兼容同一行用 # 分隔的多条线路，优先提取第一条有效地址
            let candidateURLs = right.components(separatedBy: "#")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { isValidStreamURL($0) }

            guard let firstURL = candidateURLs.first, !left.isEmpty else { continue }

            channels.append(
                LiveChannel(
                    sourceId: source.id,
                    sourceName: source.name,
                    name: left,
                    group: currentGroup,
                    logoURL: nil,
                    streamURL: firstURL,
                    headers: source.customHeaders,
                    enableHLSAdClean: source.enableHLSAdClean
                )
            )
        }
        return channels
    }

    private nonisolated static func extractAttribute(named key: String, from line: String) -> String? {
        let pattern = "\(key)\\s*=\\s*\"([^\"]*)\""
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: line) else {
            return nil
        }
        let value = String(line[valueRange]).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private nonisolated static func isValidStreamURL(_ value: String) -> Bool {
        let lower = value.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    // MARK: - 标准苹果 CMS (MacCMS) JSON 接口

    func fetchCMSCategories(from source: MediaSource) async throws -> [VodCategory] {
        let url = try buildCMSURL(base: source.url, queryItems: [
            URLQueryItem(name: "ac", value: "list")
        ])
        let data = try await performGET(url: url, headers: source.customHeaders)
        let decoded = try JSONDecoder().decode(MacCMSResponse.self, from: data)
        return (decoded.classes ?? []).compactMap { item in
            let id = item.typeId.stringValue
            let name = item.typeName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !name.isEmpty else { return nil }
            return VodCategory(id: id, name: name)
        }
    }

    func fetchCMSVideos(
        from source: MediaSource,
        page: Int = 1,
        keyword: String = "",
        categoryId: String? = nil
    ) async throws -> VodPageResult {
        var items: [URLQueryItem] = [
            URLQueryItem(name: "ac", value: "detail"),
            URLQueryItem(name: "pg", value: String(max(1, page)))
        ]
        let trimmedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKeyword.isEmpty {
            items.append(URLQueryItem(name: "wd", value: trimmedKeyword))
        } else if let categoryId, !categoryId.isEmpty {
            items.append(URLQueryItem(name: "t", value: categoryId))
        }

        let url = try buildCMSURL(base: source.url, queryItems: items)
        let data = try await performGET(url: url, headers: source.customHeaders)
        let decoded = try JSONDecoder().decode(MacCMSResponse.self, from: data)

        let categories: [VodCategory] = (decoded.classes ?? []).compactMap { item in
            let id = item.typeId.stringValue
            let name = item.typeName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !name.isEmpty else { return nil }
            return VodCategory(id: id, name: name)
        }

        let vodItems: [VodItem] = (decoded.list ?? []).map { raw in
            let parsedSources = Self.parseCMSPlayURL(
                playFrom: raw.vodPlayFrom ?? "",
                playURL: raw.vodPlayURL ?? ""
            )
            let cleanedSummary = Self.stripHTML(raw.vodContent ?? raw.vodBlurb ?? "")
            let vodId = raw.vodId.stringValue
            return VodItem(
                id: "\(source.id.uuidString)_\(vodId)",
                vodId: vodId,
                sourceId: source.id,
                sourceName: source.name,
                title: (raw.vodName ?? "未命名影片").trimmingCharacters(in: .whitespacesAndNewlines),
                coverURL: Self.normalizeURL(raw.vodPic),
                typeName: raw.typeName ?? "",
                remarks: raw.vodRemarks ?? "",
                updateTime: raw.vodTime ?? "",
                year: raw.vodYear ?? "",
                area: raw.vodArea ?? "",
                summary: cleanedSummary,
                playSources: parsedSources,
                headers: source.customHeaders,
                enableHLSAdClean: source.enableHLSAdClean,
                autoSkipIntroSeconds: source.autoSkipIntroSeconds
            )
        }

        return VodPageResult(
            items: vodItems,
            page: decoded.page?.intValue ?? page,
            pageCount: max(1, decoded.pagecount?.intValue ?? 1),
            total: decoded.total?.intValue ?? vodItems.count,
            categories: categories
        )
    }

    /// 解析 MacCMS 的 vod_play_from 与 vod_play_url 字段，自动优先排序 .m3u8 线路
    nonisolated static func parseCMSPlayURL(playFrom: String, playURL: String) -> [VodPlaySource] {
        let trimmedURL = playURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return [] }

        let rawNames = playFrom.components(separatedBy: "$$$")
        let rawGroups = trimmedURL.components(separatedBy: "$$$")

        var sources: [VodPlaySource] = []

        for (index, group) in rawGroups.enumerated() {
            let sourceName: String
            if index < rawNames.count {
                let candidate = rawNames[index].trimmingCharacters(in: .whitespacesAndNewlines)
                sourceName = candidate.isEmpty ? "线路 \(index + 1)" : candidate
            } else {
                sourceName = "线路 \(index + 1)"
            }

            let rawEpisodes = group.components(separatedBy: "#")
            var episodes: [VodEpisode] = []

            for (epIdx, rawEp) in rawEpisodes.enumerated() {
                let cleaned = rawEp.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }

                if let dollarIndex = cleaned.firstIndex(of: "$") {
                    let epTitle = String(cleaned[..<dollarIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let epURL = String(cleaned[cleaned.index(after: dollarIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if isValidStreamURL(epURL) {
                        episodes.append(
                            VodEpisode(
                                id: "\(index)_\(epIdx)_\(epURL)",
                                title: epTitle.isEmpty ? "第\(epIdx + 1)集" : epTitle,
                                url: epURL
                            )
                        )
                    }
                } else if isValidStreamURL(cleaned) {
                    episodes.append(
                        VodEpisode(
                            id: "\(index)_\(epIdx)_\(cleaned)",
                            title: "正片",
                            url: cleaned
                        )
                    )
                }
            }

            if !episodes.isEmpty {
                sources.append(VodPlaySource(id: "\(index)_\(sourceName)", name: sourceName, episodes: episodes))
            }
        }

        // 将含 .m3u8 的直接可播线路排在前面，提升原生 AVPlayer 命中率
        return sources.sorted { lhs, rhs in
            if lhs.containsHLS != rhs.containsHLS {
                return lhs.containsHLS && !rhs.containsHLS
            }
            return false
        }
    }

    // MARK: - 源连通性测试

    func testConnectivity(for source: MediaSource) async -> SourceTestResult {
        let start = Date()
        do {
            switch source.type {
            case .m3u:
                guard let url = URL(string: source.url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    return SourceTestResult(success: false, statusCode: nil, latencyMs: 0, message: "URL 格式无效")
                }
                let (data, httpCode) = try await performGETWithStatus(url: url, headers: source.customHeaders)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                let text = decodeText(from: data)
                let channels = Self.parseLivePlaylist(content: text, source: source)
                if channels.isEmpty {
                    return SourceTestResult(success: false, statusCode: httpCode, latencyMs: ms, message: "连接成功但未解析到有效频道")
                }
                return SourceTestResult(success: true, statusCode: httpCode, latencyMs: ms, message: "可用 · 解析到 \(channels.count) 个频道")

            case .cms:
                let url = try buildCMSURL(base: source.url, queryItems: [
                    URLQueryItem(name: "ac", value: "detail"),
                    URLQueryItem(name: "pg", value: "1")
                ])
                let (data, httpCode) = try await performGETWithStatus(url: url, headers: source.customHeaders)
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                let decoded = try JSONDecoder().decode(MacCMSResponse.self, from: data)
                let count = decoded.list?.count ?? 0
                let total = decoded.total?.intValue ?? count
                return SourceTestResult(success: true, statusCode: httpCode, latencyMs: ms, message: "可用 · 首屏 \(count) 条 / 共 \(total) 部影片")
            }
        } catch {
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return SourceTestResult(success: false, statusCode: nil, latencyMs: ms, message: error.localizedDescription)
        }
    }

    // MARK: - 网络与解码工具

    private func buildCMSURL(base: String, queryItems: [URLQueryItem]) throws -> URL {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed) else {
            throw SourceError.invalidURL
        }
        var existing = components.queryItems ?? []
        for item in queryItems {
            existing.removeAll { $0.name == item.name }
            existing.append(item)
        }
        components.queryItems = existing
        guard let finalURL = components.url else {
            throw SourceError.invalidURL
        }
        return finalURL
    }

    private func performGET(url: URL, headers: [String: String]) async throws -> Data {
        let (data, _) = try await performGETWithStatus(url: url, headers: headers)
        return data
    }

    private func performGETWithStatus(url: URL, headers: [String: String]) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 18
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            return (data, 200)
        }
        guard (200...299).contains(http.statusCode) else {
            throw SourceError.httpStatus(http.statusCode)
        }
        return (data, http.statusCode)
    }

    private func decodeText(from data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let cfGBK = CFStringEncodings.GB_18030_2000
        let gbkEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfGBK.rawValue)))
        if let gbk = String(data: data, encoding: gbkEncoding) {
            return gbk
        }
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func normalizeURL(_ raw: String?) -> String? {
        guard var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if value.hasPrefix("//") {
            value = "https:" + value
        }
        return value
    }

    private nonisolated static func stripHTML(_ html: String) -> String {
        let replaced = html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return replaced
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 错误定义

enum SourceError: LocalizedError {
    case invalidURL
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "源地址格式不正确"
        case .httpStatus(let code):
            return "服务器返回 HTTP \(code)"
        }
    }
}

// MARK: - MacCMS JSON 容错解码模型

private struct MacCMSResponse: Decodable {
    let page: FlexibleValue?
    let pagecount: FlexibleValue?
    let total: FlexibleValue?
    let list: [MacCMSVodRaw]?
    let classes: [MacCMSClassRaw]?

    enum CodingKeys: String, CodingKey {
        case page
        case pagecount
        case total
        case list
        case classes = "class"
    }
}

private struct MacCMSClassRaw: Decodable {
    let typeId: FlexibleValue
    let typeName: String

    enum CodingKeys: String, CodingKey {
        case typeId = "type_id"
        case typeName = "type_name"
    }
}

private struct MacCMSVodRaw: Decodable {
    let vodId: FlexibleValue
    let vodName: String?
    let typeName: String?
    let vodPic: String?
    let vodRemarks: String?
    let vodTime: String?
    let vodYear: String?
    let vodArea: String?
    let vodBlurb: String?
    let vodContent: String?
    let vodPlayFrom: String?
    let vodPlayURL: String?

    enum CodingKeys: String, CodingKey {
        case vodId = "vod_id"
        case vodName = "vod_name"
        case typeName = "type_name"
        case vodPic = "vod_pic"
        case vodRemarks = "vod_remarks"
        case vodTime = "vod_time"
        case vodYear = "vod_year"
        case vodArea = "vod_area"
        case vodBlurb = "vod_blurb"
        case vodContent = "vod_content"
        case vodPlayFrom = "vod_play_from"
        case vodPlayURL = "vod_play_url"
    }
}

/// 兼容 MacCMS 接口中同一个字段有时返回数字有时返回字符串的常见情况
private struct FlexibleValue: Decodable {
    let stringValue: String
    let intValue: Int?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intVal = try? container.decode(Int.self) {
            self.stringValue = String(intVal)
            self.intValue = intVal
        } else if let strVal = try? container.decode(String.self) {
            self.stringValue = strVal
            self.intValue = Int(strVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self.stringValue = String(Int(doubleVal))
            self.intValue = Int(doubleVal)
        } else {
            self.stringValue = ""
            self.intValue = nil
        }
    }
}
