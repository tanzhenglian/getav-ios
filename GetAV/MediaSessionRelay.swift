import CryptoKit
import Darwin
import Foundation
import Network
import os

enum PlaybackDiag {
    private static let lock = OSAllocatedUnfairLock()
    private static let logURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return docs.appendingPathComponent("playback_diag.log")
    }()
    private static let t0 = ContinuousClock.now

    static func reset(_ header: String) {
        lock.withLock {
            let line = "=== \(Date()) \(header) ===\n"
            try? Data(line.utf8).write(to: logURL, options: .atomic)
        }
    }

    static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let d = start.duration(to: .now).components
        return Int(d.seconds * 1000) + Int(d.attoseconds / 1_000_000_000_000_000)
    }

    static func log(_ message: String) {
        lock.withLock {
            let ms = elapsedMs(since: t0)
            let line = "[\(ms)ms] \(message)\n"
            let data = Data(line.utf8)
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL)
            }
        }
    }
}

/// The page origin and cookies belong to the film's current WebKit session.
struct FilmSource {
    let url: URL
    let page: URL
    let userAgent: String
    let referrerPolicy: String
    let cors: Bool
    let origins: Set<String>
    let cookies: [HTTPCookie]
    let playlists: Set<URL>
    let syntheticMasterPlaylist: String?

    init(
        url: URL,
        page: URL,
        userAgent: String,
        referrerPolicy: String,
        cors: Bool,
        origins: Set<String>,
        cookies: [HTTPCookie],
        playlists: Set<URL>,
        syntheticMasterPlaylist: String? = nil
    ) {
        self.url = url
        self.page = page
        self.userAgent = userAgent
        self.referrerPolicy = referrerPolicy
        self.cors = cors
        self.origins = origins
        self.cookies = cookies
        self.playlists = playlists
        self.syntheticMasterPlaylist = syntheticMasterPlaylist
    }

    static func sessionCookies(_ cookies: [HTTPCookie], for origins: Set<String>) -> [HTTPCookie] {
        let hosts = origins.compactMap { URL(string: $0)?.host?.lowercased() }
        return cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            return (cookie.expiresDate.map { $0 > Date() } ?? true) &&
                hosts.contains { $0 == domain || (cookie.domain.hasPrefix(".") && $0.hasSuffix("." + domain)) }
        }
    }

    static func origin(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return "" }
        parts.user = nil
        parts.password = nil
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        if (parts.scheme == "https" && parts.port == 443) || (parts.scheme == "http" && parts.port == 80) { parts.port = nil }
        return parts.string?.lowercased() ?? ""
    }

    func permits(_ resource: URL) -> Bool {
        guard resource.user == nil, resource.password == nil, let host = resource.host, !host.isEmpty else { return false }
        return resource.scheme == "https" && origins.contains(Self.origin(resource))
    }

    func request(_ resource: URL, method: String, range: String?, allowGzip: Bool = false, cookies: [HTTPCookie] = []) -> URLRequest {
        var request = URLRequest(url: resource)
        request.httpMethod = method
        request.assumesHTTP3Capable = true
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if !allowGzip {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        if !cookies.isEmpty, let host = resource.host?.lowercased() {
            let urlPath = resource.path.isEmpty ? "/" : resource.path
            let isSecure = resource.scheme?.lowercased() == "https"
            let now = Date()
            let matching = cookies.filter { cookie in
                if let exp = cookie.expiresDate, exp <= now { return false }
                if cookie.isSecure && !isSecure { return false }
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                let hostMatches = host == domain || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))
                let prefix = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
                let pathMatches = urlPath == cookie.path || urlPath.hasPrefix(prefix)
                return hostMatches && pathMatches
            }
            for (k, v) in HTTPCookie.requestHeaderFields(with: matching) {
                request.setValue(v, forHTTPHeaderField: k)
            }
        }

        let origin = Self.origin(page)
        let same = origin == Self.origin(resource)
        let downgrade = page.scheme == "https" && resource.scheme != "https"
        var full = URLComponents(url: page, resolvingAgainstBaseURL: false)
        full?.user = nil
        full?.password = nil
        full?.fragment = nil
        let referer: String?
        switch referrerPolicy {
        case "no-referrer": referer = nil
        case "same-origin": referer = same ? full?.string : nil
        case "origin": referer = origin + "/"
        case "strict-origin": referer = downgrade ? nil : origin + "/"
        case "unsafe-url": referer = full?.string
        case "no-referrer-when-downgrade": referer = downgrade ? nil : full?.string
        case "origin-when-cross-origin": referer = same ? full?.string : origin + "/"
        default: referer = downgrade ? nil : (same ? full?.string : origin + "/")
        }
        request.setValue(referer, forHTTPHeaderField: "Referer")
        if cors && !same { request.setValue(origin, forHTTPHeaderField: "Origin") }
        return request
    }
}

/// 本地持久化视频分片磁盘缓存（上限 8 GB，LRU 自动淘汰，单文件原子写入）：
/// 已看过的视频分片、AES-128 密钥及近期播放列表自动落盘，下次重开/回看可 0ms 秒播，未看片段无缝联网续拉。
final class VideoDiskCache: @unchecked Sendable {
    struct Entry: Sendable {
        let statusCode: Int
        let contentType: String?
        let data: Data
    }

    static let shared = VideoDiskCache()

    static let maxDiskBytes: Int64 = 8 * 1024 * 1024 * 1024
    private static let trimTargetBytes: Int64 = Int64(Double(maxDiskBytes) * 0.90)
    private static let maxSingleFileBytes = 16 * 1024 * 1024
    private static let manifestMaxAge: TimeInterval = 6 * 3600
    private static let touchThrottleSeconds: TimeInterval = 60
    private static let magic: [UInt8] = [0x47, 0x56, 0x43, 0x31]
    private static let volatileQueryParams: Set<String> = [
        "t", "e", "token", "exp", "expires", "sig", "signature",
        "hdnts", "verify", "auth_key", "key", "ts", "sign"
    ]

    private struct IndexState {
        var knownSegments: Set<String> = []
        var knownManifests: Set<String> = []
        var indexed = false
        var approximateTotalBytes: Int64 = 0
        var writesSinceTrim = 0
        var lastTouch: [String: Date] = [:]
    }

    private let directory: URL
    private let ioQueue = DispatchQueue(label: "getav.video-disk-cache", qos: .utility)
    private let state = OSAllocatedUnfairLock(initialState: IndexState())

    private init() {
        directory = URL.cachesDirectory.appending(path: "GetAVVideoCache", directoryHint: .isDirectory)
        ensureDirectory()
        ioQueue.async { [weak self] in
            self?.buildInitialIndex()
        }
    }

    private func ensureDirectory() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDir = directory
        try? mutableDir.setResourceValues(values)
    }

    private func buildInitialIndex() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            state.withLock { $0.indexed = true }
            return
        }
        var segs = Set<String>()
        var manifests = Set<String>()
        var total: Int64 = 0
        for url in urls {
            let name = url.lastPathComponent
            if name.hasSuffix(".vcache") {
                segs.insert(String(name.dropLast(".vcache".count)))
            } else if name.hasSuffix(".m3u8") {
                manifests.insert(String(name.dropLast(".m3u8".count)))
            } else {
                continue
            }
            if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        let finalSegs = segs
        let finalManifests = manifests
        let finalTotal = total
        state.withLock { st in
            st.knownSegments.formUnion(finalSegs)
            st.knownManifests.formUnion(finalManifests)
            st.approximateTotalBytes = max(st.approximateTotalBytes, finalTotal)
            st.indexed = true
        }
        if finalTotal > Self.maxDiskBytes {
            trimNow()
        }
    }

    /// 规范化 CDN 资源地址：剔除临时签名/过期查询参数（如 ?t=...&e=...），保留稳定路径与结构性参数后做 SHA-256。
    static func cacheKey(for url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        let lowerScheme = components?.scheme?.lowercased()
        let lowerHost = components?.host?.lowercased()
        components?.scheme = lowerScheme
        components?.host = lowerHost
        if (lowerScheme == "https" && components?.port == 443) || (lowerScheme == "http" && components?.port == 80) {
            components?.port = nil
        }
        components?.fragment = nil
        if let items = components?.queryItems, !items.isEmpty {
            let kept = items
                .filter { !volatileQueryParams.contains($0.name.lowercased()) }
                .sorted { lhs, rhs in
                    if lhs.name != rhs.name { return lhs.name < rhs.name }
                    return (lhs.value ?? "") < (rhs.value ?? "")
                }
            components?.queryItems = kept.isEmpty ? nil : kept
        } else {
            components?.queryItems = nil
        }
        let canonical = components?.string ?? url.absoluteString
        let digest = SHA256.hash(data: Data(canonical.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func segmentFileURL(forKey key: String) -> URL {
        directory.appending(path: "\(key).vcache", directoryHint: .notDirectory)
    }

    private func manifestFileURL(forKey key: String) -> URL {
        directory.appending(path: "\(key).m3u8", directoryHint: .notDirectory)
    }

    func containsSegment(for url: URL) -> Bool {
        let key = Self.cacheKey(for: url)
        let (indexed, hit) = state.withLock { ($0.indexed, $0.knownSegments.contains(key)) }
        if hit { return true }
        if indexed { return false }
        return FileManager.default.fileExists(atPath: segmentFileURL(forKey: key).path)
    }

    func readSegmentAsync(for url: URL, completion: @escaping @Sendable (Entry?) -> Void) {
        let key = Self.cacheKey(for: url)
        ioQueue.async { [weak self] in
            guard let self else { return completion(nil) }
            let fileURL = self.segmentFileURL(forKey: key)
            guard let blob = try? Data(contentsOf: fileURL),
                  let entry = Self.decodeSegmentBlob(blob) else {
                self.state.withLock { _ = $0.knownSegments.remove(key) }
                return completion(nil)
            }
            self.touchIfNeeded(fileURL: fileURL, key: key)
            completion(entry)
        }
    }

    func storeSegment(for url: URL, statusCode: Int, contentType: String?, data: Data) {
        guard (200..<300).contains(statusCode),
              !data.isEmpty,
              data.count <= Self.maxSingleFileBytes else { return }
        let key = Self.cacheKey(for: url)
        let blob = Self.encodeSegmentBlob(statusCode: statusCode, contentType: contentType, data: data)
        let needsTrim = state.withLock { st -> Bool in
            st.knownSegments.insert(key)
            st.approximateTotalBytes += Int64(blob.count)
            st.writesSinceTrim += 1
            if st.approximateTotalBytes > Self.maxDiskBytes || st.writesSinceTrim >= 48 {
                st.writesSinceTrim = 0
                return st.approximateTotalBytes > Self.maxDiskBytes
            }
            return false
        }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.ensureDirectory()
            let fileURL = self.segmentFileURL(forKey: key)
            do {
                try blob.write(to: fileURL, options: .atomic)
            } catch {
                self.state.withLock { _ = $0.knownSegments.remove(key) }
            }
            if needsTrim {
                self.trimNow()
            }
        }
    }

    func readManifest(for url: URL) -> String? {
        let key = Self.cacheKey(for: url)
        let (indexed, hit) = state.withLock { ($0.indexed, $0.knownManifests.contains(key)) }
        if indexed && !hit { return nil }
        let fileURL = manifestFileURL(forKey: key)
        guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]),
              let modified = values.contentModificationDate,
              Date().timeIntervalSince(modified) <= Self.manifestMaxAge,
              let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8),
              text.hasPrefix("#EXTM3U") else {
            return nil
        }
        return text
    }

    func storeManifest(for url: URL, text: String) {
        guard text.hasPrefix("#EXTM3U"), text.contains("#EXT-X-ENDLIST") else { return }
        let data = Data(text.utf8)
        guard !data.isEmpty, data.count <= 4 * 1024 * 1024 else { return }
        let key = Self.cacheKey(for: url)
        _ = state.withLock { st in
            st.knownManifests.insert(key)
        }
        ioQueue.async { [weak self] in
            guard let self else { return }
            self.ensureDirectory()
            let fileURL = self.manifestFileURL(forKey: key)
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    func removeManifest(for url: URL) {
        let key = Self.cacheKey(for: url)
        state.withLock { _ = $0.knownManifests.remove(key) }
        ioQueue.async { [weak self] in
            guard let self else { return }
            try? FileManager.default.removeItem(at: self.manifestFileURL(forKey: key))
        }
    }

    func totalSizeBytes() async -> Int64 {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else { return continuation.resume(returning: 0) }
                let fm = FileManager.default
                guard let urls = try? fm.contentsOfDirectory(
                    at: self.directory,
                    includingPropertiesForKeys: [.fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    return continuation.resume(returning: 0)
                }
                var total: Int64 = 0
                for url in urls {
                    if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                        total += Int64(size)
                    }
                }
                let finalTotal = total
                self.state.withLock { $0.approximateTotalBytes = finalTotal }
                continuation.resume(returning: finalTotal)
            }
        }
    }

    func clearAll() async {
        await withCheckedContinuation { continuation in
            ioQueue.async { [weak self] in
                guard let self else { return continuation.resume() }
                let fm = FileManager.default
                if let urls = try? fm.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: nil) {
                    for url in urls {
                        try? fm.removeItem(at: url)
                    }
                }
                self.state.withLock { st in
                    st.knownSegments.removeAll()
                    st.knownManifests.removeAll()
                    st.lastTouch.removeAll()
                    st.approximateTotalBytes = 0
                    st.writesSinceTrim = 0
                    st.indexed = true
                }
                continuation.resume()
            }
        }
    }

    private func touchIfNeeded(fileURL: URL, key: String) {
        let now = Date()
        let shouldTouch = state.withLock { st -> Bool in
            if let last = st.lastTouch[key], now.timeIntervalSince(last) < Self.touchThrottleSeconds {
                return false
            }
            if st.lastTouch.count > 2048 {
                st.lastTouch.removeAll(keepingCapacity: true)
            }
            st.lastTouch[key] = now
            return true
        }
        guard shouldTouch else { return }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: fileURL.path)
    }

    private func trimNow() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var items: [(url: URL, name: String, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                  let size = vals.fileSize else { continue }
            let sz = Int64(size)
            total += sz
            items.append((url, url.lastPathComponent, sz, vals.contentModificationDate ?? .distantPast))
        }
        let initialTotal = total
        guard initialTotal > Self.maxDiskBytes else {
            state.withLock { $0.approximateTotalBytes = initialTotal }
            return
        }
        items.sort { $0.modified < $1.modified }
        var removedSegs: [String] = []
        var removedManifests: [String] = []
        for item in items {
            guard total > Self.trimTargetBytes else { break }
            if (try? fm.removeItem(at: item.url)) != nil {
                total -= item.size
                if item.name.hasSuffix(".vcache") {
                    removedSegs.append(String(item.name.dropLast(".vcache".count)))
                } else if item.name.hasSuffix(".m3u8") {
                    removedManifests.append(String(item.name.dropLast(".m3u8".count)))
                }
            }
        }
        let finalRemovedSegs = removedSegs
        let finalRemovedManifests = removedManifests
        let finalTotal = max(0, total)
        state.withLock { st in
            for k in finalRemovedSegs { st.knownSegments.remove(k) }
            for k in finalRemovedManifests { st.knownManifests.remove(k) }
            st.approximateTotalBytes = finalTotal
        }
    }

    private static func encodeSegmentBlob(statusCode: Int, contentType: String?, data: Data) -> Data {
        let ctData = Data((contentType ?? "").utf8)
        let ctLen = min(ctData.count, Int(UInt16.max))
        var out = Data(capacity: 8 + ctLen + data.count)
        out.append(contentsOf: magic)
        let code = UInt16(clamping: statusCode)
        out.append(UInt8(code >> 8))
        out.append(UInt8(code & 0xFF))
        let len = UInt16(ctLen)
        out.append(UInt8(len >> 8))
        out.append(UInt8(len & 0xFF))
        if ctLen > 0 {
            out.append(ctData.prefix(ctLen))
        }
        out.append(data)
        return out
    }

    private static func decodeSegmentBlob(_ blob: Data) -> Entry? {
        guard blob.count >= 8 else { return nil }
        guard blob[0] == magic[0], blob[1] == magic[1], blob[2] == magic[2], blob[3] == magic[3] else {
            return nil
        }
        let statusCode = (Int(blob[4]) << 8) | Int(blob[5])
        let ctLen = (Int(blob[6]) << 8) | Int(blob[7])
        let payloadStart = 8 + ctLen
        guard blob.count > payloadStart else { return nil }
        let contentType: String?
        if ctLen > 0 {
            contentType = String(data: blob.subdata(in: 8..<payloadStart), encoding: .utf8)
        } else {
            contentType = nil
        }
        let payload = blob.subdata(in: payloadStart..<blob.count)
        return Entry(statusCode: statusCode, contentType: contentType, data: payload)
    }
}

/// 跨影片/升清/切线路共享的多通道 CDN 连接池：维护 4 个独立 URLSession（配合 HTTP/3 QUIC），
/// 打破单个 URLSession 在 HTTP/2 下将同一域名所有请求挤进单条 TCP 连接的限速瓶颈，并支持按槽位忙闲与慢槽冷却选路。
private final class RelayTransport: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TaskKey: Hashable {
        let sessionID: ObjectIdentifier
        let taskID: Int
    }

    private struct OwnerEntry {
        weak var relay: MediaSessionRelay?
        let compositeKey: Int
        let slot: Int
    }

    private struct PoolState {
        var sessions: [URLSession] = []
        var sessionSlots: [ObjectIdentifier: Int] = [:]
        var owners: [TaskKey: OwnerEntry] = [:]
        var taskKeyByComposite: [Int: TaskKey] = [:]
        var activeCounts: [Int] = Array(repeating: 0, count: RelayTransport.poolSize)
        var cooldownUntil: [ContinuousClock.Instant?] = Array(repeating: nil, count: RelayTransport.poolSize)
        var lastRecycleAt: [ContinuousClock.Instant?] = Array(repeating: nil, count: RelayTransport.poolSize)
        var recentSpeedBps: [Double] = Array(repeating: 0, count: RelayTransport.poolSize)
        var nextSlot = 0
        var nextSeq = 1
    }

    static let shared = RelayTransport()

    private static let poolSize = 4
    private static let minRecycleIntervalSec = 15
    private let callbacks: OperationQueue
    private let state = OSAllocatedUnfairLock(initialState: PoolState())

    private override init() {
        let queue = OperationQueue()
        queue.name = "getav.relay.transport"
        queue.maxConcurrentOperationCount = 1
        self.callbacks = queue
        super.init()
        var initialSessions: [URLSession] = []
        var initialSlots: [ObjectIdentifier: Int] = [:]
        for idx in 0..<Self.poolSize {
            let s = makeSession(slot: idx)
            initialSessions.append(s)
            initialSlots[ObjectIdentifier(s)] = idx
        }
        let createdSessions = initialSessions
        let createdSlots = initialSlots
        state.withLock { st in
            st.sessions = createdSessions
            st.sessionSlots = createdSlots
        }
    }

    private func makeSession(slot: Int) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = 6
        config.timeoutIntervalForRequest = 30
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let s = URLSession(configuration: config, delegate: self, delegateQueue: callbacks)
        s.sessionDescription = "relay-pool-\(slot)"
        return s
    }

    private func sessionIndex(for session: URLSession) -> Int {
        state.withLock { $0.sessionSlots[ObjectIdentifier(session)] ?? 0 }
    }

    func markSlotSlow(_ slot: Int, cooldownSeconds: Int = 20, recycle: Bool = true) {
        guard (0..<Self.poolSize).contains(slot) else { return }
        let now = ContinuousClock.now
        let until = now.advanced(by: .seconds(cooldownSeconds))
        let oldSessionToInvalidate: URLSession? = state.withLock { st in
            if st.cooldownUntil[slot].map({ $0 < until }) ?? true {
                st.cooldownUntil[slot] = until
            }
            st.recentSpeedBps[slot] = 0
            if recycle,
               st.lastRecycleAt[slot].map({ $0.duration(to: now).components.seconds >= Self.minRecycleIntervalSec }) ?? true {
                let fresh = makeSession(slot: slot)
                let old = st.sessions[slot]
                st.sessions[slot] = fresh
                st.sessionSlots[ObjectIdentifier(fresh)] = slot
                st.lastRecycleAt[slot] = now
                return old
            }
            return nil
        }
        if let old = oldSessionToInvalidate {
            old.finishTasksAndInvalidate()
            PlaybackDiag.log("SLOT_RECYCLE slot=\(slot) cooldown=\(cooldownSeconds)")
        } else {
            PlaybackDiag.log("SLOT_COOLDOWN slot=\(slot) sec=\(cooldownSeconds)")
        }
    }

    func makeTask(
        with request: URLRequest,
        owner: MediaSessionRelay,
        excludingSlots: Set<Int> = [],
        preferFastest: Bool = false
    ) -> (task: URLSessionDataTask, key: Int) {
        let now = ContinuousClock.now
        let (slot, session, seq) = state.withLock { st -> (Int, URLSession, Int) in
            var allCandidates: [Int] = []
            for offset in 0..<Self.poolSize {
                let candidate = (st.nextSlot + offset) % Self.poolSize
                if excludingSlots.contains(candidate) { continue }
                allCandidates.append(candidate)
            }
            if allCandidates.isEmpty {
                allCandidates = Array(0..<Self.poolSize)
            }
            let healthy = allCandidates.filter { idx in
                guard let until = st.cooldownUntil[idx] else { return true }
                if now >= until {
                    st.cooldownUntil[idx] = nil
                    return true
                }
                return false
            }
            let pool = healthy.isEmpty ? allCandidates : healthy
            let minActive = pool.map { st.activeCounts[$0] }.min() ?? 0
            let leastBusy = pool.filter { st.activeCounts[$0] == minActive }
            let chosen: Int
            if preferFastest {
                chosen = leastBusy.max { lhs, rhs in
                    st.recentSpeedBps[lhs] < st.recentSpeedBps[rhs]
                } ?? leastBusy[0]
            } else {
                chosen = leastBusy[0]
            }
            st.nextSlot = (chosen + 1) % Self.poolSize
            st.activeCounts[chosen] += 1
            let assignedSeq = st.nextSeq
            st.nextSeq = (st.nextSeq % 0x00FF_FFFE) + 1
            return (chosen, st.sessions[chosen], assignedSeq)
        }
        let task = session.dataTask(with: request)
        let compositeKey = (slot << 24) | (seq & 0x00FF_FFFF)
        let taskKey = TaskKey(sessionID: ObjectIdentifier(session), taskID: task.taskIdentifier)
        state.withLock { st in
            st.owners[taskKey] = OwnerEntry(relay: owner, compositeKey: compositeKey, slot: slot)
            st.taskKeyByComposite[compositeKey] = taskKey
        }
        return (task, compositeKey)
    }

    func unregister(compositeKeys: [Int]) {
        guard !compositeKeys.isEmpty else { return }
        state.withLock { st in
            for composite in compositeKeys {
                guard let taskKey = st.taskKeyByComposite.removeValue(forKey: composite) else { continue }
                if let entry = st.owners.removeValue(forKey: taskKey),
                   (0..<Self.poolSize).contains(entry.slot) {
                    st.activeCounts[entry.slot] = max(0, st.activeCounts[entry.slot] - 1)
                }
            }
        }
    }

    private func lookup(session: URLSession, taskID: Int) -> (relay: MediaSessionRelay, key: Int)? {
        let taskKey = TaskKey(sessionID: ObjectIdentifier(session), taskID: taskID)
        return state.withLock { st -> (MediaSessionRelay, Int)? in
            guard let entry = st.owners[taskKey], let relay = entry.relay else { return nil }
            return (relay, entry.compositeKey)
        }
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        _ = state.withLock { $0.sessionSlots.removeValue(forKey: ObjectIdentifier(session)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let found = lookup(session: session, taskID: task.taskIdentifier) else { return completionHandler(nil) }
        found.relay.handleRedirection(task: task, response: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let found = lookup(session: session, taskID: dataTask.taskIdentifier) else { return completionHandler(.cancel) }
        found.relay.handleResponse(key: found.key, dataTask: dataTask, response: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let found = lookup(session: session, taskID: dataTask.taskIdentifier) else {
            dataTask.cancel()
            return
        }
        found.relay.handleData(key: found.key, dataTask: dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskKey = TaskKey(sessionID: ObjectIdentifier(session), taskID: task.taskIdentifier)
        let removed = state.withLock { st -> (relay: MediaSessionRelay?, compositeKey: Int, slot: Int)? in
            guard let entry = st.owners.removeValue(forKey: taskKey) else { return nil }
            st.taskKeyByComposite.removeValue(forKey: entry.compositeKey)
            if (0..<Self.poolSize).contains(entry.slot) {
                st.activeCounts[entry.slot] = max(0, st.activeCounts[entry.slot] - 1)
            }
            return (entry.relay, entry.compositeKey, entry.slot)
        }
        guard let removed else { return }
        if let e = error as NSError?, !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) {
            markSlotSlow(removed.slot, cooldownSeconds: 15, recycle: true)
        }
        removed.relay?.handleComplete(key: removed.compositeKey, task: task, error: error)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let tx = metrics.transactionMetrics.last else { return }
        let slot = sessionIndex(for: session)
        let proto = tx.networkProtocolName ?? "-"
        let reused = tx.isReusedConnection
        let ip = tx.remoteAddress ?? "-"
        let rx = tx.countOfResponseBodyBytesReceived
        let duration = metrics.taskInterval.duration
        let ms = Int((duration * 1000).rounded())
        if (0..<Self.poolSize).contains(slot), rx >= 200_000, duration >= 0.05 {
            let bps = Double(rx) / duration
            state.withLock { st in
                let prev = st.recentSpeedBps[slot]
                st.recentSpeedBps[slot] = prev > 0 ? (prev * 0.4 + bps * 0.6) : bps
            }
        }
        let pathEnd = tx.request.url?.lastPathComponent ?? "-"
        PlaybackDiag.log("METRICS slot=\(slot) proto=\(proto) reused=\(reused) ip=\(ip) rx=\(rx) ms=\(ms) end=\(pathEnd.prefix(16))")
    }
}

/// AVPlayer reads HTTP resources from a loopback / private-LAN listener when the CDN needs
/// the page's request context or when AirPlay casts to a receiver on the same LAN.
final class MediaSessionRelay: @unchecked Sendable {
    private final class Transfer {
        let peer: NWConnection
        let remote: URL
        let isHead: Bool
        let host: String
        let cacheable: Bool
        let startedAt = ContinuousClock.now
        var response: HTTPURLResponse?
        var manifest = false
        var body = Data()
        var cacheBuffer: Data?
        var pendingBytes = 0
        var paused = false

        init(_ peer: NWConnection, remote: URL, isHead: Bool, host: String, cacheable: Bool) {
            self.peer = peer
            self.remote = remote
            self.isHead = isHead
            self.host = host
            self.cacheable = cacheable
            self.cacheBuffer = cacheable ? Data() : nil
        }
    }

    private struct CachedSegment {
        let statusCode: Int
        let contentType: String?
        let data: Data
    }

    private final class PrefetchTransfer {
        let remote: URL
        let startedAt = ContinuousClock.now
        var response: HTTPURLResponse?
        var data = Data()
        var cacheable = true
        var waiters: [NWConnection] = []
        var streamedWaiters: [NWConnection] = []
        var aborted = false
        var hedgeWork: DispatchWorkItem?
        var rescueWork: DispatchWorkItem?
        var hedgeTask: (task: URLSessionDataTask, key: Int)?
        var hedgeStartedAt: ContinuousClock.Instant?
        var hedgeAttemptCount = 0
        var hedgeResponse: HTTPURLResponse?
        var hedgeData = Data()

        var isPlayerAwaited: Bool { !waiters.isEmpty || !streamedWaiters.isEmpty }

        init(remote: URL) {
            self.remote = remote
        }
    }

    private final class ManifestRace {
        let remote: URL
        let startedAt = ContinuousClock.now
        var primarySlot: Int?
        var tasks: [Int: (task: URLSessionDataTask, body: Data, response: HTTPURLResponse?)] = [:]
        var waiters: [(peer: NWConnection, host: String, isHead: Bool)] = []
        var hedgeWork: DispatchWorkItem?
        var finished = false

        init(remote: URL) {
            self.remote = remote
        }
    }

    private static let maxCacheBytes = 48 * 1024 * 1024
    private static let maxCachedSegmentBytes = 16 * 1024 * 1024
    private static let maxWaiterSegmentBytes = 28 * 1024 * 1024
    /// 搭配 4 个独立 URLSession（独立 HTTP/3 QUIC 连接）按实测速度选槽：
    /// 限制总并发预取为 2（且后台同时至多 1 个竞速），避免 6~8 路同时拉流触发 CDN/运营商拥塞降速。
    private static let prefetchAheadCount = 2
    private static let maxConcurrentPrefetches = 2
    private static let maxConcurrentBackgroundHedges = 1
    private static let manifestHedgeDelay: TimeInterval = 1.6
    private static let prefetchHedgeDelay: TimeInterval = 3.5
    private static let stalledHedgeRescueDelay: TimeInterval = 4.0
    private static let maxHedgeAttempts = 3

    private let source: FilmSource
    private let initialResumeSeconds: Double
    private let queue = DispatchQueue(label: "getav.media-session")
    private let token = UUID().uuidString
    private var syntheticMasterRoute: String { "/\(token)/master.m3u8" }
    private var listener: NWListener?
    private var running = false
    private var starting: CheckedContinuation<URL, Error>?
    private var preferLANStart = false
    private var routes: [String: URL] = [:]
    private var names: [URL: String] = [:]
    private var playlists: Set<URL>
    private var peers: [ObjectIdentifier: NWConnection] = [:]
    private var transfers: [Int: Transfer] = [:]
    private var peerTasks: [ObjectIdentifier: (task: URLSessionTask, key: Int)] = [:]
    private var cachedManifests: [String: Data] = [:]
    private var rawManifests: [URL: (text: String, base: URL)] = [:]
    private var manifestRace: ManifestRace?
    private var manifestRaceKeys: Set<Int> = []
    private struct SegmentTimelineEntry {
        let url: URL
        let start: Double
        let end: Double
    }

    private var segmentLists: [URL: [URL]] = [:]
    private var segmentTimelines: [URL: [SegmentTimelineEntry]] = [:]
    private var segmentIndex: [URL: (playlist: URL, index: Int)] = [:]
    private var variantLabels: [URL: String] = [:]
    private var activePlaylistURL: URL?
    private var lowestEligiblePlaylistURL: URL?
    private var pendingSeekTargetURL: URL?
    private var latestSeekSequence = 0
    private var cachedSegments: [URL: CachedSegment] = [:]
    private var cacheOrder: [URL] = []
    private var cacheBytes = 0
    private var prefetchByURL: [URL: (task: URLSessionDataTask, key: Int, transfer: PrefetchTransfer)] = [:]
    private var prefetchByTaskID: [Int: PrefetchTransfer] = [:]
    private var prefetchHedgeByTaskID: [Int: PrefetchTransfer] = [:]
    private var skippedPrefetchUntil: [URL: ContinuousClock.Instant] = [:]
    private var prefetchAnchor: URL?
    private var initialPrewarmDone = false
    private var port: UInt16 = 0
    struct Failure {
        let reason: String
        var httpStatus: Int? = nil
    }
    private var lastFailure: (time: Date, failure: Failure)?
    var recentFailure: Failure? {
        queue.sync {
            guard let lastFailure, Date().timeIntervalSince(lastFailure.time) < 60 else { return nil }
            return lastFailure.failure
        }
    }
    private let uriPattern = try! NSRegularExpression(pattern: #"(?<![A-Z0-9-])URI="([^"]+)""#)
    private var webCookies: [HTTPCookie]

    init(source: FilmSource, initialResumeSeconds: Double = 0) {
        self.source = source
        self.initialResumeSeconds = initialResumeSeconds.isFinite && initialResumeSeconds > 0 ? initialResumeSeconds : 0
        webCookies = source.cookies
        playlists = source.playlists
    }

    func start(preferLAN: Bool = false) async throws -> URL {
        try await withCheckedThrowingContinuation { reply in
            queue.async { [weak self] in
                guard let self else {
                    reply.resume(throwing: CancellationError())
                    return
                }
                do {
                    let parameters = NWParameters.tcp
                    let listener = try NWListener(using: parameters)
                    self.listener = listener
                    self.running = true
                    self.starting = reply
                    self.preferLANStart = preferLAN
                    listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
                    listener.newConnectionHandler = { [weak self] peer in self?.accept(peer) }
                    listener.start(queue: self.queue)
                    // 立刻预拉首屏目标档位 manifest（自动画质模式预拉排序后的首个起播档 480p，固定画质预拉 source.url）
                    if let master = self.source.syntheticMasterPlaylist {
                        if let firstVariant = self.registerSyntheticMasterVariants(master, base: self.source.url) {
                            self.startManifestPrewarm(for: firstVariant)
                        }
                    } else {
                        self.startManifestPrewarm(for: self.source.url)
                    }
                } catch { reply.resume(throwing: error) }
            }
        }
    }

    private func registerSyntheticMasterVariants(_ masterText: String, base: URL) -> URL? {
        let rawLines = masterText.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let ordered = Self.orderMasterVariantsFastStartFirst(rawLines)
        var pendingHeight = 0
        var firstURL: URL?
        for line in ordered {
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingHeight = Self.parseResolutionHeight(line)
            } else if !line.hasPrefix("#") {
                if let resolved = URL(string: line, relativeTo: base)?.absoluteURL, source.permits(resolved) {
                    playlists.insert(resolved)
                    if pendingHeight > 0 {
                        variantLabels[resolved] = "\(pendingHeight)p"
                    }
                    if firstURL == nil {
                        firstURL = resolved
                    }
                }
                pendingHeight = 0
            }
        }
        lowestEligiblePlaylistURL = firstURL
        return firstURL
    }

    private func qualityTag(for url: URL) -> String {
        if let playlist = segmentIndex[url]?.playlist, let label = variantLabels[playlist] {
            return label
        }
        if let label = variantLabels[url] {
            return label
        }
        return "-"
    }

    func entryURL(preferLAN: Bool) -> URL? {
        queue.sync {
            guard port > 0 else { return nil }
            let host = preferLAN ? (Self.localLANIPv4() ?? "127.0.0.1") : "127.0.0.1"
            return try? makeEntryURL(host: "\(host):\(port)")
        }
    }

    private func makeEntryURL(host: String) throws -> URL {
        if source.syntheticMasterPlaylist != nil {
            guard let url = URL(string: "http://\(host)\(syntheticMasterRoute)") else { throw URLError(.badURL) }
            return url
        }
        return try localURL(source.url, host: host)
    }

    static func localLANIPv4() -> String? {
        let addresses = localLANIPv4Addresses()
        return addresses.first(where: { $0.interface == "en0" })?.ip
            ?? addresses.first(where: { $0.interface.hasPrefix("en") })?.ip
            ?? addresses.first?.ip
    }

    private static func localLANIPv4Addresses() -> [(interface: String, ip: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(first) }
        var results: [(String, String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback, let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buffer)
                    if isPrivateIPv4Bytes(sin.sin_addr.s_addr) {
                        let name = String(cString: current.pointee.ifa_name)
                        results.append((name, ip))
                    }
                }
            }
            cursor = current.pointee.ifa_next
        }
        return results
    }

    private static func isPrivateIPv4Bytes(_ addrNetworkOrder: in_addr_t) -> Bool {
        let hostOrder = UInt32(bigEndian: addrNetworkOrder)
        let b0 = (hostOrder >> 24) & 0xFF
        let b1 = (hostOrder >> 16) & 0xFF
        return b0 == 10 || (b0 == 172 && (16...31).contains(b1)) || (b0 == 192 && b1 == 168)
    }

    private static func isAllowedIPv4(_ bytes: Data) -> Bool {
        guard bytes.count == 4 else { return false }
        let b0 = bytes[bytes.startIndex]
        let b1 = bytes[bytes.startIndex + 1]
        return b0 == 127 || b0 == 10 || (b0 == 172 && (16...31).contains(b1)) ||
            (b0 == 192 && b1 == 168) || (b0 == 169 && b1 == 254)
    }

    private static func isAllowedPeer(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let v4):
            return isAllowedIPv4(v4.rawValue)
        case .ipv6(let v6):
            let raw = v6.rawValue
            guard raw.count == 16 else { return false }
            let isLoopback = raw.prefix(15).allSatisfy { $0 == 0 } && raw[15] == 1
            let isLinkLocal = raw[0] == 0xFE && (raw[1] & 0xC0) == 0x80
            let isUniqueLocal = (raw[0] & 0xFE) == 0xFC
            let isMappedV4 = raw.prefix(10).allSatisfy { $0 == 0 } && raw[10] == 0xFF && raw[11] == 0xFF &&
                isAllowedIPv4(Data(raw.suffix(4)))
            return isLoopback || isLinkLocal || isUniqueLocal || isMappedV4
        default:
            return false
        }
    }

    private func isAllowedHost(_ host: String) -> Bool {
        if host == "127.0.0.1:\(port)" || host == "[::1]:\(port)" { return true }
        return Self.localLANIPv4Addresses().contains { "\($0.ip):\(port)" == host }
    }

    func updateWebCookies(_ cookies: [HTTPCookie]) {
        let fresh = FilmSource.sessionCookies(cookies, for: source.origins)
        queue.async {
            self.webCookies = fresh
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        guard let reply = starting else { return }
        switch state {
        case .ready:
            starting = nil
            guard let number = listener?.port?.rawValue else { return reply.resume(throwing: URLError(.cannotConnectToHost)) }
            port = number
            let host = preferLANStart ? (Self.localLANIPv4() ?? "127.0.0.1") : "127.0.0.1"
            do { reply.resume(returning: try makeEntryURL(host: "\(host):\(port)")) } catch { reply.resume(throwing: error) }
        case .failed(let error):
            starting = nil
            reply.resume(throwing: error)
        case .cancelled:
            starting = nil
            reply.resume(throwing: CancellationError())
        default: break
        }
    }

    func stop() {
        queue.async {
            self.running = false
            self.starting?.resume(throwing: CancellationError())
            self.starting = nil
            self.listener?.cancel()
            var taskKeys: [Int] = []
            if let race = self.manifestRace {
                race.finished = true
                race.hedgeWork?.cancel()
                race.hedgeWork = nil
                for (k, entry) in race.tasks {
                    taskKeys.append(k)
                    entry.task.cancel()
                }
                race.tasks.removeAll()
                race.waiters.removeAll()
                self.manifestRace = nil
            }
            self.manifestRaceKeys.removeAll()
            self.skippedPrefetchUntil.removeAll()
            for entry in self.prefetchByURL.values {
                entry.transfer.hedgeWork?.cancel()
                entry.transfer.hedgeWork = nil
                entry.transfer.rescueWork?.cancel()
                entry.transfer.rescueWork = nil
                if let hedge = entry.transfer.hedgeTask {
                    taskKeys.append(hedge.key)
                    hedge.task.cancel()
                    entry.transfer.hedgeTask = nil
                }
                taskKeys.append(entry.key)
                entry.task.cancel()
            }
            for item in self.peerTasks.values {
                taskKeys.append(item.key)
                item.task.cancel()
            }
            RelayTransport.shared.unregister(compositeKeys: taskKeys)
            self.prefetchByURL.removeAll()
            self.prefetchByTaskID.removeAll()
            self.prefetchHedgeByTaskID.removeAll()
            self.prefetchAnchor = nil
            self.cachedManifests.removeAll()
            self.rawManifests.removeAll()
            self.cachedSegments.removeAll()
            self.cacheOrder.removeAll()
            self.cacheBytes = 0
            self.segmentLists.removeAll()
            self.segmentTimelines.removeAll()
            self.segmentIndex.removeAll()
            self.variantLabels.removeAll()
            self.activePlaylistURL = nil
            self.lowestEligiblePlaylistURL = nil
            self.pendingSeekTargetURL = nil
            self.latestSeekSequence = 0
            self.peers.values.forEach { $0.cancel() }
            self.peers.removeAll()
            self.peerTasks.removeAll()
            self.transfers.removeAll()
        }
    }

    private func localURL(_ remote: URL, host: String) throws -> URL {
        guard source.permits(remote) else { throw URLError(.unsupportedURL) }
        let route: String
        if let existing = names[remote] { route = existing }
        else {
            guard routes.count < 65536 else { throw URLError(.dataLengthExceedsMaximum) }
            let ext = playlists.contains(remote) ? "m3u8" : remote.pathExtension
            let suffix = !ext.isEmpty && ext.count <= 8 && ext.allSatisfy { $0.isLetter || $0.isNumber } ? "." + ext : ""
            route = "/\(token)/\(routes.count)\(suffix)"
            names[remote] = route
            routes[route] = remote
        }
        guard let url = URL(string: "http://\(host)\(route)") else { throw URLError(.badURL) }
        return url
    }

    private func accept(_ peer: NWConnection) {
        guard peers.count < 64, Self.isAllowedPeer(peer.endpoint) else { return peer.cancel() }
        let id = ObjectIdentifier(peer)
        peers[id] = peer
        peer.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.peers.removeValue(forKey: id)
                if let item = self?.peerTasks.removeValue(forKey: id) {
                    item.task.cancel()
                }
                self?.detachPeerFromPrefetches(peer)
            default: break
            }
        }
        peer.start(queue: queue)
        receive(peer, prefix: Data())
    }

    private func receive(_ peer: NWConnection, prefix: Data) {
        peer.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self, let data, error == nil else { return peer.cancel() }
            let header = prefix + data
            guard header.count <= 16384 else { return peer.cancel() }
            if let end = header.range(of: Data([13, 10, 13, 10])),
               let text = String(data: header[..<end.lowerBound], encoding: .utf8) {
                self.request(peer, header: text)
            } else if !done { self.receive(peer, prefix: header) }
            else { peer.cancel() }
        }
    }

    private func request(_ peer: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3, ["GET", "HEAD"].contains(String(first[0])) else { return fail(peer, 404) }
        let method = String(first[0])
        let rawTarget = String(first[1])
        let pathTarget = URL(string: rawTarget)?.path ?? rawTarget
        var fields = [String: String]()
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                fields[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let requestHost = fields["host"], isAllowedHost(requestHost) else { return fail(peer, 403) }

        // 合成 ABR 主播放列表：零网络延迟直出多清晰度清单，交由 AVPlayer 自动按网速自适应切档
        if (rawTarget == syntheticMasterRoute || pathTarget == syntheticMasterRoute),
           let masterText = source.syntheticMasterPlaylist {
            guard let body = try? rewrite(masterText, base: source.url, host: requestHost) else {
                return fail(peer, 502)
            }
            sendHeaders(peer, code: 200, fields: [
                "Content-Type": "application/vnd.apple.mpegurl",
                "Content-Length": String(body.count)
            ])
            if method != "HEAD" {
                peer.send(content: body, completion: .idempotent)
            }
            finish(peer)
            return
        }

        guard running, let remote = routes[rawTarget] ?? routes[pathTarget] else { return fail(peer, 404) }
        let isManifest = playlists.contains(remote) || remote.pathExtension.lowercased() == "m3u8"
        let range = isManifest ? nil : fields["range"]

        // 命中已缓存的重写后播放列表，或在途 manifest 预拉/竞速，彻底消除重复下载与长尾等待
        if isManifest {
            let manifestKey = "\(requestHost)|\(remote.absoluteString)"
            if let cachedBody = cachedManifests[manifestKey] {
                PlaybackDiag.log("RELAY_REQ \(method) MANIFEST_CACHE_HIT bytes=\(cachedBody.count)")
                sendHeaders(peer, code: 200, fields: [
                    "Content-Type": "application/vnd.apple.mpegurl",
                    "Content-Length": String(cachedBody.count)
                ])
                if method != "HEAD" {
                    peer.send(content: cachedBody, completion: .idempotent)
                }
                finish(peer)
                return
            }
            if let raw = rawManifests[remote] {
                if let body = try? rewrite(raw.text, base: raw.base, host: requestHost) {
                    if raw.text.contains("#EXT-X-ENDLIST") {
                        cachedManifests[manifestKey] = body
                    }
                    PlaybackDiag.log("RELAY_REQ \(method) MANIFEST_PREWARM_HIT bytes=\(body.count)")
                    sendHeaders(peer, code: 200, fields: [
                        "Content-Type": "application/vnd.apple.mpegurl",
                        "Content-Length": String(body.count)
                    ])
                    if method != "HEAD" {
                        peer.send(content: body, completion: .idempotent)
                    }
                    finish(peer)
                    return
                }
            }
            if let race = manifestRace, !race.finished, race.remote == remote {
                PlaybackDiag.log("RELAY_REQ \(method) MANIFEST_RACE_ATTACH tasks=\(race.tasks.count)")
                race.waiters.append((peer, requestHost, method == "HEAD"))
                return
            }
            if let diskText = VideoDiskCache.shared.readManifest(for: remote),
               let body = try? rewrite(diskText, base: remote, host: requestHost) {
                rawManifests[remote] = (diskText, remote)
                if diskText.contains("#EXT-X-ENDLIST") {
                    cachedManifests[manifestKey] = body
                }
                PlaybackDiag.log("RELAY_REQ \(method) q=\(qualityTag(for: remote)) MANIFEST_DISK_HIT bytes=\(body.count)")
                sendHeaders(peer, code: 200, fields: [
                    "Content-Type": "application/vnd.apple.mpegurl",
                    "Content-Length": String(body.count)
                ])
                if method != "HEAD" {
                    peer.send(content: body, completion: .idempotent)
                }
                finish(peer)
                return
            }
            if manifestRace == nil && source.permits(remote) {
                startManifestPrewarm(for: remote)
                if let race = manifestRace, !race.finished, race.remote == remote {
                    PlaybackDiag.log("RELAY_REQ \(method) q=\(qualityTag(for: remote)) MANIFEST_RACE_ATTACH tasks=\(race.tasks.count)")
                    race.waiters.append((peer, requestHost, method == "HEAD"))
                    return
                }
            }
        }

        let segIdx = segmentIndex[remote]?.index ?? -1
        let qTag = qualityTag(for: remote)

        if !isManifest && method == "GET" && range == nil {
            if let loc = segmentIndex[remote] {
                activePlaylistURL = loc.playlist
            }
            if pendingSeekTargetURL == remote {
                pendingSeekTargetURL = nil
            }
            if let cached = readCachedSegment(for: remote) {
                PlaybackDiag.log("RELAY_REQ \(method) q=\(qTag) seg=\(segIdx) CACHE_HIT bytes=\(cached.data.count)")
                var responseFields = ["Content-Length": String(cached.data.count)]
                if let contentType = cached.contentType, !contentType.isEmpty {
                    responseFields["Content-Type"] = contentType
                }
                sendHeaders(peer, code: cached.statusCode, fields: responseFields)
                peer.send(content: cached.data, completion: .idempotent)
                finish(peer)
                if segmentIndex[remote] != nil {
                    prefetchAnchor = remote
                    schedulePrefetch(after: remote)
                }
                return
            }
            if VideoDiskCache.shared.containsSegment(for: remote) {
                VideoDiskCache.shared.readSegmentAsync(for: remote) { [weak self] entry in
                    guard let self else { return peer.cancel() }
                    self.queue.async {
                        guard self.running, self.peers[ObjectIdentifier(peer)] != nil else { return }
                        if let entry {
                            PlaybackDiag.log("RELAY_REQ \(method) q=\(qTag) seg=\(segIdx) DISK_CACHE_HIT bytes=\(entry.data.count)")
                            let cached = CachedSegment(
                                statusCode: entry.statusCode,
                                contentType: entry.contentType,
                                data: entry.data
                            )
                            self.storeCachedSegment(cached, for: remote, writeDisk: false)
                            var responseFields = ["Content-Length": String(entry.data.count)]
                            if let contentType = entry.contentType, !contentType.isEmpty {
                                responseFields["Content-Type"] = contentType
                            }
                            self.sendHeaders(peer, code: entry.statusCode, fields: responseFields)
                            peer.send(content: entry.data, completion: .idempotent)
                            self.finish(peer)
                            if let loc = self.segmentIndex[remote] {
                                self.activePlaylistURL = loc.playlist
                                self.prefetchAnchor = remote
                                self.schedulePrefetch(after: remote)
                            }
                            return
                        }
                        self.startSegmentOrUpstream(peer: peer, remote: remote, method: method, range: range,
                                                    isManifest: isManifest, requestHost: requestHost, segIdx: segIdx, qTag: qTag)
                    }
                }
                return
            }
            if let inFlight = prefetchByURL[remote], !inFlight.transfer.aborted {
                promoteInFlightPrefetch(inFlight, to: peer, remote: remote, method: method, segIdx: segIdx, qTag: qTag)
                return
            }
            if segmentIndex[remote] != nil, source.permits(remote) {
                // 未命中缓存的媒体分片直连请求统一走 PrefetchTransfer 管道，自动获得 1.8s 异槽竞速与 4.0s 二次救援
                startSinglePrefetch(for: remote, priority: URLSessionTask.highPriority, allowHedge: false, preferFastest: true)
                if let inFlight = prefetchByURL[remote], !inFlight.transfer.aborted {
                    promoteInFlightPrefetch(inFlight, to: peer, remote: remote, method: method, segIdx: segIdx, qTag: qTag)
                    return
                }
            }
        }

        startUpstreamTransfer(peer: peer, remote: remote, method: method, range: range,
                              isManifest: isManifest, requestHost: requestHost, segIdx: segIdx)
    }

    private func startSegmentOrUpstream(peer: NWConnection, remote: URL, method: String, range: String?,
                                        isManifest: Bool, requestHost: String, segIdx: Int, qTag: String) {
        if !isManifest && method == "GET" && range == nil && segmentIndex[remote] != nil && source.permits(remote) {
            if let inFlight = prefetchByURL[remote], !inFlight.transfer.aborted {
                promoteInFlightPrefetch(inFlight, to: peer, remote: remote, method: method, segIdx: segIdx, qTag: qTag)
                return
            }
            startSinglePrefetch(for: remote, priority: URLSessionTask.highPriority, allowHedge: false, preferFastest: true)
            if let inFlight = prefetchByURL[remote], !inFlight.transfer.aborted {
                promoteInFlightPrefetch(inFlight, to: peer, remote: remote, method: method, segIdx: segIdx, qTag: qTag)
                return
            }
        }
        startUpstreamTransfer(peer: peer, remote: remote, method: method, range: range,
                              isManifest: isManifest, requestHost: requestHost, segIdx: segIdx)
    }

    private func promoteInFlightPrefetch(
        _ inFlight: (task: URLSessionDataTask, key: Int, transfer: PrefetchTransfer),
        to peer: NWConnection,
        remote: URL,
        method: String,
        segIdx: Int,
        qTag: String
    ) {
        let primarySlot = inFlight.key >> 24
        let transfer = inFlight.transfer
        PlaybackDiag.log("RELAY_REQ \(method) q=\(qTag) seg=\(segIdx) PREFETCH_PROMOTE hasResp=\(transfer.response != nil) buffered=\(transfer.data.count) hasHedge=\(transfer.hedgeTask != nil)")
        inFlight.task.priority = URLSessionTask.highPriority
        if let http = transfer.response, (200..<300).contains(http.statusCode) {
            // 保留进行中的竞速备份（不再取消）：若主槽卡死、快槽先完成会无缝续传剩余字节
            sendPrefetchHeaders(to: peer, response: http)
            if !transfer.data.isEmpty {
                peer.send(content: transfer.data, completion: .idempotent)
            }
            transfer.streamedWaiters.append(peer)
            if let existingHedge = transfer.hedgeTask {
                let hedgeElapsedSec = transfer.hedgeStartedAt.map { Double(PlaybackDiag.elapsedMs(since: $0)) / 1000.0 } ?? 0
                if hedgeElapsedSec >= Self.stalledHedgeRescueDelay && !isHedgeProgressingFast(transfer) {
                    escalateStalledHedge(for: transfer, primarySlot: primarySlot, stalledHedgeKey: existingHedge.key)
                } else {
                    let remaining = max(0.5, Self.stalledHedgeRescueDelay - hedgeElapsedSec)
                    armStalledHedgeWatchdog(for: transfer, primarySlot: primarySlot, hedgeKey: existingHedge.key, delay: remaining)
                }
            } else {
                transfer.hedgeWork?.cancel()
                transfer.hedgeWork = nil
                let elapsedSec = Double(PlaybackDiag.elapsedMs(since: transfer.startedAt)) / 1000.0
                if elapsedSec >= 3.0 && shouldLaunchPrefetchHedge(for: transfer) {
                    launchPrefetchHedge(for: transfer, primarySlot: primarySlot, excludingSlots: [primarySlot], label: "PREFETCH_STREAM_RESCUE")
                } else {
                    armPrefetchHedge(for: transfer, primarySlot: primarySlot, delay: 2.0, label: "PREFETCH_STREAM_HEDGE")
                }
            }
        } else {
            // 尚未收到响应头，保留/加速竞速兜底（1.8s 未出头即在最快空闲槽起竞速）
            transfer.waiters.append(peer)
            if let existingHedge = transfer.hedgeTask {
                let hedgeElapsedSec = transfer.hedgeStartedAt.map { Double(PlaybackDiag.elapsedMs(since: $0)) / 1000.0 } ?? 0
                let remaining = max(0.5, Self.stalledHedgeRescueDelay - hedgeElapsedSec)
                armStalledHedgeWatchdog(for: transfer, primarySlot: primarySlot, hedgeKey: existingHedge.key, delay: remaining)
            } else {
                transfer.hedgeWork?.cancel()
                transfer.hedgeWork = nil
                armPrefetchHedge(for: transfer, primarySlot: primarySlot, delay: 1.8, label: "PREFETCH_URGENT_HEDGE")
            }
        }
        if let loc = segmentIndex[remote] {
            activePlaylistURL = loc.playlist
            prefetchAnchor = remote
            schedulePrefetch(after: remote)
        }
    }

    private func startUpstreamTransfer(peer: NWConnection, remote: URL, method: String, range: String?,
                                       isManifest: Bool, requestHost: String, segIdx: Int) {
        PlaybackDiag.log("RELAY_REQ \(method) manifest=\(isManifest) seg=\(segIdx) range=\(range ?? "none") activeTransfers=\(transfers.count) activePrefetches=\(prefetchByURL.count)")
        let request = source.request(remote, method: method, range: range, allowGzip: isManifest, cookies: webCookies)
        let (task, key) = RelayTransport.shared.makeTask(with: request, owner: self, preferFastest: true)
        task.priority = URLSessionTask.highPriority
        let cacheable = !isManifest && method == "GET" && range == nil
        transfers[key] = Transfer(peer, remote: remote, isHead: method == "HEAD", host: requestHost, cacheable: cacheable)
        peerTasks[ObjectIdentifier(peer)] = (task, key)
        task.resume()

        // 严格仅对已知媒体分片更新预取锚点，绝不被 AES-128 密钥请求（seg=-1）覆盖
        if !isManifest && method == "GET", segmentIndex[remote] != nil {
            prefetchAnchor = remote
            schedulePrefetch(after: remote)
        }
    }

    private func sendPrefetchHeaders(to peer: NWConnection, response: HTTPURLResponse) {
        var fields = [String: String]()
        for name in ["Content-Type", "Accept-Ranges", "Content-Range"] {
            fields[name] = response.value(forHTTPHeaderField: name)
        }
        if response.value(forHTTPHeaderField: "Content-Encoding") == nil {
            fields["Content-Length"] = response.value(forHTTPHeaderField: "Content-Length")
        }
        sendHeaders(peer, code: response.statusCode, fields: fields)
    }

    private func detachPeerFromPrefetches(_ peer: NWConnection) {
        let targetID = ObjectIdentifier(peer)
        if let race = manifestRace {
            race.waiters.removeAll { ObjectIdentifier($0.peer) == targetID }
        }
        for entry in prefetchByURL.values {
            entry.transfer.waiters.removeAll { ObjectIdentifier($0) == targetID }
            entry.transfer.streamedWaiters.removeAll { ObjectIdentifier($0) == targetID }
        }
    }

    private func startManifestPrewarm(for remote: URL) {
        guard running, manifestRace == nil, rawManifests[remote] == nil, source.permits(remote) else { return }
        if let diskText = VideoDiskCache.shared.readManifest(for: remote) {
            rawManifests[remote] = (diskText, remote)
            PlaybackDiag.log("MANIFEST_DISK_HIT q=\(qualityTag(for: remote)) bytes=\(diskText.utf8.count)")
            prewarmInitialPlaybackWindow(from: diskText, base: remote)
            return
        }
        let race = ManifestRace(remote: remote)
        manifestRace = race
        launchManifestAttempt(on: race, label: "primary", excludingSlot: nil)
        let hedge = DispatchWorkItem { [weak self, weak race] in
            guard let self, let race, self.running, !race.finished else { return }
            self.launchManifestAttempt(on: race, label: "hedge", excludingSlot: race.primarySlot)
        }
        race.hedgeWork = hedge
        queue.asyncAfter(deadline: .now() + Self.manifestHedgeDelay, execute: hedge)
    }

    private func launchManifestAttempt(on race: ManifestRace, label: String, excludingSlot: Int?) {
        let req = source.request(race.remote, method: "GET", range: nil, allowGzip: true, cookies: webCookies)
        let excluded: Set<Int> = excludingSlot.map { [$0] } ?? []
        let (task, key) = RelayTransport.shared.makeTask(with: req, owner: self, excludingSlots: excluded, preferFastest: true)
        task.priority = URLSessionTask.highPriority
        let slot = key >> 24
        if race.primarySlot == nil {
            race.primarySlot = slot
        }
        race.tasks[key] = (task, Data(), nil)
        manifestRaceKeys.insert(key)
        PlaybackDiag.log("MANIFEST_PREWARM_\(label.uppercased()) q=\(qualityTag(for: race.remote)) slot=\(slot)")
        task.resume()
    }

    /// 解析 manifest 中的 AES-128 密钥和各分片时长，按 initialResumeSeconds 提前预热目标位置附近未缓存分片与密钥。
    private func prewarmInitialPlaybackWindow(from text: String, base: URL) {
        guard !initialPrewarmDone else { return }
        initialPrewarmDone = true
        var keyURL: URL?
        var segments: [(url: URL, duration: Double)] = []
        var pendingDuration = 6.0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-KEY:"), keyURL == nil,
               let match = uriPattern.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)),
               let uriRange = Range(match.range(at: 1), in: line),
               let resolved = URL(string: String(line[uriRange]), relativeTo: base)?.absoluteURL,
               source.permits(resolved) {
                keyURL = resolved
            } else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                pendingDuration = Double(value.trimmingCharacters(in: .whitespaces)) ?? 6.0
            } else if !line.hasPrefix("#") {
                if let resolved = URL(string: line, relativeTo: base)?.absoluteURL, source.permits(resolved) {
                    segments.append((resolved, pendingDuration > 0 ? pendingDuration : 6.0))
                }
                pendingDuration = 6.0
            }
        }
        guard !segments.isEmpty else { return }
        let urls = segments.map(\.url)
        segmentLists[base] = urls
        var timeline: [SegmentTimelineEntry] = []
        timeline.reserveCapacity(segments.count)
        var cursor = 0.0
        for (idx, seg) in segments.enumerated() {
            let nextEnd = cursor + seg.duration
            timeline.append(SegmentTimelineEntry(url: seg.url, start: cursor, end: nextEnd))
            segmentIndex[seg.url] = (playlist: base, index: idx)
            cursor = nextEnd
        }
        segmentTimelines[base] = timeline
        if activePlaylistURL == nil {
            activePlaylistURL = base
        }
        var targetIndex = 0
        if initialResumeSeconds > 0.5, let found = locateSegment(in: base, at: initialResumeSeconds) {
            targetIndex = found.index
        }
        PlaybackDiag.log("PREWARM_WINDOW resume=\(Int(initialResumeSeconds)) targetSeg=\(targetIndex) hasKey=\(keyURL != nil)")
        let targetURL = urls[targetIndex]
        prefetchAnchor = targetURL
        let scanEnd = min(urls.count, targetIndex + 6)
        var started = 0
        for idx in targetIndex..<scanEnd where started < 2 {
            let candidate = urls[idx]
            if cachedSegments[candidate] != nil || VideoDiskCache.shared.containsSegment(for: candidate) {
                continue
            }
            let isFirst = started == 0
            let priority = isFirst ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
            // 首片优先复用最快热连接（如刚下完 manifest 的 slot），随后再拉密钥与下一片
            startSinglePrefetch(for: candidate, priority: priority, allowHedge: true, preferFastest: isFirst)
            if isFirst, let keyURL {
                startSinglePrefetch(for: keyURL, priority: URLSessionTask.highPriority, allowHedge: false, preferFastest: false)
            }
            started += 1
        }
        if started == 0, let keyURL {
            startSinglePrefetch(for: keyURL, priority: URLSessionTask.highPriority, allowHedge: false, preferFastest: false)
        }
    }

    private var hasActivePlayerWaiter: Bool {
        if let pending = pendingSeekTargetURL, prefetchByURL[pending] != nil {
            return true
        }
        if prefetchByURL.values.contains(where: { $0.transfer.isPlayerAwaited }) {
            return true
        }
        return transfers.values.contains { !$0.manifest && !$0.isHead }
    }

    /// 评估慢片是否值得在异槽发起竞速：若主任务已下载 >= 55% 且均速 >= 550 KB/s，则不重复浪费流量。
    private func shouldLaunchPrefetchHedge(for transfer: PrefetchTransfer) -> Bool {
        guard let response = transfer.response else { return true }
        let elapsedSec = max(0.1, Double(PlaybackDiag.elapsedMs(since: transfer.startedAt)) / 1000.0)
        let received = transfer.data.count
        let speedBps = Double(received) / elapsedSec
        if let total = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init), total > 0 {
            let progress = Double(received) / Double(total)
            if progress >= 0.55 && speedBps >= 550_000 {
                return false
            }
            return true
        }
        return speedBps < 700_000
    }

    private func isHedgeProgressingFast(_ transfer: PrefetchTransfer) -> Bool {
        guard let response = transfer.hedgeResponse, let startedAt = transfer.hedgeStartedAt else { return false }
        let elapsedSec = max(0.1, Double(PlaybackDiag.elapsedMs(since: startedAt)) / 1000.0)
        let received = transfer.hedgeData.count
        let speedBps = Double(received) / elapsedSec
        if received >= 1_000_000 { return true }
        if let total = response.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init), total > 0 {
            let progress = Double(received) / Double(total)
            if progress >= 0.40 { return true }
            return progress >= 0.20 && speedBps >= 200_000
        }
        return speedBps >= 250_000
    }

    private func launchPrefetchHedge(for transfer: PrefetchTransfer, primarySlot: Int, excludingSlots: Set<Int>, label: String) {
        guard running, !transfer.aborted, transfer.hedgeTask == nil,
              prefetchByURL[transfer.remote]?.transfer === transfer else { return }
        let isUrgent = transfer.isPlayerAwaited
        if !isUrgent && (hasActivePlayerWaiter || prefetchHedgeByTaskID.count >= Self.maxConcurrentBackgroundHedges) {
            return
        }
        transfer.hedgeResponse = nil
        transfer.hedgeData.removeAll(keepingCapacity: false)
        let hReq = source.request(transfer.remote, method: "GET", range: nil, allowGzip: false, cookies: webCookies)
        let (hTask, hKey) = RelayTransport.shared.makeTask(with: hReq, owner: self, excludingSlots: excludingSlots, preferFastest: isUrgent)
        hTask.priority = URLSessionTask.highPriority
        transfer.hedgeTask = (hTask, hKey)
        transfer.hedgeStartedAt = .now
        transfer.hedgeAttemptCount += 1
        prefetchHedgeByTaskID[hKey] = transfer
        PlaybackDiag.log("\(label) seg=\(segmentIndex[transfer.remote]?.index ?? -1) slot=\(hKey >> 24) vs=\(primarySlot) attempt=\(transfer.hedgeAttemptCount)")
        hTask.resume()
        if isUrgent && transfer.hedgeAttemptCount < Self.maxHedgeAttempts {
            armStalledHedgeWatchdog(for: transfer, primarySlot: primarySlot, hedgeKey: hKey, delay: Self.stalledHedgeRescueDelay)
        }
    }

    private func armStalledHedgeWatchdog(for transfer: PrefetchTransfer, primarySlot: Int, hedgeKey: Int, delay: TimeInterval) {
        transfer.rescueWork?.cancel()
        let work = DispatchWorkItem { [weak self, weak transfer] in
            guard let self, let transfer else { return }
            transfer.rescueWork = nil
            guard self.running, !transfer.aborted, transfer.isPlayerAwaited,
                  transfer.hedgeTask?.key == hedgeKey,
                  transfer.hedgeAttemptCount < Self.maxHedgeAttempts,
                  self.prefetchByURL[transfer.remote]?.transfer === transfer else { return }
            guard !self.isHedgeProgressingFast(transfer) else { return }
            self.escalateStalledHedge(for: transfer, primarySlot: primarySlot, stalledHedgeKey: hedgeKey)
        }
        transfer.rescueWork = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func escalateStalledHedge(for transfer: PrefetchTransfer, primarySlot: Int, stalledHedgeKey: Int) {
        guard running, !transfer.aborted, transfer.isPlayerAwaited,
              transfer.hedgeAttemptCount < Self.maxHedgeAttempts,
              let oldHedge = transfer.hedgeTask, oldHedge.key == stalledHedgeKey else { return }
        let oldSlot = oldHedge.key >> 24
        prefetchHedgeByTaskID.removeValue(forKey: oldHedge.key)
        RelayTransport.shared.unregister(compositeKeys: [oldHedge.key])
        oldHedge.task.cancel()
        transfer.hedgeTask = nil
        transfer.rescueWork?.cancel()
        transfer.rescueWork = nil
        RelayTransport.shared.markSlotSlow(oldSlot, cooldownSeconds: 20)
        // 先取消慢竞速再切到最快空闲健康槽，保证总并发不叠加膨胀
        launchPrefetchHedge(for: transfer, primarySlot: primarySlot, excludingSlots: [primarySlot, oldSlot], label: "PREFETCH_RESCUE_ESCALATE")
    }

    private func armPrefetchHedge(for transfer: PrefetchTransfer, primarySlot: Int, delay: TimeInterval, label: String) {
        transfer.hedgeWork?.cancel()
        let hedgeWork = DispatchWorkItem { [weak self, weak transfer] in
            guard let self, let transfer else { return }
            // 无论是否跳过都立即清空 hedgeWork，防止后续降速时无法再次触发救援
            transfer.hedgeWork = nil
            guard self.running, !transfer.aborted,
                  transfer.hedgeTask == nil,
                  self.prefetchByURL[transfer.remote]?.transfer === transfer else { return }
            guard self.shouldLaunchPrefetchHedge(for: transfer) else {
                PlaybackDiag.log("PREFETCH_HEDGE_SKIP seg=\(self.segmentIndex[transfer.remote]?.index ?? -1) bytes=\(transfer.data.count) ms=\(PlaybackDiag.elapsedMs(since: transfer.startedAt))")
                return
            }
            self.launchPrefetchHedge(for: transfer, primarySlot: primarySlot, excludingSlots: [primarySlot], label: label)
        }
        transfer.hedgeWork = hedgeWork
        queue.asyncAfter(deadline: .now() + delay, execute: hedgeWork)
    }

    /// 按每份媒体播放列表的真实 #EXTINF 累计时间做二分查找（O(log n)）定位目标分片。
    private func locateSegment(in playlist: URL, at seconds: Double) -> (index: Int, entry: SegmentTimelineEntry)? {
        guard let timeline = segmentTimelines[playlist], !timeline.isEmpty else { return nil }
        if seconds <= 0 { return (0, timeline[0]) }
        if seconds >= timeline[timeline.count - 1].end {
            return (timeline.count - 1, timeline[timeline.count - 1])
        }
        var low = 0
        var high = timeline.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let item = timeline[mid]
            if seconds < item.start {
                high = mid - 1
            } else if seconds >= item.end {
                low = mid + 1
            } else {
                return (mid, item)
            }
        }
        let clamped = min(max(low, 0), timeline.count - 1)
        return (clamped, timeline[clamped])
    }

    /// 用户主动快进/快退/拖动进度时，与 AVPlayer.seek 并行通知中继：
    /// 立刻清理旧位置无效预取，按时间索引定位目标分片并优先复用内存/磁盘/在途任务或启动带竞速的高优预热。
    func prepareForSeek(to seconds: Double, sequence: Int, preferFastStartVariant: Bool = false) {
        queue.async { [weak self] in
            guard let self, self.running, seconds.isFinite, sequence >= self.latestSeekSequence else { return }
            self.latestSeekSequence = sequence
            let preferredPlaylist: URL?
            if preferFastStartVariant,
               let fast = self.lowestEligiblePlaylistURL,
               self.segmentTimelines[fast] != nil {
                preferredPlaylist = fast
            } else {
                preferredPlaylist = self.activePlaylistURL
                    ?? self.prefetchAnchor.flatMap({ self.segmentIndex[$0]?.playlist })
                    ?? self.segmentTimelines.keys.first
            }
            guard let playlist = preferredPlaylist,
                  let located = self.locateSegment(in: playlist, at: seconds) else { return }
            let targetURL = located.entry.url
            let targetIndex = located.index
            let qTag = self.qualityTag(for: playlist)

            // 标记当前有效 Seek 目标，防止后续 schedulePrefetch / 异步回调将其当成过期任务误取消
            self.pendingSeekTargetURL = targetURL
            self.cancelStalePrefetches(around: targetURL, keepCurrent: true)
            self.prefetchAnchor = targetURL

            if self.cachedSegments[targetURL] != nil {
                PlaybackDiag.log("SEEK_PREWARM seq=\(sequence) q=\(qTag) seg=\(targetIndex) hit=ram")
                self.schedulePrefetch(after: targetURL, keepCurrent: true)
                return
            }
            if VideoDiskCache.shared.containsSegment(for: targetURL) {
                PlaybackDiag.log("SEEK_PREWARM seq=\(sequence) q=\(qTag) seg=\(targetIndex) hit=disk")
                VideoDiskCache.shared.readSegmentAsync(for: targetURL) { [weak self] entry in
                    guard let self, let entry else { return }
                    self.queue.async {
                        guard self.running, self.latestSeekSequence == sequence else { return }
                        let cached = CachedSegment(
                            statusCode: entry.statusCode,
                            contentType: entry.contentType,
                            data: entry.data
                        )
                        self.storeCachedSegment(cached, for: targetURL, writeDisk: false)
                    }
                }
                self.schedulePrefetch(after: targetURL, keepCurrent: true)
                return
            }
            if let inFlight = self.prefetchByURL[targetURL], !inFlight.transfer.aborted {
                inFlight.task.priority = URLSessionTask.highPriority
                PlaybackDiag.log("SEEK_PREWARM seq=\(sequence) q=\(qTag) seg=\(targetIndex) hit=inflight")
                self.schedulePrefetch(after: targetURL, keepCurrent: true)
                return
            }
            if self.shouldSkipPrefetch(for: targetURL) {
                PlaybackDiag.log("SEEK_PREWARM seq=\(sequence) q=\(qTag) seg=\(targetIndex) hit=skipped")
                self.schedulePrefetch(after: targetURL, keepCurrent: true)
                return
            }
            PlaybackDiag.log("SEEK_PREWARM seq=\(sequence) q=\(qTag) seg=\(targetIndex) hit=miss")
            self.startSinglePrefetch(
                for: targetURL,
                priority: URLSessionTask.highPriority,
                allowHedge: true,
                preferFastest: true,
                hedgeDelay: 1.8
            )
            self.schedulePrefetch(after: targetURL, keepCurrent: true)
        }
    }

    private func startSinglePrefetch(
        for targetURL: URL,
        priority: Float,
        allowHedge: Bool,
        preferFastest: Bool = false,
        hedgeDelay: TimeInterval? = nil
    ) {
        guard running,
              cachedSegments[targetURL] == nil,
              !VideoDiskCache.shared.containsSegment(for: targetURL),
              prefetchByURL[targetURL] == nil,
              source.permits(targetURL) else { return }
        let req = source.request(targetURL, method: "GET", range: nil, allowGzip: false, cookies: webCookies)
        let (task, key) = RelayTransport.shared.makeTask(with: req, owner: self, preferFastest: preferFastest)
        task.priority = priority
        let transfer = PrefetchTransfer(remote: targetURL)
        prefetchByURL[targetURL] = (task, key, transfer)
        prefetchByTaskID[key] = transfer
        let primarySlot = key >> 24
        if allowHedge {
            armPrefetchHedge(for: transfer, primarySlot: primarySlot, delay: hedgeDelay ?? Self.prefetchHedgeDelay, label: "PREFETCH_HEDGE")
        }
        PlaybackDiag.log("PREFETCH_START q=\(qualityTag(for: targetURL)) seg=\(segmentIndex[targetURL]?.index ?? -1) slot=\(primarySlot)")
        task.resume()
    }

    private func readCachedSegment(for url: URL) -> CachedSegment? {
        guard let hit = cachedSegments[url] else { return nil }
        if let idx = cacheOrder.firstIndex(of: url) {
            cacheOrder.remove(at: idx)
            cacheOrder.append(url)
        }
        return hit
    }

    private func storeCachedSegment(_ segment: CachedSegment, for url: URL, writeDisk: Bool = true) {
        guard segment.data.count <= Self.maxCachedSegmentBytes else { return }
        if writeDisk {
            VideoDiskCache.shared.storeSegment(
                for: url,
                statusCode: segment.statusCode,
                contentType: segment.contentType,
                data: segment.data
            )
        }
        if let existing = cachedSegments.removeValue(forKey: url) {
            cacheBytes -= existing.data.count
            if let idx = cacheOrder.firstIndex(of: url) {
                cacheOrder.remove(at: idx)
            }
        }
        cachedSegments[url] = segment
        cacheOrder.append(url)
        cacheBytes += segment.data.count
        while cacheBytes > Self.maxCacheBytes, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            if let removed = cachedSegments.removeValue(forKey: oldest) {
                cacheBytes -= removed.data.count
            }
        }
    }

    private func cancelStalePrefetches(around current: URL, keepCurrent: Bool = false) {
        guard let location = segmentIndex[current],
              let list = segmentLists[location.playlist] else { return }
        let start = (keepCurrent || current == pendingSeekTargetURL) ? location.index : (location.index + 1)
        let end = min(list.count, location.index + 1 + Self.prefetchAheadCount + 6)
        var keepSet = start < end ? Set(list[start..<end]) : Set<URL>()
        if let pending = pendingSeekTargetURL {
            keepSet.insert(pending)
        }
        let currentEntry: SegmentTimelineEntry? = segmentTimelines[location.playlist].flatMap { timeline in
            location.index < timeline.count ? timeline[location.index] : nil
        }
        let staleURLs = prefetchByURL.compactMap { url, entry -> URL? in
            // 仅清理过期媒体分片，绝不误杀刚预热的 AES-128 密钥或当前有效 Seek 目标分片
            guard let otherLoc = segmentIndex[url] else { return nil }
            guard !keepSet.contains(url),
                  entry.transfer.waiters.isEmpty,
                  entry.transfer.streamedWaiters.isEmpty else { return nil }
            // ABR 升降档试探期间，若其他画质已有响应/数据的在途分片正好落在紧邻播放窗口内（[当前-2s, 当前+18s]），
            // 允许其顺手下完入缓存，避免切档回退时把同一临近分片反复掐断重拉导致缓冲掏空；远距 Seek 仍立即清理。
            if otherLoc.playlist != location.playlist,
               let currentEntry,
               (entry.transfer.response != nil || !entry.transfer.data.isEmpty),
               let otherTimeline = segmentTimelines[otherLoc.playlist],
               otherLoc.index < otherTimeline.count {
                let otherEntry = otherTimeline[otherLoc.index]
                let windowStart = currentEntry.start - 2.0
                let windowEnd = currentEntry.end + 18.0
                if otherEntry.end >= windowStart && otherEntry.start <= windowEnd {
                    return nil
                }
            }
            return url
        }
        for url in staleURLs {
            if let entry = prefetchByURL.removeValue(forKey: url) {
                let cancelledQ = qualityTag(for: url)
                let cancelledSeg = segmentIndex[url]?.index ?? -1
                let rxBytes = entry.transfer.data.count
                entry.transfer.aborted = true
                entry.transfer.hedgeWork?.cancel()
                entry.transfer.hedgeWork = nil
                entry.transfer.rescueWork?.cancel()
                entry.transfer.rescueWork = nil
                prefetchByTaskID.removeValue(forKey: entry.key)
                var cancelKeys = [entry.key]
                if let hedge = entry.transfer.hedgeTask {
                    prefetchHedgeByTaskID.removeValue(forKey: hedge.key)
                    cancelKeys.append(hedge.key)
                    hedge.task.cancel()
                    entry.transfer.hedgeTask = nil
                }
                RelayTransport.shared.unregister(compositeKeys: cancelKeys)
                entry.task.cancel()
                PlaybackDiag.log("PREFETCH_CANCEL q=\(cancelledQ) seg=\(cancelledSeg) rx=\(rxBytes) anchorQ=\(qualityTag(for: current)) anchorSeg=\(location.index)")
            }
        }
    }

    private func shouldSkipPrefetch(for url: URL) -> Bool {
        guard let until = skippedPrefetchUntil[url] else { return false }
        if ContinuousClock.now < until { return true }
        skippedPrefetchUntil.removeValue(forKey: url)
        return false
    }

    private func markPrefetchSkipped(_ url: URL, seconds: Int) {
        skippedPrefetchUntil[url] = ContinuousClock.now.advanced(by: .seconds(seconds))
    }

    private func schedulePrefetch(after current: URL, keepCurrent: Bool = false) {
        guard running,
              let location = segmentIndex[current],
              let list = segmentLists[location.playlist] else { return }
        let start = location.index + 1
        guard start < list.count else { return }
        cancelStalePrefetches(around: current, keepCurrent: keepCurrent)

        // 当播放器正阻塞等待某个分片时，严格禁止远端预取抢占带宽和快槽（至多预拉紧邻 1 片）
        let playerBlocked = hasActivePlayerWaiter
        let maxCount = playerBlocked ? 1 : Self.prefetchAheadCount
        let maxActivePrefetches = playerBlocked ? 2 : Self.maxConcurrentPrefetches
        let scanEnd = playerBlocked
            ? min(list.count, start + 2)
            : min(list.count, start + Self.prefetchAheadCount + 6)

        var uncachedTargets: [URL] = []
        for idx in start..<scanEnd {
            let candidate = list[idx]
            if cachedSegments[candidate] != nil ||
                VideoDiskCache.shared.containsSegment(for: candidate) ||
                shouldSkipPrefetch(for: candidate) {
                continue
            }
            uncachedTargets.append(candidate)
            if uncachedTargets.count >= maxCount { break }
        }

        for (offset, nextURL) in uncachedTargets.enumerated() {
            guard prefetchByURL.count < maxActivePrefetches else { break }
            let priority = offset == 0 ? URLSessionTask.highPriority : URLSessionTask.defaultPriority
            startSinglePrefetch(for: nextURL, priority: priority, allowHedge: !playerBlocked, preferFastest: offset == 0)
        }
    }

    fileprivate func handleRedirection(task: URLSessionTask, response: HTTPURLResponse,
                                         newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        queue.async {
            guard self.running, let url = request.url, self.source.permits(url) else { return completionHandler(nil) }
            completionHandler(self.source.request(url, method: task.originalRequest?.httpMethod ?? "GET",
                                                  range: task.originalRequest?.value(forHTTPHeaderField: "Range"),
                                                  cookies: self.webCookies))
        }
    }

    fileprivate func handleResponse(key: Int, dataTask: URLSessionDataTask, response: URLResponse,
                                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        queue.async {
            guard self.running else { return completionHandler(.cancel) }
            self.onDidReceiveResponse(key: key, dataTask: dataTask, response: response, completionHandler: completionHandler)
        }
    }

    fileprivate func handleData(key: Int, dataTask: URLSessionDataTask, data: Data) {
        queue.async {
            guard self.running else {
                dataTask.cancel()
                return
            }
            self.onDidReceiveData(key: key, dataTask: dataTask, data: data)
        }
    }

    fileprivate func handleComplete(key: Int, task: URLSessionTask, error: Error?) {
        queue.async {
            self.onDidComplete(key: key, task: task, error: error)
        }
    }

    private func onDidReceiveResponse(key: Int, dataTask: URLSessionDataTask, response: URLResponse,
                                      completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if manifestRaceKeys.contains(key), let race = manifestRace, !race.finished, var entry = race.tasks[key] {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return completionHandler(.cancel)
            }
            entry.response = http
            race.tasks[key] = entry
            PlaybackDiag.log("MANIFEST_PREWARM_RESP slot=\(key >> 24) status=\(http.statusCode) ttfb=\(PlaybackDiag.elapsedMs(since: race.startedAt))ms")
            return completionHandler(.allow)
        }

        if let hedgeTransfer = prefetchHedgeByTaskID[key] {
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return completionHandler(.cancel)
            }
            hedgeTransfer.hedgeResponse = http
            return completionHandler(.allow)
        }

        if let prefetch = prefetchByTaskID[key] {
            guard let http = response as? HTTPURLResponse else {
                prefetch.aborted = true
                return completionHandler(.cancel)
            }
            prefetch.response = http
            guard (200..<300).contains(http.statusCode) else {
                prefetch.aborted = true
                markPrefetchSkipped(prefetch.remote, seconds: 30)
                if http.statusCode == 401 || http.statusCode == 403 {
                    VideoDiskCache.shared.removeManifest(for: source.url)
                }
                if !prefetch.waiters.isEmpty || !prefetch.streamedWaiters.isEmpty || http.statusCode == 401 || http.statusCode == 403 {
                    lastFailure = (Date(), Failure(reason: "媒体资源请求返回 HTTP \(http.statusCode)", httpStatus: http.statusCode))
                }
                let code = (400..<600).contains(http.statusCode) ? http.statusCode : 502
                let waiters = prefetch.waiters
                prefetch.waiters.removeAll()
                for peer in waiters { fail(peer, code) }
                let streamed = prefetch.streamedWaiters
                prefetch.streamedWaiters.removeAll()
                for peer in streamed { peer.cancel() }
                return completionHandler(.cancel)
            }
            if !prefetch.waiters.isEmpty {
                let pending = prefetch.waiters
                prefetch.waiters.removeAll()
                for peer in pending {
                    sendPrefetchHeaders(to: peer, response: http)
                    prefetch.streamedWaiters.append(peer)
                }
            }
            return completionHandler(.allow)
        }

        guard let transfer = transfers[key], let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        transfer.response = http
        PlaybackDiag.log("UP_RESP seg=\(segmentIndex[transfer.remote]?.index ?? -1) status=\(http.statusCode) ct=\(http.value(forHTTPHeaderField: "Content-Type") ?? "-") cl=\(http.value(forHTTPHeaderField: "Content-Length") ?? "-") cf=\(http.value(forHTTPHeaderField: "cf-cache-status") ?? "-") ttfb=\(PlaybackDiag.elapsedMs(since: transfer.startedAt))ms")
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                VideoDiskCache.shared.removeManifest(for: source.url)
            }
            let url = dataTask.originalRequest?.url
            let kind = url.map { playlists.contains($0) || $0.pathExtension.lowercased() == "m3u8" } == true
                ? "播放列表" : (url == source.url ? "影片" : "媒体资源")
            lastFailure = (Date(), Failure(reason: "\(kind)请求返回 HTTP \(http.statusCode)", httpStatus: http.statusCode))
            fail(transfer.peer, (400..<600).contains(http.statusCode) ? http.statusCode : 502)
            return completionHandler(.cancel)
        }
        transfer.manifest = dataTask.originalRequest?.url.map { playlists.contains($0) } == true ||
            http.url?.pathExtension.lowercased() == "m3u8" ||
            http.mimeType?.lowercased().contains("mpegurl") == true
        if transfer.manifest {
            transfer.cacheBuffer = nil
        }
        if !transfer.manifest || transfer.isHead {
            var fields = [String: String]()
            for name in ["Content-Type", "Accept-Ranges", "Content-Range"] {
                fields[name] = http.value(forHTTPHeaderField: name)
            }
            if transfer.manifest { fields["Content-Type"] = "application/vnd.apple.mpegurl" }
            if !transfer.manifest && http.value(forHTTPHeaderField: "Content-Encoding") == nil {
                fields["Content-Length"] = http.value(forHTTPHeaderField: "Content-Length")
            }
            sendHeaders(transfer.peer, code: http.statusCode, fields: fields)
        }
        completionHandler(.allow)
    }

    private func onDidReceiveData(key: Int, dataTask: URLSessionDataTask, data: Data) {
        if manifestRaceKeys.contains(key), let race = manifestRace, !race.finished, var entry = race.tasks[key] {
            guard entry.body.count + data.count <= 4 * 1024 * 1024 else { return dataTask.cancel() }
            entry.body.append(data)
            race.tasks[key] = entry
            return
        }

        if let hedgeTransfer = prefetchHedgeByTaskID[key] {
            if hedgeTransfer.hedgeData.count + data.count <= Self.maxCachedSegmentBytes {
                hedgeTransfer.hedgeData.append(data)
            } else {
                dataTask.cancel()
            }
            return
        }

        if let prefetch = prefetchByTaskID[key] {
            for peer in prefetch.streamedWaiters {
                peer.send(content: data, completion: .idempotent)
            }
            let cap = (prefetch.waiters.isEmpty && prefetch.streamedWaiters.isEmpty) ? Self.maxCachedSegmentBytes : Self.maxWaiterSegmentBytes
            if prefetch.cacheable && prefetch.data.count + data.count <= cap {
                prefetch.data.append(data)
            } else {
                prefetch.cacheable = false
                prefetch.data.removeAll(keepingCapacity: false)
                markPrefetchSkipped(prefetch.remote, seconds: 120)
                if prefetch.streamedWaiters.isEmpty {
                    prefetch.aborted = true
                    dataTask.cancel()
                }
            }
            return
        }

        guard let transfer = transfers[key], !transfer.isHead else { return }
        if transfer.manifest {
            guard transfer.body.count + data.count <= 4 * 1024 * 1024 else { return dataTask.cancel() }
            transfer.body.append(data)
        } else {
            if var buf = transfer.cacheBuffer {
                if buf.count + data.count <= Self.maxCachedSegmentBytes {
                    buf.append(data)
                    transfer.cacheBuffer = buf
                } else {
                    transfer.cacheBuffer = nil
                }
            }
            transfer.pendingBytes += data.count
            if transfer.pendingBytes >= 4 * 1024 * 1024 && !transfer.paused { transfer.paused = true; dataTask.suspend() }
            transfer.peer.send(content: data, completion: .contentProcessed { error in
                transfer.pendingBytes -= data.count
                if error != nil { dataTask.cancel(); return }
                if transfer.paused && transfer.pendingBytes < 1024 * 1024 { transfer.paused = false; dataTask.resume() }
            })
        }
    }

    private func onDidComplete(key: Int, task: URLSessionTask, error: Error?) {
        if manifestRaceKeys.remove(key) != nil, let race = manifestRace {
            let entry = race.tasks.removeValue(forKey: key)
            guard !race.finished else { return }
            if error == nil, let entry, let response = entry.response, let base = response.url,
               let text = String(data: entry.body, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")),
               text.hasPrefix("#EXTM3U") {
                race.finished = true
                race.hedgeWork?.cancel()
                race.hedgeWork = nil
                var cancelKeys: [Int] = []
                for (otherKey, otherEntry) in race.tasks {
                    cancelKeys.append(otherKey)
                    manifestRaceKeys.remove(otherKey)
                    otherEntry.task.cancel()
                }
                race.tasks.removeAll()
                RelayTransport.shared.unregister(compositeKeys: cancelKeys)
                manifestRace = nil
                let winningSlot = key >> 24
                if let primarySlot = race.primarySlot, primarySlot != winningSlot {
                    RelayTransport.shared.markSlotSlow(primarySlot, cooldownSeconds: 20)
                }
                rawManifests[race.remote] = (text, base)
                if base.host?.lowercased() == race.remote.host?.lowercased(),
                   base.deletingLastPathComponent().path == race.remote.deletingLastPathComponent().path {
                    VideoDiskCache.shared.storeManifest(for: race.remote, text: text)
                }
                PlaybackDiag.log("MANIFEST_PREWARM_DONE slot=\(winningSlot) bytes=\(entry.body.count) ms=\(PlaybackDiag.elapsedMs(since: race.startedAt))")
                let waiters = race.waiters
                race.waiters.removeAll()
                for w in waiters {
                    if let body = try? rewrite(text, base: base, host: w.host) {
                        if text.contains("#EXT-X-ENDLIST") {
                            cachedManifests["\(w.host)|\(race.remote.absoluteString)"] = body
                        }
                        sendHeaders(w.peer, code: 200, fields: [
                            "Content-Type": "application/vnd.apple.mpegurl",
                            "Content-Length": String(body.count)
                        ])
                        if !w.isHead {
                            w.peer.send(content: body, completion: .idempotent)
                        }
                        finish(w.peer)
                    } else {
                        fail(w.peer, 502)
                    }
                }
                prewarmInitialPlaybackWindow(from: text, base: base)
            } else if race.tasks.isEmpty {
                race.finished = true
                race.hedgeWork?.cancel()
                race.hedgeWork = nil
                manifestRace = nil
                let waiters = race.waiters
                race.waiters.removeAll()
                for w in waiters { fail(w.peer, 502) }
            }
            return
        }

        if let hedgeTransfer = prefetchHedgeByTaskID.removeValue(forKey: key) {
            hedgeTransfer.hedgeTask = nil
            hedgeTransfer.rescueWork?.cancel()
            hedgeTransfer.rescueWork = nil
            guard error == nil, !hedgeTransfer.aborted,
                  let response = hedgeTransfer.hedgeResponse, (200..<300).contains(response.statusCode),
                  !hedgeTransfer.hedgeData.isEmpty else { return }
            // 竞速备份先完成：立即写入缓存、取消慢主任务，并推进后续预取
            hedgeTransfer.aborted = true
            hedgeTransfer.hedgeWork?.cancel()
            hedgeTransfer.hedgeWork = nil
            if let existing = prefetchByURL.removeValue(forKey: hedgeTransfer.remote), existing.transfer === hedgeTransfer {
                prefetchByTaskID.removeValue(forKey: existing.key)
                RelayTransport.shared.unregister(compositeKeys: [existing.key])
                existing.task.cancel()
                RelayTransport.shared.markSlotSlow(existing.key >> 24, cooldownSeconds: 20)
            }
            let contentType = response.value(forHTTPHeaderField: "Content-Type")
            let segment = CachedSegment(statusCode: response.statusCode, contentType: contentType, data: hedgeTransfer.hedgeData)
            storeCachedSegment(segment, for: hedgeTransfer.remote)
            PlaybackDiag.log("PREFETCH_HEDGE_WON seg=\(segmentIndex[hedgeTransfer.remote]?.index ?? -1) bytes=\(segment.data.count) ms=\(PlaybackDiag.elapsedMs(since: hedgeTransfer.startedAt))")
            let streamed = hedgeTransfer.streamedWaiters
            hedgeTransfer.streamedWaiters.removeAll()
            if !streamed.isEmpty {
                let sentBytes = hedgeTransfer.data.count
                let primaryLength = hedgeTransfer.response?.value(forHTTPHeaderField: "Content-Length").flatMap(Int.init)
                let lengthCompatible = primaryLength == nil || primaryLength == segment.data.count
                if hedgeTransfer.cacheable && lengthCompatible && sentBytes <= segment.data.count &&
                    segment.data.prefix(sentBytes) == hedgeTransfer.data {
                    let tail = sentBytes < segment.data.count ? segment.data.subdata(in: sentBytes..<segment.data.count) : nil
                    for peer in streamed {
                        if let tail {
                            peer.send(content: tail, completion: .idempotent)
                        }
                        finish(peer)
                    }
                } else {
                    for peer in streamed { peer.cancel() }
                }
            }
            let waiters = hedgeTransfer.waiters
            hedgeTransfer.waiters.removeAll()
            if !waiters.isEmpty {
                var fields = ["Content-Length": String(segment.data.count)]
                if let contentType, !contentType.isEmpty { fields["Content-Type"] = contentType }
                for peer in waiters {
                    sendHeaders(peer, code: segment.statusCode, fields: fields)
                    peer.send(content: segment.data, completion: .idempotent)
                    finish(peer)
                }
            }
            if let anchor = prefetchAnchor {
                schedulePrefetch(after: anchor)
            }
            return
        }

        if let prefetch = prefetchByTaskID.removeValue(forKey: key) {
            prefetch.hedgeWork?.cancel()
            prefetch.hedgeWork = nil
            prefetch.rescueWork?.cancel()
            prefetch.rescueWork = nil
            if let hedge = prefetch.hedgeTask {
                prefetchHedgeByTaskID.removeValue(forKey: hedge.key)
                RelayTransport.shared.unregister(compositeKeys: [hedge.key])
                hedge.task.cancel()
                prefetch.hedgeTask = nil
            }
            if let existing = prefetchByURL[prefetch.remote], existing.task === task {
                prefetchByURL.removeValue(forKey: prefetch.remote)
            }
            let waiters = prefetch.waiters
            prefetch.waiters.removeAll()
            let streamed = prefetch.streamedWaiters
            prefetch.streamedWaiters.removeAll()
            if error == nil, !prefetch.aborted, let response = prefetch.response, (200..<300).contains(response.statusCode) {
                PlaybackDiag.log("PREFETCH_DONE q=\(qualityTag(for: prefetch.remote)) seg=\(segmentIndex[prefetch.remote]?.index ?? -1) bytes=\(prefetch.data.count) ms=\(PlaybackDiag.elapsedMs(since: prefetch.startedAt)) cf=\(response.value(forHTTPHeaderField: "cf-cache-status") ?? "-") streamed=\(streamed.count)")
                let contentType = response.value(forHTTPHeaderField: "Content-Type")
                if prefetch.cacheable && !prefetch.data.isEmpty {
                    let segment = CachedSegment(statusCode: response.statusCode, contentType: contentType, data: prefetch.data)
                    storeCachedSegment(segment, for: prefetch.remote)
                }
                for peer in streamed {
                    finish(peer)
                }
                if !waiters.isEmpty {
                    var fields = ["Content-Length": String(prefetch.data.count)]
                    if let contentType, !contentType.isEmpty { fields["Content-Type"] = contentType }
                    for peer in waiters {
                        sendHeaders(peer, code: response.statusCode, fields: fields)
                        peer.send(content: prefetch.data, completion: .idempotent)
                        finish(peer)
                    }
                }
                if let anchor = prefetchAnchor {
                    schedulePrefetch(after: anchor)
                }
            } else {
                if !prefetch.aborted,
                   let e = error as NSError?,
                   !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) {
                    markPrefetchSkipped(prefetch.remote, seconds: 30)
                }
                if !waiters.isEmpty || !streamed.isEmpty {
                    if let e = error as NSError?, !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) {
                        lastFailure = (Date(), Failure(reason: "\(e.domain) \(e.code)"))
                    }
                    for peer in waiters { fail(peer, 502) }
                    for peer in streamed { peer.cancel() }
                }
            }
            return
        }

        guard let t = transfers.removeValue(forKey: key) else { return }
        PlaybackDiag.log("UP_DONE manifest=\(t.manifest) seg=\(segmentIndex[t.remote]?.index ?? -1) bytes=\(t.manifest ? t.body.count : (t.cacheBuffer?.count ?? -1)) ms=\(PlaybackDiag.elapsedMs(since: t.startedAt)) err=\(error?.localizedDescription ?? "nil")")
        peerTasks.removeValue(forKey: ObjectIdentifier(t.peer))
        if let response = t.response, !(200..<300).contains(response.statusCode) { return }
        guard error == nil, let response = t.response, let base = response.url else {
            if let e = error as NSError?, !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) {
                lastFailure = (Date(), Failure(reason: "\(e.domain) \(e.code)"))
            }
            if t.response == nil || (t.manifest && !t.isHead) { fail(t.peer, 502) } else { t.peer.cancel() }
            return
        }
        if t.manifest && !t.isHead {
            guard let text = String(data: t.body, encoding: .utf8)?.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")),
                  text.hasPrefix("#EXTM3U"),
                  let body = try? rewrite(text, base: base, host: t.host) else {
                lastFailure = (Date(), Failure(reason: "无法读取媒体播放列表"))
                return fail(t.peer, 502)
            }
            if text.contains("#EXT-X-ENDLIST") {
                cachedManifests["\(t.host)|\(t.remote.absoluteString)"] = body
                if base.host?.lowercased() == t.remote.host?.lowercased(),
                   base.deletingLastPathComponent().path == t.remote.deletingLastPathComponent().path {
                    VideoDiskCache.shared.storeManifest(for: t.remote, text: text)
                }
            }
            sendHeaders(t.peer, code: 200, fields: ["Content-Type": "application/vnd.apple.mpegurl", "Content-Length": String(body.count)])
            t.peer.send(content: body, completion: .idempotent)
        } else if !t.manifest && !t.isHead, t.cacheable, let cachedData = t.cacheBuffer, !cachedData.isEmpty {
            let segment = CachedSegment(
                statusCode: response.statusCode,
                contentType: response.value(forHTTPHeaderField: "Content-Type"),
                data: cachedData
            )
            storeCachedSegment(segment, for: t.remote)
        }
        finish(t.peer)
        // 拖动进度后若旧分片姗姗来迟完成，绝不反过来覆盖当前新进度的预取窗口
        if !t.manifest && !t.isHead, let anchor = prefetchAnchor, anchor == t.remote {
            schedulePrefetch(after: anchor)
        }
    }

    private func rewrite(_ text: String, base: URL, host: String) throws -> Data {
        var discoveredSegments: [(url: URL, duration: Double)] = []
        var pendingDuration = 6.0
        func address(_ value: String, playlist: Bool, recordSegment: Bool = false) throws -> String {
            guard !value.contains("{$"), let url = URL(string: value, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
            if ["skd", "data"].contains(url.scheme) { return value }
            if playlist {
                playlists.insert(url)
            } else if recordSegment {
                discoveredSegments.append((url, pendingDuration > 0 ? pendingDuration : 6.0))
                pendingDuration = 6.0
            }
            return try localURL(url, host: host).absoluteString
        }
        var nextIsVariant = false
        let lines = try text.split(whereSeparator: \.isNewline).map { raw -> String in
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { return line }
            guard line.hasPrefix("#") else {
                let isVariant = nextIsVariant
                nextIsVariant = false
                return try address(line, playlist: isVariant, recordSegment: !isVariant)
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                nextIsVariant = true
            } else if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first.map(String.init) ?? ""
                pendingDuration = Double(value.trimmingCharacters(in: .whitespaces)) ?? 6.0
            }
            guard line.contains("URI=\"") else { return line }
            let child = line.hasPrefix("#EXT-X-MEDIA:") || line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") ||
                line.hasPrefix("#EXT-X-RENDITION-REPORT:")
            let out = NSMutableString(string: line)
            for match in uriPattern.matches(in: line, range: NSRange(location: 0, length: out.length)).reversed() {
                let range = match.range(at: 1)
                out.replaceCharacters(in: range, with: try address(out.substring(with: range), playlist: child))
            }
            return out as String
        }
        if !discoveredSegments.isEmpty {
            let urls = discoveredSegments.map(\.url)
            segmentLists[base] = urls
            var timeline: [SegmentTimelineEntry] = []
            timeline.reserveCapacity(discoveredSegments.count)
            var cursor = 0.0
            for (idx, seg) in discoveredSegments.enumerated() {
                let nextEnd = cursor + seg.duration
                timeline.append(SegmentTimelineEntry(url: seg.url, start: cursor, end: nextEnd))
                segmentIndex[seg.url] = (playlist: base, index: idx)
                cursor = nextEnd
            }
            segmentTimelines[base] = timeline
            if activePlaylistURL == nil {
                activePlaylistURL = base
            }
        }
        let ordered = Self.orderMasterVariantsFastStartFirst(lines)
        return Data((ordered.joined(separator: "\n") + "\n").utf8)
    }

    /// 方案 1（480p 起播绝不进 240p）：优先将 >=480p 中最低清晰度（如 480p）排首位，其后按分辨率升序到 720p/1080p/4K，<480p 放末尾。
    static func orderMasterVariantsFastStartFirst(_ lines: [String]) -> [String] {
        struct VariantSlot {
            let infIndex: Int
            let uriIndex: Int
            let height: Int
            let bandwidth: Int
            let infLine: String
            let uriLine: String
        }
        var slots: [VariantSlot] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var j = i + 1
                while j < lines.count && lines[j].isEmpty { j += 1 }
                if j < lines.count && !lines[j].hasPrefix("#") {
                    let height = parseResolutionHeight(line)
                    let bandwidth = parseBandwidth(line)
                    slots.append(VariantSlot(infIndex: i, uriIndex: j, height: height, bandwidth: bandwidth,
                                             infLine: line, uriLine: lines[j]))
                    i = j + 1
                    continue
                }
            }
            i += 1
        }
        guard slots.count > 1 else { return lines }
        let eligible = slots.filter { $0.height >= 480 }
        let sorted: [VariantSlot]
        if !eligible.isEmpty {
            let primaryAsc = eligible.sorted { lhs, rhs in
                if lhs.height != rhs.height { return lhs.height < rhs.height }
                let lb = lhs.bandwidth > 0 ? lhs.bandwidth : Int.max
                let rb = rhs.bandwidth > 0 ? rhs.bandwidth : Int.max
                return lb < rb
            }
            let lowDesc = slots.filter { $0.height < 480 }.sorted { lhs, rhs in
                if lhs.height != rhs.height { return lhs.height > rhs.height }
                return lhs.bandwidth > rhs.bandwidth
            }
            sorted = primaryAsc + lowDesc
        } else {
            sorted = slots.sorted { lhs, rhs in
                if lhs.height != rhs.height { return lhs.height > rhs.height }
                return lhs.bandwidth > rhs.bandwidth
            }
        }
        var output = lines
        for (target, item) in zip(slots, sorted) {
            output[target.infIndex] = item.infLine
            output[target.uriIndex] = item.uriLine
        }
        return output
    }

    private static func parseResolutionHeight(_ line: String) -> Int {
        guard let range = line.range(of: #"RESOLUTION=\d+x(\d+)"#, options: .regularExpression) else { return 0 }
        let matched = line[range]
        guard let xIndex = matched.lastIndex(of: "x") else { return 0 }
        return Int(matched[matched.index(after: xIndex)...]) ?? 0
    }

    private static func parseBandwidth(_ line: String) -> Int {
        guard let range = line.range(of: #"(?<![A-Z0-9-])BANDWIDTH=(\d+)"#, options: .regularExpression) else { return 0 }
        let matched = line[range]
        guard let eqIndex = matched.lastIndex(of: "=") else { return 0 }
        return Int(matched[matched.index(after: eqIndex)...]) ?? 0
    }

    private func sendHeaders(_ peer: NWConnection, code: Int, fields: [String: String]) {
        let headers = fields.compactMap { key, value in
            value.contains("\r") || value.contains("\n") ? nil : "\(key): \(value)\r\n"
        }.joined()
        let phrase = HTTPURLResponse.localizedString(forStatusCode: code).filter { $0.isASCII && !$0.isNewline }
        peer.send(content: Data("HTTP/1.1 \(code) \(phrase)\r\n\(headers)Connection: close\r\n\r\n".utf8), completion: .idempotent)
    }

    private func fail(_ peer: NWConnection, _ code: Int) {
        sendHeaders(peer, code: code, fields: ["Content-Length": "0"])
        finish(peer)
    }

    private func finish(_ peer: NWConnection) {
        peer.send(content: nil, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { _ in peer.cancel() })
    }
}
