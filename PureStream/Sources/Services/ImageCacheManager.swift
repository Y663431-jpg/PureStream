import SwiftUI
import UIKit
import CryptoKit

/// 轻量级零依赖内存 + 磁盘图片缓存管理器，支持自定义 Header 与一键清理缓存
final class ImageCacheManager {
    static let shared = ImageCacheManager()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let diskDirectory: URL
    private let fileManager = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.purestream.imagecache.io", qos: .utility)
    private let stateLock = NSLock()
    private var inFlightTasks: [String: Task<UIImage?, Never>] = [:]
    private let session: URLSession

    private init() {
        memoryCache.countLimit = 300
        memoryCache.totalCostLimit = 80 * 1024 * 1024

        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        diskDirectory = caches.appendingPathComponent("PureStreamImageCache", isDirectory: true)
        try? fileManager.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    /// 同步读取内存缓存，彻底消除列表滚动复用时的海报闪烁
    func cachedMemoryImage(for urlString: String?) -> UIImage? {
        guard let urlString, !urlString.isEmpty else { return nil }
        let key = cacheKey(for: urlString)
        return memoryCache.object(forKey: key as NSString)
    }

    func loadImage(from urlString: String, headers: [String: String] = [:]) async -> UIImage? {
        let key = cacheKey(for: urlString)
        if let cached = memoryCache.object(forKey: key as NSString) {
            return cached
        }

        // 合并相同 URL 的并发请求，避免重复拉取与重复解码
        stateLock.lock()
        if let existingTask = inFlightTasks[key] {
            stateLock.unlock()
            return await existingTask.value
        }

        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            let fileURL = self.diskDirectory.appendingPathComponent(key)
            if let diskImage = await self.readDiskImage(at: fileURL) {
                let cost = Int(diskImage.size.width * diskImage.size.height * diskImage.scale * diskImage.scale * 4)
                self.memoryCache.setObject(diskImage, forKey: key as NSString, cost: max(1, cost))
                return diskImage
            }

            guard let url = URL(string: urlString) else { return nil }
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            var hasUA = false
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
                if k.lowercased() == "user-agent" { hasUA = true }
            }
            if !hasUA {
                request.setValue(LocalHLSProxy.defaultBrowserUserAgent, forHTTPHeaderField: "User-Agent")
            }

            do {
                let (data, response) = try await self.session.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                guard let decoded = await self.decodeImageOffMain(from: data) else { return nil }
                self.memoryCache.setObject(decoded, forKey: key as NSString, cost: max(1, data.count))
                self.writeDiskData(data, to: fileURL)
                return decoded
            } catch {
                return nil
            }
        }
        inFlightTasks[key] = task
        stateLock.unlock()

        let result = await task.value
        stateLock.lock()
        inFlightTasks.removeValue(forKey: key)
        stateLock.unlock()
        return result
    }

    func formattedCacheSize() async -> String {
        let bytes = await calculateDiskBytes()
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    func clearAllCache() async {
        memoryCache.removeAllObjects()
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                if let files = try? self.fileManager.contentsOfDirectory(at: self.diskDirectory, includingPropertiesForKeys: nil) {
                    for file in files {
                        try? self.fileManager.removeItem(at: file)
                    }
                }
                URLCache.shared.removeAllCachedResponses()
                continuation.resume()
            }
        }
    }

    private func calculateDiskBytes() async -> Int64 {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: 0)
                    return
                }
                var total: Int64 = 0
                if let files = try? self.fileManager.contentsOfDirectory(at: self.diskDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
                    for file in files {
                        if let values = try? file.resourceValues(forKeys: [.fileSizeKey]),
                           let size = values.fileSize {
                            total += Int64(size)
                        }
                    }
                }
                continuation.resume(returning: total)
            }
        }
    }

    private func readDiskImage(at url: URL) async -> UIImage? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                guard let data = try? Data(contentsOf: url),
                      let image = UIImage(data: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                let prepared = image.preparingForDisplay() ?? image
                continuation.resume(returning: prepared)
            }
        }
    }

    private func decodeImageOffMain(from data: Data) async -> UIImage? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                guard let image = UIImage(data: data) else {
                    continuation.resume(returning: nil)
                    return
                }
                let prepared = image.preparingForDisplay() ?? image
                continuation.resume(returning: prepared)
            }
        }
    }

    private func writeDiskData(_ data: Data, to url: URL) {
        ioQueue.async {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func cacheKey(for urlString: String) -> String {
        let digest = SHA256.hash(data: Data(urlString.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// 带本地缓存与极简占位图的远程图片组件（内存命中直接同步渲染，滑动零闪烁）
struct CachedAsyncImage: View {
    let urlString: String?
    var headers: [String: String] = [:]
    var contentMode: ContentMode = .fill
    var placeholderIcon: String = "film"

    @State private var loadedImage: UIImage?
    @State private var currentURL: String?

    private var displayedImage: UIImage? {
        if currentURL == urlString, let loadedImage {
            return loadedImage
        }
        return ImageCacheManager.shared.cachedMemoryImage(for: urlString)
    }

    var body: some View {
        Group {
            if let image = displayedImage {
                if contentMode == .fill {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                }
            } else {
                Image(systemName: placeholderIcon)
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.secondary.opacity(0.6))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: urlString) {
            guard let urlString, !urlString.isEmpty else {
                loadedImage = nil
                currentURL = nil
                return
            }
            if let cached = ImageCacheManager.shared.cachedMemoryImage(for: urlString) {
                loadedImage = cached
                currentURL = urlString
                return
            }
            if currentURL != urlString {
                loadedImage = nil
                currentURL = urlString
            }
            let image = await ImageCacheManager.shared.loadImage(from: urlString, headers: headers)
            if !Task.isCancelled {
                loadedImage = image
                currentURL = urlString
            }
        }
    }
}
