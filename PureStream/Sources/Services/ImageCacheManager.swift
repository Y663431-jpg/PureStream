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
    private let session: URLSession

    private init() {
        memoryCache.countLimit = 250
        memoryCache.totalCostLimit = 60 * 1024 * 1024

        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        diskDirectory = caches.appendingPathComponent("PureStreamImageCache", isDirectory: true)
        try? fileManager.createDirectory(at: diskDirectory, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.urlCache = nil
        session = URLSession(configuration: config)
    }

    func loadImage(from urlString: String, headers: [String: String] = [:]) async -> UIImage? {
        let key = cacheKey(for: urlString)
        if let cached = memoryCache.object(forKey: key as NSString) {
            return cached
        }

        let fileURL = diskDirectory.appendingPathComponent(key)
        if let diskImage = await readDiskImage(at: fileURL) {
            memoryCache.setObject(diskImage, forKey: key as NSString)
            return diskImage
        }

        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard let image = UIImage(data: data) else { return nil }
            memoryCache.setObject(image, forKey: key as NSString, cost: data.count)
            writeDiskData(data, to: fileURL)
            return image
        } catch {
            return nil
        }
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
                continuation.resume(returning: image)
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

/// 带本地缓存与极简占位图的远程图片组件（建议放在固定比例占位容器的 overlay 中配合 .clipped() 使用）
struct CachedAsyncImage: View {
    let urlString: String?
    var headers: [String: String] = [:]
    var contentMode: ContentMode = .fill
    var placeholderIcon: String = "film"

    @State private var loadedImage: UIImage?
    @State private var currentURL: String?

    var body: some View {
        Group {
            if let loadedImage {
                if contentMode == .fill {
                    Image(uiImage: loadedImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(uiImage: loadedImage)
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
                return
            }
            if currentURL != urlString {
                loadedImage = nil
                currentURL = urlString
            }
            let image = await ImageCacheManager.shared.loadImage(from: urlString, headers: headers)
            if !Task.isCancelled {
                loadedImage = image
            }
        }
    }
}
