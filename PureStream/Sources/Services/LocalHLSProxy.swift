import Foundation
import Network
import Combine

/// 单次播放会话的切片清洗统计
struct HLSProxyCleanStats: Equatable {
    var cleanedSeconds: Double = 0
    var cleanedSegments: Int = 0
    var cleanedBlocks: Int = 0
}

/// 仅监听 127.0.0.1 的轻量级本地 HLS 代理服务：
/// 1. 携带自定义 Referer / User-Agent 拉取原始 .m3u8 索引文本
/// 2. 递归代理所有 Master Playlist 及二级/多级子 .m3u8，确保最终媒体分片列表一定经过清洗
/// 3. 将所有媒体分片（.ts/.m4s）及 #EXT-X-KEY / #EXT-X-MAP 的相对路径重写为完整绝对 URL（分片直连不卡顿）
/// 4. 强化切片清洗：覆盖片头、片中、片尾 <= 35 秒插播段，以及域名/目录前缀与正片主体不一致的异常插播段
final class LocalHLSProxy: ObservableObject {
    static let shared = LocalHLSProxy()

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var listeningPort: UInt16 = 0
    @Published private(set) var totalCleanedBlocks: Int = 0
    @Published private(set) var totalCleanedSeconds: Double = 0
    @Published private(set) var sessionStats: [String: HLSProxyCleanStats] = [:]

    private struct ProxyRoute {
        let targetURL: URL
        let headers: [String: String]
        let cleanAds: Bool
        let sessionId: String
        let createdAt: Date
    }

    private let queue = DispatchQueue(label: "com.purestream.localhlsproxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var currentPort: UInt16 = 0
    private var routes: [String: ProxyRoute] = [:]
    private var processedPlaylistsBySession: [String: Set<String>] = [:]
    private let maxStoredRoutes = 300
    private let urlSession: URLSession

    private init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.urlSession = URLSession(configuration: config)
        start()
    }

    // MARK: - 生命周期控制

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            if let existing = self.listener {
                switch existing.state {
                case .ready, .setup:
                    return
                default:
                    break
                }
            }
            self.startListenerLocked()
        }
    }

    func ensureStarted() {
        start()
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.lock.lock()
            self.currentPort = 0
            self.lock.unlock()
            DispatchQueue.main.async {
                self.isRunning = false
                self.listeningPort = 0
            }
        }
    }

    private func startListenerLocked() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)

            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let boundPort = newListener.port?.rawValue ?? 0
                    self.lock.lock()
                    self.currentPort = boundPort
                    self.lock.unlock()
                    DispatchQueue.main.async {
                        self.isRunning = boundPort > 0
                        self.listeningPort = boundPort
                    }
                case .failed, .cancelled:
                    self.lock.lock()
                    self.currentPort = 0
                    self.lock.unlock()
                    DispatchQueue.main.async {
                        self.isRunning = false
                        self.listeningPort = 0
                    }
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }

            self.listener = newListener
            newListener.start(queue: queue)
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.listeningPort = 0
            }
        }
    }

    // MARK: - 生成代理播放 URL 与统计查询

    func resetSessionStats(sessionId: String) {
        lock.lock()
        processedPlaylistsBySession.removeValue(forKey: sessionId)
        lock.unlock()
        DispatchQueue.main.async {
            self.sessionStats[sessionId] = HLSProxyCleanStats()
        }
    }

    func stats(for sessionId: String) -> HLSProxyCleanStats {
        sessionStats[sessionId] ?? HLSProxyCleanStats()
    }

    func proxiedURL(
        for originalURL: URL,
        headers: [String: String],
        cleanAds: Bool,
        sessionId: String = UUID().uuidString
    ) -> URL {
        lock.lock()
        let port = currentPort
        lock.unlock()

        guard port > 0 else {
            ensureStarted()
            return originalURL
        }

        let token = registerRoute(
            targetURL: originalURL,
            headers: headers,
            cleanAds: cleanAds,
            sessionId: sessionId
        )
        return URL(string: "http://127.0.0.1:\(port)/proxy/\(token).m3u8") ?? originalURL
    }

    private func registerRoute(
        targetURL: URL,
        headers: [String: String],
        cleanAds: Bool,
        sessionId: String
    ) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let route = ProxyRoute(
            targetURL: targetURL,
            headers: headers,
            cleanAds: cleanAds,
            sessionId: sessionId,
            createdAt: Date()
        )

        lock.lock()
        routes[token] = route
        if routes.count > maxStoredRoutes {
            let sortedKeys = routes.sorted { $0.value.createdAt < $1.value.createdAt }.map(\.key)
            let removeCount = routes.count - maxStoredRoutes
            for key in sortedKeys.prefix(removeCount) {
                routes.removeValue(forKey: key)
            }
        }
        lock.unlock()

        return token
    }

    private func lookupRoute(token: String) -> ProxyRoute? {
        lock.lock()
        defer { lock.unlock() }
        return routes[token]
    }

    private func activePort() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return currentPort
    }

    // MARK: - HTTP 连接处理

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveHTTPRequest(on: connection, buffer: Data())
    }

    private func receiveHTTPRequest(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            if error != nil {
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let chunk = data {
                accumulated.append(chunk)
            }

            let headerSeparator = Data("\r\n\r\n".utf8)
            if accumulated.range(of: headerSeparator) != nil || isComplete || accumulated.count > 32768 {
                self.processHTTPRequest(data: accumulated, connection: connection)
            } else {
                self.receiveHTTPRequest(on: connection, buffer: accumulated)
            }
        }
    }

    private func processHTTPRequest(data: Data, connection: NWConnection) {
        guard let rawRequest = String(data: data, encoding: .utf8),
              let firstLine = rawRequest.components(separatedBy: "\r\n").first else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8), headOnly: false, on: connection)
            return
        }

        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data("Invalid Request Line".utf8), headOnly: false, on: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let headOnly = (method == "HEAD")

        guard method == "GET" || method == "HEAD" else {
            sendResponse(status: "405 Method Not Allowed", contentType: "text/plain", body: Data("Method Not Allowed".utf8), headOnly: false, on: connection)
            return
        }

        guard let route = resolveRoute(from: rawPath) else {
            sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Route Not Found".utf8), headOnly: headOnly, on: connection)
            return
        }

        fetchAndRewritePlaylist(route: route, headOnly: headOnly, connection: connection)
    }

    /// 同时兼容 `/proxy/<token>.m3u8` 与 `/proxy?url=<encodedURL>` 两种本地代理路径
    private func resolveRoute(from rawPath: String) -> ProxyRoute? {
        if let components = URLComponents(string: "http://127.0.0.1\(rawPath)") {
            if components.path == "/proxy",
               let urlStr = components.queryItems?.first(where: { $0.name == "url" })?.value,
               let target = URL(string: urlStr) {
                let clean = (components.queryItems?.first(where: { $0.name == "clean" })?.value ?? "1") != "0"
                let sid = components.queryItems?.first(where: { $0.name == "sid" })?.value ?? "default"
                return ProxyRoute(targetURL: target, headers: [:], cleanAds: clean, sessionId: sid, createdAt: Date())
            }
        }

        let pathOnly = rawPath.components(separatedBy: "?").first ?? rawPath
        guard pathOnly.hasPrefix("/proxy/") else { return nil }
        var tail = String(pathOnly.dropFirst("/proxy/".count))
        if tail.hasSuffix(".m3u8") {
            tail = String(tail.dropLast(".m3u8".count))
        }
        guard !tail.isEmpty else { return nil }
        return lookupRoute(token: tail)
    }

    private func fetchAndRewritePlaylist(route: ProxyRoute, headOnly: Bool, connection: NWConnection) {
        var request = URLRequest(url: route.targetURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        for (key, value) in route.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let task = urlSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else {
                connection.cancel()
                return
            }

            if let error {
                let message = "Upstream Error: \(error.localizedDescription)"
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: headOnly, on: connection)
                return
            }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let message = "Upstream HTTP \(http.statusCode)"
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: headOnly, on: connection)
                return
            }

            guard let data, let playlistText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain", body: Data("Empty Playlist".utf8), headOnly: headOnly, on: connection)
                return
            }

            // 跟随 301/302 重定向后使用最终 URL 作为相对路径解析基准
            let baseURL = response?.url ?? route.targetURL
            let result = self.rewritePlaylist(
                content: playlistText,
                baseURL: baseURL,
                route: route
            )

            if result.removedBlocks > 0 || result.removedSeconds > 0 {
                self.recordCleanStats(
                    sessionId: route.sessionId,
                    playlistKey: baseURL.absoluteString,
                    removedBlocks: result.removedBlocks,
                    removedSegments: result.removedSegments,
                    removedSeconds: result.removedSeconds
                )
            }

            let bodyData = Data(result.playlist.utf8)
            self.sendResponse(
                status: "200 OK",
                contentType: "application/vnd.apple.mpegurl; charset=utf-8",
                body: bodyData,
                headOnly: headOnly,
                on: connection
            )
        }
        task.resume()
    }

    private func recordCleanStats(
        sessionId: String,
        playlistKey: String,
        removedBlocks: Int,
        removedSegments: Int,
        removedSeconds: Double
    ) {
        lock.lock()
        var seen = processedPlaylistsBySession[sessionId] ?? Set<String>()
        let isFirstCount = !seen.contains(playlistKey)
        seen.insert(playlistKey)
        processedPlaylistsBySession[sessionId] = seen
        lock.unlock()

        // 防止 AVPlayer 重复拉取同一份静态点播 m3u8 导致统计秒数翻倍
        guard isFirstCount else { return }

        DispatchQueue.main.async {
            self.totalCleanedBlocks += removedBlocks
            self.totalCleanedSeconds += removedSeconds
            var current = self.sessionStats[sessionId] ?? HLSProxyCleanStats()
            current.cleanedBlocks += removedBlocks
            current.cleanedSegments += removedSegments
            current.cleanedSeconds += removedSeconds
            self.sessionStats[sessionId] = current
        }
    }

    private func sendResponse(status: String, contentType: String, body: Data, headOnly: Bool, on connection: NWConnection) {
        var headerString = "HTTP/1.1 \(status)\r\n"
        headerString += "Content-Type: \(contentType)\r\n"
        headerString += "Content-Length: \(body.count)\r\n"
        headerString += "Cache-Control: no-cache, no-store\r\n"
        headerString += "Access-Control-Allow-Origin: *\r\n"
        headerString += "Connection: close\r\n\r\n"

        var payload = Data(headerString.utf8)
        if !headOnly {
            payload.append(body)
        }

        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - M3U8 递归重写与深度切片清洗引擎

    private struct RewriteResult {
        let playlist: String
        let removedBlocks: Int
        let removedSegments: Int
        let removedSeconds: Double
    }

    private func rewritePlaylist(
        content: String,
        baseURL: URL,
        route: ProxyRoute
    ) -> RewriteResult {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        // 1. Master Playlist 或包含二级/多级子 .m3u8 的嵌套索引：递归指向本机代理
        if isMasterOrNestedPlaylist(lines: lines, normalized: normalized) {
            let rewritten = rewriteNestedPlaylist(lines: lines, baseURL: baseURL, route: route)
            return RewriteResult(playlist: rewritten, removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        // 2. Media Playlist：将分片及 #EXT-X-KEY / #EXT-X-MAP 重写为绝对 URL；若其中夹带子 .m3u8 行也递归代理
        let rewrittenLines = rewriteMediaLines(lines: lines, baseURL: baseURL, route: route)

        guard route.cleanAds else {
            return RewriteResult(playlist: rewrittenLines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        // 3. 执行强化切片清洗（覆盖片头、片中、片尾短插播及域名/目录前缀异常段）
        return cleanAdBlocks(lines: rewrittenLines)
    }

    private func isMasterOrNestedPlaylist(lines: [String], normalized: String) -> Bool {
        if normalized.contains("#EXT-X-STREAM-INF") {
            return true
        }
        // 某些资源站的二级跳转 m3u8 不含 #EXTINF，只含指向子 .m3u8 的行
        let hasExtInf = normalized.contains("#EXTINF")
        if !hasExtInf {
            for raw in lines {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty && !line.hasPrefix("#") && isPlaylistReference(line) {
                    return true
                }
            }
        }
        return false
    }

    private func isPlaylistReference(_ uriString: String) -> Bool {
        let clean = uriString.components(separatedBy: "?").first?.lowercased() ?? uriString.lowercased()
        return clean.hasSuffix(".m3u8") || clean.hasSuffix(".m3u") || uriString.lowercased().contains(".m3u8")
    }

    private func makeLocalChildProxyURL(for targetURL: URL, parentRoute: ProxyRoute) -> String {
        let port = activePort()
        guard port > 0 else { return targetURL.absoluteString }
        let childToken = registerRoute(
            targetURL: targetURL,
            headers: parentRoute.headers,
            cleanAds: parentRoute.cleanAds,
            sessionId: parentRoute.sessionId
        )
        return "http://127.0.0.1:\(port)/proxy/\(childToken).m3u8"
    }

    private func rewriteNestedPlaylist(lines: [String], baseURL: URL, route: ProxyRoute) -> String {
        var output: [String] = []
        var expectVariantURI = false

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("#EXT-X-STREAM-INF") {
                expectVariantURI = true
                output.append(trimmed)
                continue
            }

            if trimmed.hasPrefix("#EXT-X-MEDIA") || trimmed.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") {
                let rewrittenTag = rewriteQuotedURI(in: trimmed, baseURL: baseURL) { absoluteURL in
                    makeLocalChildProxyURL(for: absoluteURL, parentRoute: route)
                }
                output.append(rewrittenTag)
                continue
            }

            if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
                let rewrittenTag = rewriteQuotedURI(in: trimmed, baseURL: baseURL) { $0.absoluteString }
                output.append(rewrittenTag)
                continue
            }

            if !trimmed.hasPrefix("#") {
                if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
                    if expectVariantURI || isPlaylistReference(trimmed) || isPlaylistReference(resolved.absoluteString) {
                        output.append(makeLocalChildProxyURL(for: resolved, parentRoute: route))
                    } else {
                        output.append(resolved.absoluteString)
                    }
                } else {
                    output.append(trimmed)
                }
                expectVariantURI = false
                continue
            }

            output.append(trimmed)
        }

        return output.joined(separator: "\n") + "\n"
    }

    /// 将 Media Playlist 中所有分片 URI 及 #EXT-X-KEY / #EXT-X-MAP 的相对路径重写为绝对 URL；若混入子 .m3u8 则递归代理
    private func rewriteMediaLines(lines: [String], baseURL: URL, route: ProxyRoute) -> [String] {
        var output: [String] = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
                let rewrittenTag = rewriteQuotedURI(in: trimmed, baseURL: baseURL) { $0.absoluteString }
                output.append(rewrittenTag)
            } else if trimmed.hasPrefix("#") {
                output.append(trimmed)
            } else if let absoluteURL = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
                if isPlaylistReference(trimmed) || isPlaylistReference(absoluteURL.absoluteString) {
                    output.append(makeLocalChildProxyURL(for: absoluteURL, parentRoute: route))
                } else {
                    output.append(absoluteURL.absoluteString)
                }
            } else {
                output.append(trimmed)
            }
        }
        return output
    }

    /// 强化切片清洗引擎：
    /// 按 #EXT-X-DISCONTINUITY 分段；当至少有 2 个有效段落且存在明显更长的正片主体段落时：
    /// 1) 剔除片头总时长 <= 35s 的插播段
    /// 2) 剔除片中/片尾总时长 <= 35s 的插播段，或域名/目录前缀与正片主体不一致的异常插播段
    /// 3) 保护 AES-128 #EXT-X-KEY 不因片头段被删而丢失，并清理残留多余的 #EXT-X-DISCONTINUITY
    private func cleanAdBlocks(lines: [String]) -> RewriteResult {
        struct SegmentBlock {
            var lines: [String] = []
            var totalDuration: Double = 0
            var segmentCount: Int = 0
            var segmentURLs: [URL] = []
            var hasKeyTag: Bool = false
            var lastKeyLine: String? = nil

            var dominantDirectoryPrefix: String? {
                var counts: [String: Int] = [:]
                for url in segmentURLs {
                    let prefix = LocalHLSProxy.directoryPrefix(of: url)
                    counts[prefix, default: 0] += 1
                }
                return counts.max(by: { $0.value < $1.value })?.key
            }

            var dominantHost: String? {
                var counts: [String: Int] = [:]
                for url in segmentURLs {
                    if let host = url.host?.lowercased(), !host.isEmpty {
                        counts[host, default: 0] += 1
                    }
                }
                return counts.max(by: { $0.value < $1.value })?.key
            }
        }

        var headerLines: [String] = []
        var footerLines: [String] = []
        var blocks: [SegmentBlock] = []
        var currentBlock = SegmentBlock()
        var inBody = false

        for line in lines {
            if line.hasPrefix("#EXT-X-ENDLIST") {
                footerLines.append(line)
                continue
            }

            if line.hasPrefix("#EXT-X-DISCONTINUITY") && !line.hasPrefix("#EXT-X-DISCONTINUITY-SEQUENCE") {
                if inBody {
                    if !currentBlock.lines.isEmpty {
                        blocks.append(currentBlock)
                        currentBlock = SegmentBlock()
                    }
                } else {
                    inBody = true
                }
                continue
            }

            if !inBody {
                if line.hasPrefix("#EXTINF")
                    || line.hasPrefix("#EXT-X-KEY")
                    || line.hasPrefix("#EXT-X-MAP")
                    || !line.hasPrefix("#") {
                    inBody = true
                } else {
                    headerLines.append(line)
                    continue
                }
            }

            currentBlock.lines.append(line)
            if line.hasPrefix("#EXT-X-KEY") {
                currentBlock.hasKeyTag = true
                currentBlock.lastKeyLine = line
            } else if line.hasPrefix("#EXTINF:") {
                let duration = parseExtInfDuration(line)
                currentBlock.totalDuration += duration
                currentBlock.segmentCount += 1
            } else if !line.hasPrefix("#"), let url = URL(string: line) {
                currentBlock.segmentURLs.append(url)
            }
        }

        if inBody && !currentBlock.lines.isEmpty {
            blocks.append(currentBlock)
        }

        let validBlocks = blocks.filter { $0.segmentCount > 0 }
        // 至少有 2 个有效分片段落才执行清洗，避免误伤无断点流
        guard validBlocks.count >= 2 else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        // 找到最长正片主体段落
        guard let mainEntry = blocks.enumerated().max(by: { $0.element.totalDuration < $1.element.totalDuration }) else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }
        let mainIndex = mainEntry.offset
        let mainBlock = mainEntry.element

        // 存在明显更长的正片主体段落（>= 45 秒且明显长于短插播阈值，防止误伤直播流滑动窗口或短视频）
        guard mainBlock.totalDuration >= 45.0 else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        let mainDirPrefix = mainBlock.dominantDirectoryPrefix
        let mainHost = mainBlock.dominantHost

        var keptBlocks: [SegmentBlock] = []
        var removedBlocksCount = 0
        var removedSegmentsCount = 0
        var removedSecondsTotal: Double = 0
        var inheritedKeyLine: String? = nil

        for (index, block) in blocks.enumerated() {
            if let keyLine = block.lastKeyLine {
                if !keyLine.uppercased().contains("METHOD=NONE") {
                    inheritedKeyLine = keyLine
                } else {
                    inheritedKeyLine = nil
                }
            }

            // 正片最长主体段落绝不删除
            if index == mainIndex {
                var preserved = block
                if !preserved.hasKeyTag, let key = inheritedKeyLine, keptBlocks.isEmpty {
                    preserved.lines.insert(key, at: 0)
                    preserved.hasKeyTag = true
                }
                keptBlocks.append(preserved)
                continue
            }

            guard block.segmentCount > 0 else { continue }

            let isIntroAd = (index == 0) && (block.totalDuration <= 35.0)
            let isMidOrOutroShortAd = (index > 0) && (block.totalDuration <= 35.0)

            var isForeignPrefixAd = false
            if index > 0 && block.totalDuration < mainBlock.totalDuration * 0.6 {
                if let mainHost, let blockHost = block.dominantHost, blockHost != mainHost {
                    isForeignPrefixAd = true
                } else if let mainDirPrefix, let blockDirPrefix = block.dominantDirectoryPrefix, blockDirPrefix != mainDirPrefix {
                    isForeignPrefixAd = true
                }
            }

            if isIntroAd || isMidOrOutroShortAd || isForeignPrefixAd {
                removedBlocksCount += 1
                removedSegmentsCount += block.segmentCount
                removedSecondsTotal += block.totalDuration
            } else {
                var preserved = block
                if !preserved.hasKeyTag, let key = inheritedKeyLine, keptBlocks.isEmpty {
                    preserved.lines.insert(key, at: 0)
                    preserved.hasKeyTag = true
                }
                keptBlocks.append(preserved)
            }
        }

        guard removedBlocksCount > 0, !keptBlocks.isEmpty else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        // 重建干净的 M3U8：彻底清理多余的 #EXT-X-DISCONTINUITY
        var rebuilt: [String] = headerLines
        for (idx, block) in keptBlocks.enumerated() {
            if idx > 0 {
                rebuilt.append("#EXT-X-DISCONTINUITY")
            }
            rebuilt.append(contentsOf: block.lines)
        }
        rebuilt.append(contentsOf: footerLines)

        return RewriteResult(
            playlist: rebuilt.joined(separator: "\n") + "\n",
            removedBlocks: removedBlocksCount,
            removedSegments: removedSegmentsCount,
            removedSeconds: removedSecondsTotal
        )
    }

    fileprivate static func directoryPrefix(of url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        let dirPath = url.deletingLastPathComponent().path
        return "\(host)\(dirPath)"
    }

    private func parseExtInfDuration(_ line: String) -> Double {
        let body = line.dropFirst("#EXTINF:".count)
        let numberPart = body.split(separator: ",").first.map(String.init) ?? ""
        return Double(numberPart.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    private func rewriteQuotedURI(in line: String, baseURL: URL, transform: (URL) -> String) -> String {
        let pattern = #"URI="([^"]+)""#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else {
            return line
        }
        let range = NSRange(line.startIndex..<line.endIndex, in: line)
        guard let match = regex.firstMatch(in: line, options: [], range: range),
              match.numberOfRanges > 1,
              let uriRange = Range(match.range(at: 1), in: line) else {
            return line
        }
        let rawURI = String(line[uriRange])
        guard let absoluteURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL else {
            return line
        }
        let replacedURI = transform(absoluteURL)
        return line.replacingCharacters(in: uriRange, with: replacedURI)
    }
}
