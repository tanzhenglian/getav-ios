import ImageIO
import os
import SwiftUI
import UIKit

/// 全局共享的图片加载与解码管线：ImageIO 降采样、内存+磁盘缓存、并发合并、引用计数取消与分类诊断。
@MainActor
final class HomeCovers {
    enum SizeBucket: Int, Hashable, Sendable {
        case avatar = 240
        case card = 560
        case hero = 1170

        var maxPixels: Int { rawValue }
    }

    enum LoadOutcome: Sendable {
        case image(UIImage)
        case failed(String)
        case cancelled
    }

    private struct CacheKey: Hashable, Sendable {
        let url: URL
        let bucket: SizeBucket

        var nsKey: NSString { "\(bucket.maxPixels)|\(url.absoluteString)" as NSString }
    }

    private final class InFlight {
        let id = UUID()
        let task: Task<LoadOutcome, Never>
        var waiters = 0

        init(task: Task<LoadOutcome, Never>) {
            self.task = task
        }
    }

    private final class WaiterGuard: @unchecked Sendable {
        private let lock = NSLock()
        private var released = false

        func tryRelease() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !released else { return false }
            released = true
            return true
        }
    }

    static let shared = HomeCovers()
    static let lookAhead = 6

    private(set) var cacheEpoch: UInt64 = 0
    private let images = NSCache<NSString, UIImage>()
    private var pending: [CacheKey: InFlight] = [:]
    private var prefetchTasks: [String: Task<Void, Never>] = [:]
    private var memoryHits = 0
    private var networkLoads = 0
    private var failureCounts: [String: Int] = [:]

    nonisolated private static let diskCache = URLCache(
        memoryCapacity: 16 * 1024 * 1024,
        diskCapacity: 180 * 1024 * 1024,
        directory: URL.cachesDirectory.appending(path: "GetAVImageCache")
    )

    nonisolated private static let avatarDiskCache = URLCache(
        memoryCapacity: 12 * 1024 * 1024,
        diskCapacity: 80 * 1024 * 1024,
        directory: URL.cachesDirectory.appending(path: "GetAVAvatarCache")
    )

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = diskCache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    private static let avatarSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = avatarDiskCache
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    init() {
        images.totalCostLimit = 64 * 1024 * 1024
    }

    func cached(_ url: URL, bucket: SizeBucket = .card) -> UIImage? {
        if let exact = images.object(forKey: CacheKey(url: url, bucket: bucket).nsKey) {
            return exact
        }
        if bucket == .card, let hero = images.object(forKey: CacheKey(url: url, bucket: .hero).nsKey) {
            return hero
        }
        return nil
    }

    func placeholder(_ url: URL, for bucket: SizeBucket) -> UIImage? {
        if let exact = cached(url, bucket: bucket) { return exact }
        if bucket == .hero {
            return images.object(forKey: CacheKey(url: url, bucket: .card).nsKey)
        }
        return nil
    }

    func load(_ url: URL, bucket: SizeBucket = .card, priority: TaskPriority = .userInitiated) async -> LoadOutcome {
        if let hit = cached(url, bucket: bucket) {
            memoryHits += 1
            return .image(hit)
        }
        let key = CacheKey(url: url, bucket: bucket)
        let entry: InFlight
        if let existing = pending[key] {
            entry = existing
        } else {
            let maxPixels = bucket.maxPixels
            let isAvatar = bucket == .avatar
            let targetSession = isAvatar ? Self.avatarSession : Self.session
            let referer = "https://\(Site.activeHost)/"
            let task = Task.detached(priority: priority) { () -> LoadOutcome in
                do {
                    var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
                    request.setValue("image/webp,image/avif,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
                    request.setValue(referer, forHTTPHeaderField: "Referer")
                    let (data, response) = try await targetSession.data(for: request)
                    guard !Task.isCancelled else { return .cancelled }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        let category = (400..<500).contains(http.statusCode) ? "http_\(http.statusCode)" : "http_5xx"
                        return .failed(category)
                    }
                    guard let image = Self.downsample(data: data, maxPixels: maxPixels) else {
                        (isAvatar ? Self.avatarDiskCache : Self.diskCache).removeCachedResponse(for: request)
                        return .failed("decode")
                    }
                    if isAvatar, Self.avatarDiskCache.cachedResponse(for: request) == nil {
                        let cachedResponse = CachedURLResponse(response: response, data: data)
                        Self.avatarDiskCache.storeCachedResponse(cachedResponse, for: request)
                    }
                    return .image(image)
                } catch is CancellationError {
                    return .cancelled
                } catch let error as URLError where error.code == .cancelled {
                    return .cancelled
                } catch let error as URLError where error.code == .timedOut {
                    return .failed("timeout")
                } catch {
                    return .failed("network")
                }
            }
            let created = InFlight(task: task)
            pending[key] = created
            entry = created
        }

        entry.waiters += 1
        let entryID = entry.id
        let guardBox = WaiterGuard()

        let outcome = await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            if guardBox.tryRelease() {
                Task { @MainActor [weak self] in
                    self?.releaseWaiter(for: key, token: entryID)
                }
            }
        }

        switch outcome {
        case .image(let image):
            networkLoads += 1
            store(image, for: key)
        case .failed(let reason):
            failureCounts[reason, default: 0] += 1
            let count = failureCounts[reason, default: 0]
            if count == 1 || count % 10 == 0 {
                PerfLog.logger.info("Image load failed reason=\(reason, privacy: .public) count=\(count) memHits=\(self.memoryHits) loads=\(self.networkLoads)")
            }
        case .cancelled:
            break
        }
        if guardBox.tryRelease() {
            releaseWaiter(for: key, token: entryID, finished: true)
        }
        return outcome
    }

    func image(_ url: URL, bucket: SizeBucket = .card, priority: TaskPriority = .userInitiated) async -> UIImage? {
        if case .image(let image) = await load(url, bucket: bucket, priority: priority) {
            return image
        }
        return nil
    }

    func prefetch(films: [Film], limit: Int = 8, heroFirst: Bool = false, scope: String) {
        let slice = Array(films.prefix(limit))
        let targets: [(URL, SizeBucket)] = slice.enumerated().compactMap { index, film in
            guard let url = film.cover else { return nil }
            let bucket: SizeBucket = (heroFirst && index == 0) ? .hero : .card
            return cached(url, bucket: bucket) == nil ? (url, bucket) : nil
        }
        schedulePrefetch(targets, scope: scope)
    }

    func prefetchPortraits(_ directory: [CatalogLink], limit: Int = 10, scope: String) {
        let targets: [(URL, SizeBucket)] = directory.prefix(limit).compactMap { item in
            guard let url = item.portrait, cached(url, bucket: .avatar) == nil else { return nil }
            return (url, .avatar)
        }
        schedulePrefetch(targets, scope: scope)
    }

    func cancelPrefetch(scope: String) {
        prefetchTasks.removeValue(forKey: scope)?.cancel()
    }

    func cancelPrefetch(prefix: String) {
        let keys = prefetchTasks.keys.filter { $0 == prefix || $0.hasPrefix(prefix + ".") }
        for key in keys {
            prefetchTasks.removeValue(forKey: key)?.cancel()
        }
    }

    func cacheSizeBytes() async -> Int64 {
        let imageBytes = Int64(Self.diskCache.currentDiskUsage)
        let avatarBytes = Int64(Self.avatarDiskCache.currentDiskUsage)
        let snapshotBytes = await HomeSnapshot.fileSizeBytes()
        let actorsBytes = await ActorDirectoryCache.fileSizeBytes()
        return imageBytes + avatarBytes + snapshotBytes + actorsBytes
    }

    func clearAllCaches() {
        cacheEpoch &+= 1
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks.removeAll()
        images.removeAllObjects()
        Self.diskCache.removeAllCachedResponses()
        Self.avatarDiskCache.removeAllCachedResponses()
        HomeSnapshot.clear()
        ActorDirectoryCache.clear()
        ActorsDirectoryStore.shared.clearMemoryCache()
    }

    private func schedulePrefetch(_ targets: [(URL, SizeBucket)], scope: String) {
        prefetchTasks.removeValue(forKey: scope)?.cancel()
        guard !targets.isEmpty else { return }
        prefetchTasks[scope] = Task(priority: .utility) { [weak self] in
            let maxConcurrent = 4
            await withTaskGroup(of: Void.self) { group in
                var iterator = targets.makeIterator()
                for _ in 0..<maxConcurrent {
                    guard let next = iterator.next(), !Task.isCancelled else { break }
                    group.addTask(priority: .utility) { [weak self] in
                        _ = await self?.image(next.0, bucket: next.1, priority: .utility)
                    }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled, let next = iterator.next() else { continue }
                    group.addTask(priority: .utility) { [weak self] in
                        _ = await self?.image(next.0, bucket: next.1, priority: .utility)
                    }
                }
            }
            if !Task.isCancelled {
                self?.prefetchTasks.removeValue(forKey: scope)
            }
        }
    }

    private func store(_ image: UIImage, for key: CacheKey) {
        let cost: Int
        if let cg = image.cgImage {
            cost = cg.bytesPerRow * cg.height
        } else {
            cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        }
        images.setObject(image, forKey: key.nsKey, cost: max(1, cost))
    }

    private func releaseWaiter(for key: CacheKey, token: UUID, finished: Bool = false) {
        guard let current = pending[key], current.id == token else { return }
        current.waiters -= 1
        if current.waiters <= 0 {
            if !finished { current.task.cancel() }
            pending[key] = nil
        }
    }

    nonisolated private static func downsample(data: Data, maxPixels: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return UIImage(data: data)
        }
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }
}

extension EnvironmentValues {
    @Entry var homeCovers: HomeCovers? = nil
}

struct ShimmerBlock: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        Rectangle()
            .fill(.white.opacity(pulsing ? 0.11 : 0.04))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    pulsing = true
                }
            }
    }
}

struct HomeCoverImage: View {
    let url: URL
    let covers: HomeCovers
    var bucket: HomeCovers.SizeBucket = .card
    @State private var loaded: UIImage?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        ZStack {
            if let image = loaded ?? covers.placeholder(url, for: bucket) {
                Image(uiImage: image).resizable().scaledToFill()
            } else if failed {
                Label("重试", systemImage: "arrow.clockwise")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: .capsule)
                    .contentShape(.capsule)
                    .highPriorityGesture(TapGesture().onEnded {
                        failed = false
                        attempt += 1
                    })
            } else {
                ShimmerBlock()
            }
        }
        .onAppear {
            if failed {
                failed = false
                attempt += 1
            }
        }
        .task(id: "\(url.absoluteString)#\(attempt)") {
            if let exact = covers.cached(url, bucket: bucket) {
                loaded = exact
                failed = false
                return
            }
            failed = false
            let outcome = await covers.load(url, bucket: bucket, priority: .userInitiated)
            guard !Task.isCancelled else { return }
            switch outcome {
            case .image(let image):
                loaded = image
                failed = false
            case .failed:
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(600))
                    guard !Task.isCancelled else { return }
                    attempt = 1
                } else {
                    failed = true
                }
            case .cancelled:
                break
            }
        }
    }
}

/// 首页首屏轻量元数据快照（串行保序落盘；图片二进制由 HomeCovers 专用磁盘 URLCache 直接缓存）。
struct HomeSnapshot: Codable, Sendable {
    static let count = 12
    let films: [Film]
    let navigationGroups: [NavigationGroup]?

    init(films: [Film], navigationGroups: [NavigationGroup]? = nil) {
        self.films = films
        self.navigationGroups = navigationGroups
    }

    private static var file: URL { URL.cachesDirectory.appending(path: "GetAVHomeFirstScreen.json") }
    private static let ioQueue = DispatchQueue(label: "getav.home.snapshot", qos: .utility)
    private static let writeVersion = OSAllocatedUnfairLock(initialState: UInt64(0))

    static func load() async -> HomeSnapshot? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let snapshot = (try? Data(contentsOf: file))
                    .flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
                continuation.resume(returning: snapshot)
            }
        }
    }

    static func save(_ films: [Film], navigationGroups: [NavigationGroup]? = nil) {
        let trimmed = Array(films.prefix(count))
        guard !trimmed.isEmpty else { return }
        let snapshot = HomeSnapshot(films: trimmed, navigationGroups: navigationGroups?.isEmpty == true ? nil : navigationGroups)
        let version = writeVersion.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        ioQueue.async {
            guard writeVersion.withLock({ $0 == version }) else { return }
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            guard writeVersion.withLock({ $0 == version }) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    static func clear() {
        _ = writeVersion.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        ioQueue.async {
            try? FileManager.default.removeItem(at: file)
        }
    }

    static func fileSizeBytes() async -> Int64 {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
                continuation.resume(returning: size)
            }
        }
    }
}
