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
/// 1. 自动注入标准浏览器 User-Agent / Accept 并合并自定义 Referer，拉取 .m3u8（内置超时重试）
/// 2. 递归代理所有 Master Playlist 及二级/多级子 .m3u8，确保最终媒体分片列表一定经过清洗
/// 3. 对点播（VOD）媒体分片（.ts / .m4s / .key）支持本地代理短超时自动重试（最多 3 次退避重试并强制重建连接），根治 4G 播十几分钟卡缓冲
/// 4. 强化切片清洗：覆盖片头、片中、片尾 <= 35 秒插播段及异常前缀插播段，删广告后严格保留 #EXT-X-DISCONTINUITY 并保护正片 #EXT-X-KEY / #EXT-X-MAP
final class LocalHLSProxy: ObservableObject {
    static let shared = LocalHLSProxy()

    static let defaultBrowserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var listeningPort: UInt16 = 0
    @Published private(set) var portChangeRevision: Int = 0
    @Published private(set) var totalCleanedBlocks: Int = 0
    @Published private(set) var totalCleanedSeconds: Double = 0
    @Published private(set) var sessionStats: [String: HLSProxyCleanStats] = [:]

    private struct ProxyRoute {
        let token: String
        let targetURL: URL
        let headers: [String: String]
        let cleanAds: Bool
        let proxySegments: Bool
        let sessionId: String
        var lastAccessedAt: Date
    }

    /// 跟踪单次 HTTP 请求的上游任务与取消状态，防止切集/快进时残留重试浪费流量
    private final class ActiveProxyCall {
        private let lock = NSLock()
        private var cancelled = false
        private var task: URLSessionDataTask?

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func setTask(_ newTask: URLSessionDataTask?) {
            lock.lock()
            let alreadyCancelled = cancelled
            task = newTask
            lock.unlock()
            if alreadyCancelled {
                newTask?.cancel()
            }
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let current = task
            task = nil
            lock.unlock()
            current?.cancel()
        }
    }

    private let queue = DispatchQueue(label: "com.purestream.localhlsproxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var currentPort: UInt16 = 0
    private var preferredPort: UInt16 = 0
    private var routes: [String: ProxyRoute] = [:]
    private var processedPlaylistsBySession: [String: Set<String>] = [:]
    private let maxStoredRoutes = 600
    private let playlistSession: URLSession
    private let segmentSession: URLSession

    private init() {
        let playlistConfig = URLSessionConfiguration.ephemeral
        playlistConfig.timeoutIntervalForRequest = 8
        playlistConfig.timeoutIntervalForResource = 16
        playlistConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.playlistSession = URLSession(configuration: playlistConfig)

        let segmentConfig = URLSessionConfiguration.ephemeral
        segmentConfig.timeoutIntervalForRequest = 7
        segmentConfig.timeoutIntervalForResource = 15
        segmentConfig.httpMaximumConnectionsPerHost = 6
        segmentConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.segmentSession = URLSession(configuration: segmentConfig)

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

    private func startListenerLocked(allowPreferredPort: Bool = true) {
        self.listener?.cancel()
        self.listener = nil

        lock.lock()
        let tryPort = allowPreferredPort ? preferredPort : 0
        lock.unlock()

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let desiredPort: NWEndpoint.Port = (tryPort > 0) ? (NWEndpoint.Port(rawValue: tryPort) ?? .any) : .any
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: desiredPort)

            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let boundPort = newListener.port?.rawValue ?? 0
                    self.lock.lock()
                    let previousPreferred = self.preferredPort
                    self.currentPort = boundPort
                    if boundPort > 0 {
                        self.preferredPort = boundPort
                    }
                    let didPortChange = (previousPreferred > 0 && boundPort > 0 && previousPreferred != boundPort)
                    self.lock.unlock()
                    DispatchQueue.main.async {
                        self.isRunning = boundPort > 0
                        self.listeningPort = boundPort
                        if didPortChange {
                            self.portChangeRevision += 1
                        }
                    }
                case .failed:
                    self.lock.lock()
                    self.currentPort = 0
                    self.lock.unlock()
                    DispatchQueue.main.async {
                        self.isRunning = false
                        self.listeningPort = 0
                    }
                    // 若复用旧端口失败，立即回退到系统随机端口，防止后台唤醒后代理彻底失联
                    if allowPreferredPort && tryPort > 0 {
                        self.queue.async { [weak self] in
                            self?.startListenerLocked(allowPreferredPort: false)
                        }
                    }
                case .cancelled:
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
            if allowPreferredPort && tryPort > 0 {
                startListenerLocked(allowPreferredPort: false)
                return
            }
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
        proxySegments: Bool = true,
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
            proxySegments: proxySegments,
            sessionId: sessionId
        )
        return URL(string: "http://127.0.0.1:\(port)/proxy/\(token).m3u8") ?? originalURL
    }

    private func registerRoute(
        targetURL: URL,
        headers: [String: String],
        cleanAds: Bool,
        proxySegments: Bool,
        sessionId: String
    ) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let route = ProxyRoute(
            token: token,
            targetURL: targetURL,
            headers: headers,
            cleanAds: cleanAds,
            proxySegments: proxySegments,
            sessionId: sessionId,
            lastAccessedAt: Date()
        )

        lock.lock()
        routes[token] = route
        if routes.count > maxStoredRoutes {
            let sortedKeys = routes.sorted { $0.value.lastAccessedAt < $1.value.lastAccessedAt }.map(\.key)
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
        guard var route = routes[token] else { return nil }
        route.lastAccessedAt = Date()
        routes[token] = route
        return route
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
        guard let rawRequest = String(data: data, encoding: .utf8) else {
            sendResponse(status: "400 Bad Request", contentType: "text/plain", body: Data("Bad Request".utf8), headOnly: false, on: connection)
            return
        }

        let requestLines = rawRequest.components(separatedBy: "\r\n")
        guard let firstLine = requestLines.first else {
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

        // 解析客户端请求头中的 Range（兼容 fMP4 / Byte-Range 分片）
        var rangeHeader: String? = nil
        for line in requestLines.dropFirst() {
            if line.isEmpty { break }
            if let colonIdx = line.firstIndex(of: ":") {
                let name = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "range" {
                    rangeHeader = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        // 1. 媒体分片（.ts / .m4s / .key）代理重试路由：/seg?rt=<routeToken>&u=<base64url>
        if let (route, segmentURL) = resolveSegmentRequest(from: rawPath) {
            fetchAndForwardSegment(
                route: route,
                segmentURL: segmentURL,
                rangeHeader: rangeHeader,
                headOnly: headOnly,
                connection: connection
            )
            return
        }

        // 2. M3U8 列表代理与切片清洗路由：/proxy/<token>.m3u8
        guard let route = resolveRoute(from: rawPath) else {
            sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Route Not Found".utf8), headOnly: headOnly, on: connection)
            return
        }

        fetchAndRewritePlaylist(route: route, headOnly: headOnly, connection: connection)
    }

    private func resolveSegmentRequest(from rawPath: String) -> (ProxyRoute, URL)? {
        guard let components = URLComponents(string: "http://127.0.0.1\(rawPath)"),
              components.path == "/seg",
              let items = components.queryItems,
              let routeToken = items.first(where: { $0.name == "rt" })?.value,
              let encodedURL = items.first(where: { $0.name == "u" })?.value,
              let route = lookupRoute(token: routeToken),
              let urlString = LocalHLSProxy.decodeBase64URL(encodedURL),
              let segmentURL = URL(string: urlString),
              let scheme = segmentURL.scheme?.lowercased(),
              (scheme == "http" || scheme == "https") else {
            return nil
        }
        return (route, segmentURL)
    }

    /// 同时兼容 `/proxy/<token>.m3u8` 与 `/proxy?url=<encodedURL>` 两种本地代理路径
    private func resolveRoute(from rawPath: String) -> ProxyRoute? {
        if let components = URLComponents(string: "http://127.0.0.1\(rawPath)") {
            if components.path == "/proxy",
               let urlStr = components.queryItems?.first(where: { $0.name == "url" })?.value,
               let target = URL(string: urlStr) {
                let clean = (components.queryItems?.first(where: { $0.name == "clean" })?.value ?? "1") != "0"
                let sid = components.queryItems?.first(where: { $0.name == "sid" })?.value ?? "default"
                return ProxyRoute(
                    token: "adhoc",
                    targetURL: target,
                    headers: [:],
                    cleanAds: clean,
                    proxySegments: false,
                    sessionId: sid,
                    lastAccessedAt: Date()
                )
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

    private func buildUpstreamRequest(
        url: URL,
        routeHeaders: [String: String],
        timeout: TimeInterval,
        rangeHeader: String? = nil,
        forceNewConnection: Bool = false
    ) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData

        var hasUA = false
        var hasAccept = false
        for (key, value) in routeHeaders {
            request.setValue(value, forHTTPHeaderField: key)
            let low = key.lowercased()
            if low == "user-agent" { hasUA = true }
            if low == "accept" { hasAccept = true }
        }
        if !hasUA {
            request.setValue(LocalHLSProxy.defaultBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if !hasAccept {
            request.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        if let rangeHeader, !rangeHeader.isEmpty {
            request.setValue(rangeHeader, forHTTPHeaderField: "Range")
        }
        if forceNewConnection {
            request.setValue("close", forHTTPHeaderField: "Connection")
        }
        return request
    }

    private func shouldRetryUpstream(response: URLResponse?, error: Error?) -> Bool {
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return false
            }
            return true
        }
        if error != nil {
            return true
        }
        if let http = response as? HTTPURLResponse {
            return http.statusCode == 429 || http.statusCode == 408 || (500...599).contains(http.statusCode)
        }
        return false
    }

    // MARK: - M3U8 拉取与自动重试

    private func fetchAndRewritePlaylist(route: ProxyRoute, headOnly: Bool, connection: NWConnection) {
        let activeCall = ActiveProxyCall()
        connection.stateUpdateHandler = { state in
            if case .cancelled = state {
                activeCall.cancel()
            } else if case .failed = state {
                activeCall.cancel()
            }
        }

        performPlaylistFetch(route: route, headOnly: headOnly, attempt: 0, activeCall: activeCall, connection: connection)
    }

    private func performPlaylistFetch(
        route: ProxyRoute,
        headOnly: Bool,
        attempt: Int,
        activeCall: ActiveProxyCall,
        connection: NWConnection
    ) {
        guard !activeCall.isCancelled else { return }

        let maxRetries = 2
        let request = buildUpstreamRequest(
            url: route.targetURL,
            routeHeaders: route.headers,
            timeout: 8,
            forceNewConnection: attempt > 0
        )

        let task = playlistSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else {
                connection.cancel()
                return
            }
            guard !activeCall.isCancelled else { return }

            if attempt < maxRetries && self.shouldRetryUpstream(response: response, error: error) {
                let delay = attempt == 0 ? 0.3 : 0.7
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.performPlaylistFetch(
                        route: route,
                        headOnly: headOnly,
                        attempt: attempt + 1,
                        activeCall: activeCall,
                        connection: connection
                    )
                }
                return
            }

            if let error {
                let message = "Upstream Error: \(error.localizedDescription)"
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: headOnly, on: connection)
                return
            }

            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                let statusStr = http.statusCode == 403 ? "403 Forbidden" : (http.statusCode == 404 ? "404 Not Found" : "502 Bad Gateway")
                let message = "Upstream HTTP \(http.statusCode)"
                self.sendResponse(status: statusStr, contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: headOnly, on: connection)
                return
            }

            guard let data, let playlistText = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain", body: Data("Empty Playlist".utf8), headOnly: headOnly, on: connection)
                return
            }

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
        activeCall.setTask(task)
        task.resume()
    }

    // MARK: - 媒体分片（.ts / .m4s / .key）代理与超时自动重试（防 4G 播十几分钟卡缓冲）

    private func fetchAndForwardSegment(
        route: ProxyRoute,
        segmentURL: URL,
        rangeHeader: String?,
        headOnly: Bool,
        connection: NWConnection
    ) {
        let activeCall = ActiveProxyCall()
        connection.stateUpdateHandler = { state in
            if case .cancelled = state {
                activeCall.cancel()
            } else if case .failed = state {
                activeCall.cancel()
            }
        }

        performSegmentFetch(
            route: route,
            segmentURL: segmentURL,
            rangeHeader: rangeHeader,
            headOnly: headOnly,
            attempt: 0,
            activeCall: activeCall,
            connection: connection
        )
    }

    private func performSegmentFetch(
        route: ProxyRoute,
        segmentURL: URL,
        rangeHeader: String?,
        headOnly: Bool,
        attempt: Int,
        activeCall: ActiveProxyCall,
        connection: NWConnection
    ) {
        guard !activeCall.isCancelled else { return }

        let maxRetries = 3
        let retryDelays: [TimeInterval] = [0.25, 0.6, 1.2]
        let request = buildUpstreamRequest(
            url: segmentURL,
            routeHeaders: route.headers,
            timeout: 7,
            rangeHeader: rangeHeader,
            forceNewConnection: attempt > 0
        )

        let task = segmentSession.dataTask(with: request) { [weak self] data, response, error in
            guard let self else {
                connection.cancel()
                return
            }
            guard !activeCall.isCancelled else { return }

            let isEmptySuccess = (error == nil) && ((data?.isEmpty ?? true) && !headOnly)
            if attempt < maxRetries && (self.shouldRetryUpstream(response: response, error: error) || isEmptySuccess) {
                let delay = retryDelays[min(attempt, retryDelays.count - 1)]
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.performSegmentFetch(
                        route: route,
                        segmentURL: segmentURL,
                        rangeHeader: rangeHeader,
                        headOnly: headOnly,
                        attempt: attempt + 1,
                        activeCall: activeCall,
                        connection: connection
                    )
                }
                return
            }

            if let error {
                let message = "Segment Upstream Error: \(error.localizedDescription)"
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain; charset=utf-8", body: Data(message.utf8), headOnly: headOnly, on: connection)
                return
            }

            guard let http = response as? HTTPURLResponse else {
                self.sendResponse(status: "502 Bad Gateway", contentType: "text/plain", body: Data("Invalid Segment Response".utf8), headOnly: headOnly, on: connection)
                return
            }

            if !(200...299).contains(http.statusCode) {
                let statusText: String
                switch http.statusCode {
                case 403: statusText = "403 Forbidden"
                case 404: statusText = "404 Not Found"
                default: statusText = "\(http.statusCode) Upstream Error"
                }
                self.sendResponse(status: statusText, contentType: "text/plain", body: Data("HTTP \(http.statusCode)".utf8), headOnly: headOnly, on: connection)
                return
            }

            let bodyData = data ?? Data()
            let contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "video/mp2t"
            let statusLine = http.statusCode == 206 ? "206 Partial Content" : "200 OK"
            var extraHeaders: [(String, String)] = [("Accept-Ranges", "bytes")]
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
                extraHeaders.append(("Content-Range", contentRange))
            }

            self.sendResponse(
                status: statusLine,
                contentType: contentType,
                body: bodyData,
                extraHeaders: extraHeaders,
                headOnly: headOnly,
                on: connection
            )
        }
        activeCall.setTask(task)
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

    private func sendResponse(
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [(String, String)] = [],
        headOnly: Bool,
        on connection: NWConnection
    ) {
        var headerString = "HTTP/1.1 \(status)\r\n"
        headerString += "Content-Type: \(contentType)\r\n"
        headerString += "Content-Length: \(body.count)\r\n"
        headerString += "Cache-Control: no-cache, no-store\r\n"
        headerString += "Access-Control-Allow-Origin: *\r\n"
        for (k, v) in extraHeaders {
            headerString += "\(k): \(v)\r\n"
        }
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

        // 2. 先将所有相对路径解析为上游完整绝对 URL（保留真实域名与目录前缀供清洗引擎准确识别广告段）
        let absoluteLines = resolveMediaLinesToAbsolute(lines: lines, baseURL: baseURL, route: route)

        // 3. 如开启切片清洗，基于真实上游 URL 执行清洗并在删广告拼接处严格保留 #EXT-X-DISCONTINUITY
        let cleanedResult: RewriteResult
        if route.cleanAds {
            cleanedResult = cleanAdBlocks(lines: absoluteLines)
        } else {
            cleanedResult = RewriteResult(
                playlist: absoluteLines.joined(separator: "\n") + "\n",
                removedBlocks: 0,
                removedSegments: 0,
                removedSeconds: 0
            )
        }

        // 4. 点播开启分片超时重试代理时，将清洗后的最终分片 URL 包装为本机 /seg?rt=...&u=... 路由
        guard route.proxySegments, route.token != "adhoc", activePort() > 0 else {
            return cleanedResult
        }

        let finalLines = cleanedResult.playlist.components(separatedBy: "\n").map { line -> String in
            wrapSegmentLineForRetryProxy(line: line, baseURL: baseURL, route: route)
        }
        return RewriteResult(
            playlist: finalLines.joined(separator: "\n"),
            removedBlocks: cleanedResult.removedBlocks,
            removedSegments: cleanedResult.removedSegments,
            removedSeconds: cleanedResult.removedSeconds
        )
    }

    private func isMasterOrNestedPlaylist(lines: [String], normalized: String) -> Bool {
        if normalized.contains("#EXT-X-STREAM-INF") {
            return true
        }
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
            proxySegments: parentRoute.proxySegments,
            sessionId: parentRoute.sessionId
        )
        return "http://127.0.0.1:\(port)/proxy/\(childToken).m3u8"
    }

    private func makeLocalSegmentProxyURL(for absoluteURL: URL, route: ProxyRoute) -> String {
        let port = activePort()
        guard port > 0 else { return absoluteURL.absoluteString }
        // 避免重复包裹本机地址
        if let host = absoluteURL.host?.lowercased(), host == "127.0.0.1" || host == "localhost" {
            return absoluteURL.absoluteString
        }
        let encoded = LocalHLSProxy.encodeBase64URL(absoluteURL.absoluteString)
        return "http://127.0.0.1:\(port)/seg?rt=\(route.token)&u=\(encoded)"
    }

    private func wrapSegmentLineForRetryProxy(line: String, baseURL: URL, route: ProxyRoute) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "" }

        if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
            return rewriteQuotedURI(in: trimmed, baseURL: baseURL) { absoluteURL in
                makeLocalSegmentProxyURL(for: absoluteURL, route: route)
            }
        }
        if trimmed.hasPrefix("#") {
            return trimmed
        }
        if let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https") {
            // 子 .m3u8 已经是指向 127.0.0.1/proxy/...，直接跳过
            if let host = url.host?.lowercased(), host == "127.0.0.1" || host == "localhost" {
                return trimmed
            }
            return makeLocalSegmentProxyURL(for: url, route: route)
        }
        return trimmed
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
                let rewrittenTag = rewriteQuotedURI(in: trimmed, baseURL: baseURL) { absoluteURL in
                    route.proxySegments && route.token != "adhoc"
                        ? makeLocalSegmentProxyURL(for: absoluteURL, route: route)
                        : absoluteURL.absoluteString
                }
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
    private func resolveMediaLinesToAbsolute(lines: [String], baseURL: URL, route: ProxyRoute) -> [String] {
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
    /// 3) 删除广告后在相邻正片衔接处严格保留 #EXT-X-DISCONTINUITY（告知 AVPlayer 重置解码器 PTS 防止卡死缓冲）
    /// 4) 仅继承正片有效 #EXT-X-KEY / #EXT-X-MAP，防止被删广告段内的 METHOD=NONE 或广告 Key 污染后续正片解码
    private func cleanAdBlocks(lines: [String]) -> RewriteResult {
        struct SegmentBlock {
            var lines: [String] = []
            var totalDuration: Double = 0
            var segmentCount: Int = 0
            var segmentURLs: [URL] = []
            var hasKeyTag: Bool = false
            var lastKeyLine: String? = nil
            var hasMapTag: Bool = false
            var lastMapLine: String? = nil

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
            } else if line.hasPrefix("#EXT-X-MAP") {
                currentBlock.hasMapTag = true
                currentBlock.lastMapLine = line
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
        guard validBlocks.count >= 2 else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        guard let mainEntry = blocks.enumerated().max(by: { $0.element.totalDuration < $1.element.totalDuration }) else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }
        let mainIndex = mainEntry.offset
        let mainBlock = mainEntry.element

        guard mainBlock.totalDuration >= 45.0 else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        let mainDirPrefix = mainBlock.dominantDirectoryPrefix
        let mainHost = mainBlock.dominantHost

        struct KeptBlock {
            let originalIndex: Int
            var block: SegmentBlock
            let precededByRemovedAd: Bool
        }

        var keptBlocks: [KeptBlock] = []
        var removedBlocksCount = 0
        var removedSegmentsCount = 0
        var removedSecondsTotal: Double = 0
        var activeMainKeyLine: String? = nil
        var activeMainMapLine: String? = nil
        var removedSinceLastKept = false

        for (index, block) in blocks.enumerated() {
            // 仅非广告段落或首段之前的全局加密头才参与正片 Key/Map 继承
            let isMain = (index == mainIndex)
            let isIntroAd = !isMain && (index == 0) && (block.totalDuration <= 35.0)
            let isMidOrOutroShortAd = !isMain && (index > 0) && (block.totalDuration <= 35.0)

            var isForeignPrefixAd = false
            if !isMain && index > 0 && block.segmentCount > 0 && block.totalDuration < mainBlock.totalDuration * 0.6 {
                if let mainHost, let blockHost = block.dominantHost, blockHost != mainHost {
                    isForeignPrefixAd = true
                } else if let mainDirPrefix, let blockDirPrefix = block.dominantDirectoryPrefix, blockDirPrefix != mainDirPrefix {
                    isForeignPrefixAd = true
                }
            }

            let isAdBlock = (block.segmentCount > 0) && (isIntroAd || isMidOrOutroShortAd || isForeignPrefixAd)

            if isAdBlock {
                // 若片头广告前携带了全局正片加密 Key（且此前尚无 activeMainKeyLine），仍需保护非 METHOD=NONE 的 Key 不丢失
                if index == 0 && activeMainKeyLine == nil,
                   let keyLine = block.lastKeyLine,
                   !keyLine.uppercased().contains("METHOD=NONE") {
                    activeMainKeyLine = keyLine
                }
                removedBlocksCount += 1
                removedSegmentsCount += block.segmentCount
                removedSecondsTotal += block.totalDuration
                removedSinceLastKept = true
                continue
            }

            guard block.segmentCount > 0 else {
                // 无分片的纯元信息块（例如只包含 #EXT-X-KEY / #EXT-X-MAP）
                if let keyLine = block.lastKeyLine {
                    activeMainKeyLine = keyLine.uppercased().contains("METHOD=NONE") ? nil : keyLine
                }
                if let mapLine = block.lastMapLine {
                    activeMainMapLine = mapLine
                }
                continue
            }

            var preserved = block
            // 如果之前删除了广告段，确保当前保留段具备完整的正片 #EXT-X-MAP 与 #EXT-X-KEY
            if !preserved.hasMapTag, let map = activeMainMapLine, (keptBlocks.isEmpty || removedSinceLastKept) {
                preserved.lines.insert(map, at: 0)
                preserved.hasMapTag = true
            }
            if !preserved.hasKeyTag, let key = activeMainKeyLine, (keptBlocks.isEmpty || removedSinceLastKept) {
                preserved.lines.insert(key, at: 0)
                preserved.hasKeyTag = true
            }

            if let keyLine = block.lastKeyLine {
                activeMainKeyLine = keyLine.uppercased().contains("METHOD=NONE") ? nil : keyLine
            }
            if let mapLine = block.lastMapLine {
                activeMainMapLine = mapLine
            }

            keptBlocks.append(
                KeptBlock(
                    originalIndex: index,
                    block: preserved,
                    precededByRemovedAd: removedSinceLastKept
                )
            )
            removedSinceLastKept = false
        }

        guard removedBlocksCount > 0, !keptBlocks.isEmpty else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0, removedSegments: 0, removedSeconds: 0)
        }

        // 重建干净且严格符合 RFC 8216 的 M3U8：
        // 在任意两个保留正片段落衔接处（特别是刚删掉片中广告的位置）严格保留单个 #EXT-X-DISCONTINUITY，
        // 告知 iOS AVPlayer 重置时间戳与解码状态，彻底避免播到广告删除点卡死缓冲
        var rebuilt: [String] = headerLines
        for (idx, kept) in keptBlocks.enumerated() {
            if idx > 0 {
                if rebuilt.last != "#EXT-X-DISCONTINUITY" {
                    rebuilt.append("#EXT-X-DISCONTINUITY")
                }
            }
            for line in kept.block.lines {
                if line == "#EXT-X-DISCONTINUITY" && rebuilt.last == "#EXT-X-DISCONTINUITY" {
                    continue
                }
                rebuilt.append(line)
            }
        }
        rebuilt.append(contentsOf: footerLines)

        return RewriteResult(
            playlist: rebuilt.joined(separator: "\n") + "\n",
            removedBlocks: removedBlocksCount,
            removedSegments: removedSegmentsCount,
            removedSeconds: removedSecondsTotal
        )
    }

    // MARK: - 工具函数

    fileprivate static func directoryPrefix(of url: URL) -> String {
        let host = url.host?.lowercased() ?? ""
        let dirPath = url.deletingLastPathComponent().path
        return "\(host)\(dirPath)"
    }

    private static func encodeBase64URL(_ text: String) -> String {
        Data(text.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ encoded: String) -> String? {
        var b64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = b64.count % 4
        if remainder > 0 {
            b64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return String(data: data, encoding: .utf8)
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
