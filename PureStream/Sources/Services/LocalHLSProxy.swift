import Foundation
import Network
import Combine

/// 仅监听 127.0.0.1 的轻量级本地 HLS 代理服务：
/// 1. 携带自定义 Referer / User-Agent 拉取原始 .m3u8 索引文本
/// 2. 将所有相对路径的 .ts/.m4s 分片与 Key/Map URI 重写为完整绝对 URL（分片直连，不经代理转发）
/// 3. 开启切片清洗时，自动识别并剔除被 #EXT-X-DISCONTINUITY 夹在中间、总时长在 3~25 秒之间的异常插播短分段
final class LocalHLSProxy: ObservableObject {
    static let shared = LocalHLSProxy()

    @Published private(set) var isRunning: Bool = false
    @Published private(set) var listeningPort: UInt16 = 0
    @Published private(set) var totalCleanedBlocks: Int = 0

    private struct ProxyRoute {
        let targetURL: URL
        let headers: [String: String]
        let cleanAds: Bool
        let createdAt: Date
    }

    private let queue = DispatchQueue(label: "com.purestream.localhlsproxy", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var currentPort: UInt16 = 0
    private var routes: [String: ProxyRoute] = [:]
    private let maxStoredRoutes = 240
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

    // MARK: - 生成代理播放 URL

    func proxiedURL(for originalURL: URL, headers: [String: String], cleanAds: Bool) -> URL {
        lock.lock()
        let port = currentPort
        lock.unlock()

        guard port > 0 else {
            ensureStarted()
            return originalURL
        }

        let token = registerRoute(targetURL: originalURL, headers: headers, cleanAds: cleanAds)
        return URL(string: "http://127.0.0.1:\(port)/proxy/\(token).m3u8") ?? originalURL
    }

    private func registerRoute(targetURL: URL, headers: [String: String], cleanAds: Bool) -> String {
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let route = ProxyRoute(targetURL: targetURL, headers: headers, cleanAds: cleanAds, createdAt: Date())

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

        guard let token = extractToken(from: rawPath),
              let route = lookupRoute(token: token) else {
            sendResponse(status: "404 Not Found", contentType: "text/plain", body: Data("Route Not Found".utf8), headOnly: headOnly, on: connection)
            return
        }

        fetchAndRewritePlaylist(route: route, headOnly: headOnly, connection: connection)
    }

    private func extractToken(from rawPath: String) -> String? {
        let pathOnly = rawPath.components(separatedBy: "?").first ?? rawPath
        guard pathOnly.hasPrefix("/proxy/") else { return nil }
        var tail = String(pathOnly.dropFirst("/proxy/".count))
        if tail.hasSuffix(".m3u8") {
            tail = String(tail.dropLast(".m3u8".count))
        }
        return tail.isEmpty ? nil : tail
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

            // 跟随重定向后使用最终 URL 作为相对路径解析基准
            let baseURL = response?.url ?? route.targetURL
            let result = self.rewritePlaylist(
                content: playlistText,
                baseURL: baseURL,
                headers: route.headers,
                cleanAds: route.cleanAds
            )

            if result.removedBlocks > 0 {
                DispatchQueue.main.async {
                    self.totalCleanedBlocks += result.removedBlocks
                }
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

    // MARK: - M3U8 重写与切片清洗引擎

    private struct RewriteResult {
        let playlist: String
        let removedBlocks: Int
    }

    private func rewritePlaylist(
        content: String,
        baseURL: URL,
        headers: [String: String],
        cleanAds: Bool
    ) -> RewriteResult {
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        // Master Playlist：将子播放列表递归映射回本地代理，保证多码率子流也享受自定义 Header 与切片清洗
        if normalized.contains("#EXT-X-STREAM-INF") {
            let rewritten = rewriteMasterPlaylist(lines: lines, baseURL: baseURL, headers: headers, cleanAds: cleanAds)
            return RewriteResult(playlist: rewritten, removedBlocks: 0)
        }

        // Media Playlist：先将分片及 Key/Map 相对路径重写为绝对 URL，再按需执行异常短分段清洗
        let absoluteLines = rewriteMediaURLsToAbsolute(lines: lines, baseURL: baseURL)

        guard cleanAds else {
            return RewriteResult(playlist: absoluteLines.joined(separator: "\n"), removedBlocks: 0)
        }

        return cleanDiscontinuityAdBlocks(lines: absoluteLines)
    }

    private func rewriteMasterPlaylist(
        lines: [String],
        baseURL: URL,
        headers: [String: String],
        cleanAds: Bool
    ) -> String {
        let port = activePort()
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
                    guard port > 0 else { return absoluteURL.absoluteString }
                    let childToken = registerRoute(targetURL: absoluteURL, headers: headers, cleanAds: cleanAds)
                    return "http://127.0.0.1:\(port)/proxy/\(childToken).m3u8"
                }
                output.append(rewrittenTag)
                continue
            }

            if !trimmed.hasPrefix("#") {
                if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
                    if expectVariantURI, port > 0 {
                        let childToken = registerRoute(targetURL: resolved, headers: headers, cleanAds: cleanAds)
                        output.append("http://127.0.0.1:\(port)/proxy/\(childToken).m3u8")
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

    /// 将 Media Playlist 中所有分片 URI（.ts/.m4s 等）及 #EXT-X-KEY / #EXT-X-MAP 的相对路径重写为绝对 URL
    private func rewriteMediaURLsToAbsolute(lines: [String], baseURL: URL) -> [String] {
        var output: [String] = []
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            if trimmed.hasPrefix("#EXT-X-KEY") || trimmed.hasPrefix("#EXT-X-MAP") {
                let rewrittenTag = rewriteQuotedURI(in: trimmed, baseURL: baseURL) { $0.absoluteString }
                output.append(rewrittenTag)
            } else if trimmed.hasPrefix("#") {
                output.append(trimmed)
            } else {
                if let absoluteURL = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL {
                    output.append(absoluteURL.absoluteString)
                } else {
                    output.append(trimmed)
                }
            }
        }
        return output
    }

    /// 自动识别并剔除被 #EXT-X-DISCONTINUITY 夹在中间、总时长在 3~25 秒之间的异常插播短分段
    private func cleanDiscontinuityAdBlocks(lines: [String]) -> RewriteResult {
        struct SegmentBlock {
            var lines: [String] = []
            var totalDuration: Double = 0
            var segmentCount: Int = 0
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
                    blocks.append(currentBlock)
                    currentBlock = SegmentBlock()
                } else {
                    inBody = true
                }
                continue
            }

            if !inBody {
                // 遇到第一个分片标签（#EXTINF、#EXT-X-KEY、#EXT-X-MAP）或非注释分片行即进入主体
                if line.hasPrefix("#EXTINF") || line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-MAP") || !line.hasPrefix("#") {
                    inBody = true
                } else {
                    headerLines.append(line)
                    continue
                }
            }

            currentBlock.lines.append(line)
            if line.hasPrefix("#EXTINF:") {
                let duration = parseExtInfDuration(line)
                currentBlock.totalDuration += duration
                currentBlock.segmentCount += 1
            }
        }

        if inBody && !currentBlock.lines.isEmpty {
            blocks.append(currentBlock)
        }

        // 少于 3 个分段块时不存在被 #EXT-X-DISCONTINUITY 夹在中间的短分段
        guard blocks.count >= 3 else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0)
        }

        var keptBlocks: [SegmentBlock] = []
        var removedCount = 0

        for (index, block) in blocks.enumerated() {
            let isSandwiched = (index > 0 && index < blocks.count - 1)
            let isSuspiciousAd = isSandwiched
                && block.segmentCount > 0
                && block.totalDuration >= 3.0
                && block.totalDuration <= 25.0

            if isSuspiciousAd {
                removedCount += 1
            } else {
                keptBlocks.append(block)
            }
        }

        guard removedCount > 0 else {
            return RewriteResult(playlist: lines.joined(separator: "\n") + "\n", removedBlocks: 0)
        }

        var rebuilt: [String] = headerLines
        for (idx, block) in keptBlocks.enumerated() {
            if idx > 0 {
                rebuilt.append("#EXT-X-DISCONTINUITY")
            }
            rebuilt.append(contentsOf: block.lines)
        }
        rebuilt.append(contentsOf: footerLines)

        return RewriteResult(playlist: rebuilt.joined(separator: "\n") + "\n", removedBlocks: removedCount)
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
