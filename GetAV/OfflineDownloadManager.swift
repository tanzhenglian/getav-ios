import CryptoKit
import Darwin
import Foundation
import Network
import SwiftUI
import WebKit

/// 已缓存到本地持久目录的离线影片记录（独立于 8 GB 自动淘汰缓存，支持断网秒播与断点续传）。
struct OfflineMovieRecord: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Equatable, Sendable {
        case downloading
        case paused
        case completed
        case failed
    }

    var id: String { film.libraryKey }
    let folderName: String
    var film: Film
    var qualityLabel: String
    var qualityHeight: Int
    var status: Status
    var totalSegments: Int
    var completedSegments: Int
    var downloadedBytes: Int64
    var hasSubtitle: Bool
    var subtitleLabel: String?
    var errorMessage: String?
    var createdAt: Date
    var updatedAt: Date

    var progress: Double {
        guard totalSegments > 0 else { return 0 }
        return min(1, max(0, Double(completedSegments) / Double(totalSegments)))
    }
}

private struct OfflineDownloadPlan: Codable, Sendable {
    let pageURL: URL
    let userAgent: String
    let referrerPolicy: String
    let cors: Bool
    let playlistURL: URL
    let keyURL: URL?
    let subtitleURL: URL?
    let subtitleLabel: String?
    let segmentURLs: [URL]
}

/// 100% 离线本地回环/局域网 HTTP 服务：从离线影片目录直接向 AVPlayer 提供 index.m3u8、key.bin 与 seg-N.ts。
final class OfflineMediaServer: @unchecked Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "getav.offline-media-server")
    private let token = UUID().uuidString
    private var listener: NWListener?
    private var running = false
    private var starting: CheckedContinuation<URL, Error>?
    private var preferLANStart = false
    private var peers: [ObjectIdentifier: NWConnection] = [:]
    private var port: UInt16 = 0

    init(directory: URL) {
        self.directory = directory
    }

    func start(preferLAN: Bool = false) async throws -> URL {
        try await withCheckedThrowingContinuation { reply in
            queue.async { [weak self] in
                guard let self else { return reply.resume(throwing: CancellationError()) }
                do {
                    let listener = try NWListener(using: NWParameters.tcp)
                    self.listener = listener
                    self.running = true
                    self.starting = reply
                    self.preferLANStart = preferLAN
                    listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
                    listener.newConnectionHandler = { [weak self] peer in self?.accept(peer) }
                    listener.start(queue: self.queue)
                } catch {
                    reply.resume(throwing: error)
                }
            }
        }
    }

    func entryURL(preferLAN: Bool) -> URL? {
        queue.sync {
            guard port > 0 else { return nil }
            let host = preferLAN ? (MediaSessionRelay.localLANIPv4() ?? "127.0.0.1") : "127.0.0.1"
            return URL(string: "http://\(host):\(port)/\(token)/index.m3u8")
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.running = false
            self.starting?.resume(throwing: CancellationError())
            self.starting = nil
            self.listener?.cancel()
            self.listener = nil
            for peer in self.peers.values { peer.cancel() }
            self.peers.removeAll()
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        guard let reply = starting else { return }
        switch state {
        case .ready:
            starting = nil
            guard let number = listener?.port?.rawValue else {
                return reply.resume(throwing: URLError(.cannotConnectToHost))
            }
            port = number
            let host = preferLANStart ? (MediaSessionRelay.localLANIPv4() ?? "127.0.0.1") : "127.0.0.1"
            if let url = URL(string: "http://\(host):\(port)/\(token)/index.m3u8") {
                reply.resume(returning: url)
            } else {
                reply.resume(throwing: URLError(.badURL))
            }
        case .failed(let error):
            starting = nil
            reply.resume(throwing: error)
        case .cancelled:
            starting = nil
            reply.resume(throwing: CancellationError())
        default:
            break
        }
    }

    private func accept(_ peer: NWConnection) {
        guard running, peers.count < 64 else { return peer.cancel() }
        let id = ObjectIdentifier(peer)
        peers[id] = peer
        peer.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.peers.removeValue(forKey: id)
            default:
                break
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
                self.serve(peer, header: text)
            } else if !done {
                self.receive(peer, prefix: header)
            } else {
                peer.cancel()
            }
        }
    }

    private func serve(_ peer: NWConnection, header: String) {
        let lines = header.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count == 3, ["GET", "HEAD"].contains(String(first[0])) else { return fail(peer, 404) }
        let method = String(first[0])
        let rawPath = URL(string: String(first[1]))?.path ?? String(first[1])
        let expectedPrefix = "/\(token)/"
        guard rawPath.hasPrefix(expectedPrefix) else { return fail(peer, 404) }
        let filename = String(rawPath.dropFirst(expectedPrefix.count))
        guard !filename.isEmpty, !filename.contains("/"), !filename.contains("..") else { return fail(peer, 403) }

        var headers = [String: String]()
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }

        let fileURL = directory.appending(path: filename, directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: fileURL) else { return fail(peer, 404) }
        let contentType: String
        if filename.hasSuffix(".m3u8") {
            contentType = "application/vnd.apple.mpegurl"
        } else if filename.hasSuffix(".ts") {
            contentType = "video/mp2t"
        } else {
            contentType = "application/octet-stream"
        }

        if let rangeHeader = headers["range"],
           let slice = parseByteRange(rangeHeader, total: data.count) {
            let sub = data.subdata(in: slice.lowerBound..<(slice.upperBound + 1))
            sendHeaders(peer, code: 206, fields: [
                "Content-Type": contentType,
                "Accept-Ranges": "bytes",
                "Content-Range": "bytes \(slice.lowerBound)-\(slice.upperBound)/\(data.count)",
                "Content-Length": String(sub.count)
            ])
            if method != "HEAD" {
                peer.send(content: sub, completion: .idempotent)
            }
            finish(peer)
            return
        }

        sendHeaders(peer, code: 200, fields: [
            "Content-Type": contentType,
            "Accept-Ranges": "bytes",
            "Content-Length": String(data.count)
        ])
        if method != "HEAD" {
            peer.send(content: data, completion: .idempotent)
        }
        finish(peer)
    }

    private func parseByteRange(_ header: String, total: Int) -> ClosedRange<Int>? {
        guard total > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst("bytes=".count).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty, let suffix = Int(parts[1]), suffix > 0 {
            let start = max(0, total - suffix)
            return start...(total - 1)
        }
        guard let start = Int(parts[0]), start >= 0, start < total else { return nil }
        let end = parts[1].isEmpty ? (total - 1) : min(total - 1, Int(parts[1]) ?? (total - 1))
        guard start <= end else { return nil }
        return start...end
    }

    private func sendHeaders(_ peer: NWConnection, code: Int, fields: [String: String]) {
        let phrase = HTTPURLResponse.localizedString(forStatusCode: code).filter { $0.isASCII && !$0.isNewline }
        let body = fields.map { "\($0.key): \($0.value)\r\n" }.joined()
        peer.send(content: Data("HTTP/1.1 \(code) \(phrase)\r\n\(body)Connection: close\r\n\r\n".utf8), completion: .idempotent)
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

/// 离线影片下载与持久化管理：支持选清晰度、复用到已有 8 GB 播放缓存分片、2 路并发、暂停/断点续传与彻底删除。
@MainActor
final class OfflineDownloadManager: ObservableObject {
    static let shared = OfflineDownloadManager()

    @Published private(set) var records: [OfflineMovieRecord] = []

    private let rootDirectory: URL
    private let indexURL: URL
    private var activeTasks: [String: Task<Void, Never>] = [:]
    private let uriPattern = try! NSRegularExpression(pattern: #"(?<![A-Z0-9-])URI="([^"]+)""#)

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL.cachesDirectory
        rootDirectory = docs.appending(path: "GetAVOffline", directoryHint: .isDirectory)
        indexURL = rootDirectory.appending(path: "index.json", directoryHint: .notDirectory)
        ensureRootDirectory()
        loadIndex()
    }

    private func ensureRootDirectory() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: rootDirectory.path) {
            try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        }
        var vals = URLResourceValues()
        vals.isExcludedFromBackup = true
        var mutable = rootDirectory
        try? mutable.setResourceValues(vals)
    }

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexURL),
              var decoded = try? JSONDecoder().decode([OfflineMovieRecord].self, from: data) else {
            records = []
            return
        }
        var changed = false
        for idx in decoded.indices {
            if decoded[idx].status == .downloading {
                decoded[idx].status = .paused
                changed = true
            }
        }
        records = decoded.sorted { $0.updatedAt > $1.updatedAt }
        if changed { saveIndex() }
    }

    private func saveIndex() {
        ensureRootDirectory()
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    private static func folderName(for filmKey: String) -> String {
        let digest = SHA256.hash(data: Data(filmKey.lowercased().utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func movieDirectory(for record: OfflineMovieRecord) -> URL {
        rootDirectory.appending(path: record.folderName, directoryHint: .isDirectory)
    }

    func record(for film: Film) -> OfflineMovieRecord? {
        records.first { $0.id == film.libraryKey }
    }

    func record(forKey filmKey: String) -> OfflineMovieRecord? {
        records.first { $0.id == filmKey }
    }

    func completedRecord(for filmKey: String) -> OfflineMovieRecord? {
        guard let rec = record(forKey: filmKey), rec.status == .completed else { return nil }
        let m3u8 = movieDirectory(for: rec).appending(path: "index.m3u8", directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: m3u8.path) else { return nil }
        return rec
    }

    func localSubtitleText(for record: OfflineMovieRecord) -> String? {
        guard record.hasSubtitle else { return nil }
        let vttURL = movieDirectory(for: record).appending(path: "subtitle.vtt", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: vttURL) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    var completedCount: Int {
        records.filter { $0.status == .completed }.count
    }

    var totalDiskBytes: Int64 {
        records.reduce(0) { $0 + $1.downloadedBytes }
    }

    /// 提取供清晰度选择弹窗展示的固定清晰度列表（过滤 240p，除非影片只有低清档）。
    static func selectableVariants(from variants: [VideoQualityOption]) -> [VideoQualityOption] {
        let fixed = variants.filter { !$0.isAuto }
        let standard = fixed.filter { $0.height >= 480 }
        let chosen = standard.isEmpty ? fixed : standard
        return chosen.sorted { lhs, rhs in
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            return lhs.bandwidth > rhs.bandwidth
        }
    }

    /// 从 SSR 解析结果构建可下载清晰度列表（保持无码最高优先级）。
    static func selectableVariants(from ssr: FilmSSRMedia) -> [VideoQualityOption] {
        let rawList = ssr.sourceLines.first?.variants.isEmpty == false
            ? (ssr.sourceLines.first?.variants ?? [])
            : ssr.variants
        let mapped = rawList.map { v in
            let label = !v.label.isEmpty ? v.label : (v.height >= 2160 ? "4K (2160p)" : (v.height > 0 ? "\(v.height)p" : "默认"))
            return VideoQualityOption(url: v.url, label: label, width: v.width, height: v.height, bandwidth: v.bandwidth)
        }
        return selectableVariants(from: mapped)
    }

    func startDownload(film: Film, variant: VideoQualityOption, ssrMedia: FilmSSRMedia) {
        let origins = Set(ssrMedia.origins.compactMap(URL.init(string:)).map(FilmSource.origin))
            .union([FilmSource.origin(variant.url), FilmSource.origin(ssrMedia.page)])
        let firstSub = ssrMedia.subtitles.first.map {
            SubtitleTrack(url: $0.url, label: $0.label.isEmpty ? "中文字幕" : $0.label, lang: $0.lang.isEmpty ? "zh" : $0.lang)
        }
        Task { [weak self] in
            let allCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
            let cookies = FilmSource.sessionCookies(allCookies, for: origins)
            let source = FilmSource(
                url: variant.url,
                page: ssrMedia.page,
                userAgent: ssrMedia.userAgent,
                referrerPolicy: ssrMedia.policy ?? "strict-origin-when-cross-origin",
                cors: ssrMedia.cors ?? true,
                origins: origins,
                cookies: cookies,
                playlists: [variant.url]
            )
            self?.startDownload(film: film, variant: variant, source: source, subtitle: firstSub)
        }
    }

    func startDownload(film: Film, variant: VideoQualityOption, source: FilmSource, subtitle: SubtitleTrack?) {
        let key = film.libraryKey
        activeTasks[key]?.cancel()
        activeTasks[key] = nil

        let folder = Self.folderName(for: key)
        let dir = rootDirectory.appending(path: folder, directoryHint: .isDirectory)
        // 如果之前下过不同清晰度，先清空旧分片避免混档
        if let existing = record(forKey: key), existing.qualityHeight != variant.height || existing.qualityLabel != variant.label {
            try? FileManager.default.removeItem(at: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let now = Date()
        let record = OfflineMovieRecord(
            folderName: folder,
            film: film,
            qualityLabel: variant.shortLabel,
            qualityHeight: variant.height,
            status: .downloading,
            totalSegments: 0,
            completedSegments: 0,
            downloadedBytes: 0,
            hasSubtitle: false,
            subtitleLabel: subtitle?.label,
            errorMessage: nil,
            createdAt: record(forKey: key)?.createdAt ?? now,
            updatedAt: now
        )
        upsert(record)
        saveIndex()

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runFreshDownload(
                filmKey: key,
                folderURL: dir,
                playlistURL: variant.url,
                source: source,
                subtitle: subtitle
            )
        }
        activeTasks[key] = task
    }

    func pause(filmKey: String) {
        activeTasks[filmKey]?.cancel()
        activeTasks[filmKey] = nil
        mutateRecord(filmKey) { rec in
            if rec.status == .downloading {
                rec.status = .paused
                rec.updatedAt = Date()
            }
        }
        saveIndex()
    }

    func resume(filmKey: String) {
        guard let existing = record(forKey: filmKey), existing.status == .paused || existing.status == .failed else { return }
        let dir = movieDirectory(for: existing)
        let planURL = dir.appending(path: "manifest_source.json", directoryHint: .notDirectory)
        guard let data = try? Data(contentsOf: planURL),
              let plan = try? JSONDecoder().decode(OfflineDownloadPlan.self, from: data) else {
            mutateRecord(filmKey) { rec in
                rec.status = .failed
                rec.errorMessage = "缺少断点信息，请删除后重新缓存"
                rec.updatedAt = Date()
            }
            saveIndex()
            return
        }
        activeTasks[filmKey]?.cancel()
        mutateRecord(filmKey) { rec in
            rec.status = .downloading
            rec.errorMessage = nil
            rec.updatedAt = Date()
        }
        saveIndex()

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.executePlan(filmKey: filmKey, folderURL: dir, plan: plan)
        }
        activeTasks[filmKey] = task
    }

    func delete(filmKey: String) {
        activeTasks[filmKey]?.cancel()
        activeTasks[filmKey] = nil
        if let rec = record(forKey: filmKey) {
            try? FileManager.default.removeItem(at: movieDirectory(for: rec))
        }
        records.removeAll { $0.id == filmKey }
        saveIndex()
    }

    func deleteAll() {
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
        for rec in records {
            try? FileManager.default.removeItem(at: movieDirectory(for: rec))
        }
        records.removeAll()
        saveIndex()
    }

    private func upsert(_ record: OfflineMovieRecord) {
        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx] = record
        } else {
            records.insert(record, at: 0)
        }
    }

    private func mutateRecord(_ filmKey: String, _ body: (inout OfflineMovieRecord) -> Void) {
        guard let idx = records.firstIndex(where: { $0.id == filmKey }) else { return }
        body(&records[idx])
    }

    private func runFreshDownload(
        filmKey: String,
        folderURL: URL,
        playlistURL: URL,
        source: FilmSource,
        subtitle: SubtitleTrack?
    ) async {
        defer {
            if activeTasks[filmKey]?.isCancelled == false {
                activeTasks[filmKey] = nil
            }
        }
        do {
            let manifestText: String
            let baseURL: URL
            if let cachedManifest = VideoDiskCache.shared.readManifest(for: playlistURL) {
                manifestText = cachedManifest
                baseURL = playlistURL
            } else {
                let (data, finalURL) = try await Self.fetchData(url: playlistURL, source: source, allowGzip: true)
                let raw = String(decoding: data, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
                guard raw.hasPrefix("#EXTM3U") else {
                    throw OfflineError.invalidManifest
                }
                manifestText = raw
                baseURL = finalURL
            }
            try Task.checkCancellation()

            let parsed = parseAndRewritePlaylist(manifestText, base: baseURL)
            guard !parsed.segmentURLs.isEmpty else {
                throw OfflineError.invalidManifest
            }

            try Data(parsed.localM3U8.utf8).write(
                to: folderURL.appending(path: "index.m3u8", directoryHint: .notDirectory),
                options: .atomic
            )
            let plan = OfflineDownloadPlan(
                pageURL: source.page,
                userAgent: source.userAgent,
                referrerPolicy: source.referrerPolicy,
                cors: source.cors,
                playlistURL: baseURL,
                keyURL: parsed.keyURL,
                subtitleURL: subtitle?.url,
                subtitleLabel: subtitle?.label,
                segmentURLs: parsed.segmentURLs
            )
            if let planData = try? JSONEncoder().encode(plan) {
                try? planData.write(
                    to: folderURL.appending(path: "manifest_source.json", directoryHint: .notDirectory),
                    options: .atomic
                )
            }
            mutateRecord(filmKey) { rec in
                rec.totalSegments = parsed.segmentURLs.count
                rec.updatedAt = Date()
            }
            saveIndex()
            await executePlan(filmKey: filmKey, folderURL: folderURL, plan: plan)
        } catch is CancellationError {
            return
        } catch {
            mutateRecord(filmKey) { rec in
                rec.status = .failed
                rec.errorMessage = error.localizedDescription
                rec.updatedAt = Date()
            }
            saveIndex()
        }
    }

    private func executePlan(filmKey: String, folderURL: URL, plan: OfflineDownloadPlan) async {
        defer {
            activeTasks[filmKey] = nil
        }
        let origins = Set([FilmSource.origin(plan.playlistURL), FilmSource.origin(plan.pageURL)])
            .union(plan.keyURL.map { [FilmSource.origin($0)] } ?? [])
            .union(plan.subtitleURL.map { [FilmSource.origin($0)] } ?? [])
        let allCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        let cookies = FilmSource.sessionCookies(allCookies, for: origins)
        let source = FilmSource(
            url: plan.playlistURL,
            page: plan.pageURL,
            userAgent: plan.userAgent,
            referrerPolicy: plan.referrerPolicy,
            cors: plan.cors,
            origins: origins,
            cookies: cookies,
            playlists: [plan.playlistURL]
        )

        do {
            // 1. 下载 AES-128 密钥（优先复用本地磁盘缓存）
            if let keyURL = plan.keyURL {
                let keyFile = folderURL.appending(path: "key.bin", directoryHint: .notDirectory)
                if !FileManager.default.fileExists(atPath: keyFile.path) {
                    let keyData: Data
                    if let cached = await Self.readDiskCache(for: keyURL) {
                        keyData = cached
                    } else {
                        keyData = try await Self.fetchData(url: keyURL, source: source, allowGzip: false).data
                    }
                    try keyData.write(to: keyFile, options: .atomic)
                }
            }
            try Task.checkCancellation()

            // 2. 字幕按需落盘（失败不阻断视频缓存）
            if let subURL = plan.subtitleURL {
                let vttFile = folderURL.appending(path: "subtitle.vtt", directoryHint: .notDirectory)
                if FileManager.default.fileExists(atPath: vttFile.path) {
                    mutateRecord(filmKey) { $0.hasSubtitle = true }
                } else if let fetched = try? await Self.fetchData(url: subURL, source: source, allowGzip: true) {
                    try? fetched.data.write(to: vttFile, options: .atomic)
                    mutateRecord(filmKey) { $0.hasSubtitle = true }
                }
            }

            // 3. 统计已有断点分片，构建待下载列表
            let total = plan.segmentURLs.count
            var completed = 0
            var totalBytes: Int64 = 0
            var pendingIndices: [Int] = []
            let fm = FileManager.default
            for idx in 0..<total {
                let segFile = folderURL.appending(path: "seg-\(idx).ts", directoryHint: .notDirectory)
                if let attrs = try? fm.attributesOfItem(atPath: segFile.path),
                   let size = attrs[.size] as? NSNumber, size.int64Value > 0 {
                    completed += 1
                    totalBytes += size.int64Value
                } else {
                    pendingIndices.append(idx)
                }
            }
            mutateRecord(filmKey) { rec in
                rec.totalSegments = total
                rec.completedSegments = completed
                rec.downloadedBytes = totalBytes
                rec.updatedAt = Date()
            }
            saveIndex()

            // 4. 2 路并发拉取剩余分片（已看过的自动 0 流量从 8 GB VideoDiskCache 拷贝）
            var nextCursor = 0
            var lastSavedAt = ContinuousClock.now
            try await withThrowingTaskGroup(of: Int64.self) { group in
                let maxConcurrent = 2
                func enqueueNext() {
                    guard nextCursor < pendingIndices.count else { return }
                    let segIdx = pendingIndices[nextCursor]
                    nextCursor += 1
                    let remoteURL = plan.segmentURLs[segIdx]
                    let targetFile = folderURL.appending(path: "seg-\(segIdx).ts", directoryHint: .notDirectory)
                    group.addTask {
                        try Task.checkCancellation()
                        let data: Data
                        if let cached = await Self.readDiskCache(for: remoteURL) {
                            data = cached
                        } else {
                            data = try await Self.fetchData(url: remoteURL, source: source, allowGzip: false).data
                        }
                        try Task.checkCancellation()
                        try data.write(to: targetFile, options: .atomic)
                        return Int64(data.count)
                    }
                }

                for _ in 0..<min(maxConcurrent, pendingIndices.count) {
                    enqueueNext()
                }
                while let bytes = try await group.next() {
                    try Task.checkCancellation()
                    completed += 1
                    totalBytes += bytes
                    mutateRecord(filmKey) { rec in
                        rec.completedSegments = completed
                        rec.downloadedBytes = totalBytes
                        rec.updatedAt = Date()
                    }
                    if lastSavedAt.duration(to: .now).components.seconds >= 3 {
                        lastSavedAt = .now
                        saveIndex()
                    }
                    enqueueNext()
                }
            }

            try? FileManager.default.removeItem(at: folderURL.appending(path: "manifest_source.json", directoryHint: .notDirectory))
            mutateRecord(filmKey) { rec in
                rec.status = .completed
                rec.completedSegments = total
                rec.downloadedBytes = totalBytes
                rec.errorMessage = nil
                rec.updatedAt = Date()
            }
            saveIndex()
        } catch is CancellationError {
            saveIndex()
            return
        } catch {
            mutateRecord(filmKey) { rec in
                if rec.status == .downloading {
                    rec.status = .failed
                    rec.errorMessage = error.localizedDescription
                    rec.updatedAt = Date()
                }
            }
            saveIndex()
        }
    }

    private func parseAndRewritePlaylist(_ text: String, base: URL) -> (localM3U8: String, keyURL: URL?, segmentURLs: [URL]) {
        var keyURL: URL?
        var segmentURLs: [URL] = []
        var outputLines: [String] = []
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-KEY:") {
                let ns = line as NSString
                if let match = uriPattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                   let range = Range(match.range(at: 1), in: line) {
                    let rawURI = String(line[range])
                    if keyURL == nil, let resolved = URL(string: rawURI, relativeTo: base)?.absoluteURL {
                        keyURL = resolved
                    }
                    let rewritten = ns.replacingCharacters(in: match.range(at: 1), with: "key.bin")
                    outputLines.append(rewritten)
                } else {
                    outputLines.append(line)
                }
            } else if line.hasPrefix("#") {
                outputLines.append(line)
            } else if let resolved = URL(string: line, relativeTo: base)?.absoluteURL {
                let idx = segmentURLs.count
                segmentURLs.append(resolved)
                outputLines.append("seg-\(idx).ts")
            }
        }
        return (outputLines.joined(separator: "\n") + "\n", keyURL, segmentURLs)
    }

    nonisolated private static func readDiskCache(for url: URL) async -> Data? {
        guard VideoDiskCache.shared.containsSegment(for: url) else { return nil }
        return await withCheckedContinuation { continuation in
            VideoDiskCache.shared.readSegmentAsync(for: url) { entry in
                continuation.resume(returning: entry?.data)
            }
        }
    }

    nonisolated private static func fetchData(url: URL, source: FilmSource, allowGzip: Bool) async throws -> (data: Data, finalURL: URL) {
        var lastError: Error = OfflineError.networkFailed
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 60
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            do {
                let req = source.request(url, method: "GET", range: nil, allowGzip: allowGzip, cookies: source.cookies)
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else {
                    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                    throw OfflineError.httpStatus(code)
                }
                return (data, http.url ?? url)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < 2 {
                    try? await Task.sleep(for: .milliseconds(600 * (attempt + 1)))
                }
            }
        }
        throw lastError
    }

    private enum OfflineError: LocalizedError {
        case invalidManifest
        case networkFailed
        case httpStatus(Int)

        var errorDescription: String? {
            switch self {
            case .invalidManifest: return "无法解析影片播放列表"
            case .networkFailed: return "网络连接失败，请稍后重试"
            case .httpStatus(let code): return "片源请求返回 HTTP \(code)"
            }
        }
    }
}

/// 离线缓存管理页：展示已下载与下载中的影片，支持离线秒开播放、暂停/断点续传与删除。
struct OfflineDownloadsView: View {
    @ObservedObject private var manager = OfflineDownloadManager.shared
    @State private var confirmDeleteAll = false
    let openDetail: (Film) -> Void

    private var formattedTotal: String {
        ByteCountFormatter.string(fromByteCount: manager.totalDiskBytes, countStyle: .file)
    }

    var body: some View {
        List {
            if manager.records.isEmpty {
                Section {
                    ContentUnavailableView(
                        "暂无离线缓存",
                        systemImage: "arrow.down.circle",
                        description: Text("在观看记录或影片详情页点击「离线缓存」，下载完成后即可断网流畅播放。")
                    )
                    .listRowBackground(Color.clear)
                }
            } else {
                Section {
                    ForEach(manager.records) { rec in
                        HStack(spacing: 12) {
                            Button {
                                openDetail(rec.film)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(rec.film.title)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(2)
                                        .foregroundStyle(.primary)
                                    HStack(spacing: 6) {
                                        Text(rec.film.code)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(rose)
                                        Text(rec.qualityLabel)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(.white.opacity(0.10), in: .capsule)
                                        Text(ByteCountFormatter.string(fromByteCount: rec.downloadedBytes, countStyle: .file))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    statusLine(for: rec)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)

                            actionButton(for: rec)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("删除", role: .destructive) {
                                manager.delete(filmKey: rec.id)
                            }
                        }
                    }
                } header: {
                    Text("已缓存影片（共 \(formattedTotal)）")
                } footer: {
                    Text("离线缓存独立保存，不会被 8 GB 播放缓存自动清理；下载过程需保持应用在前台，中断后支持断点续传。")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("离线缓存")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !manager.records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("全部删除", role: .destructive) { confirmDeleteAll = true }
                }
            }
        }
        .alert("删除全部离线影片？", isPresented: $confirmDeleteAll) {
            Button("全部删除", role: .destructive) { manager.deleteAll() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空所有已下载的离线影片释放存储空间，不影响收藏和观看记录。")
        }
    }

    @ViewBuilder
    private func statusLine(for rec: OfflineMovieRecord) -> some View {
        switch rec.status {
        case .completed:
            Label("已缓存 · 离线可播", systemImage: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
        case .downloading:
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: rec.progress)
                    .tint(rose)
                Text("下载中 \(Int((rec.progress * 100).rounded()))%（\(rec.completedSegments)/\(rec.totalSegments) 片）")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        case .paused:
            Text("已暂停 \(Int((rec.progress * 100).rounded()))%（\(rec.completedSegments)/\(rec.totalSegments) 片）")
                .font(.caption)
                .foregroundStyle(.orange)
        case .failed:
            Text(rec.errorMessage ?? "下载失败，点右侧重试")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func actionButton(for rec: OfflineMovieRecord) -> some View {
        switch rec.status {
        case .completed:
            Button {
                openDetail(rec.film)
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(rose)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("离线播放")
        case .downloading:
            Button {
                manager.pause(filmKey: rec.id)
            } label: {
                Image(systemName: "pause.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("暂停下载")
        case .paused, .failed:
            Button {
                manager.resume(filmKey: rec.id)
            } label: {
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.title2)
                    .foregroundStyle(rose)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("继续下载")
        }
    }
}

/// 紧凑清晰度选择浮层：紧贴选项文字宽度，避免系统 Menu/Dialog 右侧大面积留白。
struct CompactOfflineQualityPopover: View {
    let variants: [VideoQualityOption]
    let onSelect: (VideoQualityOption) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(variants.enumerated()), id: \.element.id) { index, variant in
                Button {
                    onSelect(variant)
                } label: {
                    Text(variant.shortLabel)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 72)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)

                if index < variants.count - 1 {
                    Divider()
                }
            }
        }
        .fixedSize()
        .presentationCompactAdaptation(.popover)
    }
}

/// 紧凑离线缓存操作浮层（暂停/继续/删除）。
struct CompactOfflineActionsPopover: View {
    let record: OfflineMovieRecord
    let onPause: () -> Void
    let onResume: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if record.status == .downloading {
                Button(action: onPause) {
                    Label("暂停下载", systemImage: "pause.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 100)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Divider()
            } else if record.status == .paused || record.status == .failed {
                Button(action: onResume) {
                    Label("继续下载", systemImage: "play.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(minWidth: 100)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                Divider()
            }
            Button(role: .destructive, action: onDelete) {
                Label("删除缓存", systemImage: "trash")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.red)
                    .frame(minWidth: 100)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .fixedSize()
        .presentationCompactAdaptation(.popover)
    }
}
