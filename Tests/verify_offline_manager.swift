import CryptoKit
import Foundation
import WebKit

// 仅提供 OfflineDownloadManager 所需的最小外部类型桩（生产类 OfflineDownloadManager 本身由编译命令直接从 GetAV/OfflineDownloadManager.swift 注入，零复制）。
struct Film: Codable, Hashable, Sendable {
    var url: URL
    var title: String
    var code: String
    var cover: URL?
    var duration: String?
    var libraryKey: String { url.path.lowercased() }
}

struct SubtitleTrack: Equatable, Hashable, Identifiable, Sendable {
    let url: URL
    let label: String
    let lang: String
    var id: URL { url }
}

struct VideoQualityOption: Equatable, Hashable, Identifiable, Sendable {
    let url: URL
    let label: String
    let width: Int
    let height: Int
    let bandwidth: Int
    let isAuto: Bool

    init(url: URL, label: String, width: Int = 0, height: Int, bandwidth: Int, isAuto: Bool = false) {
        self.url = url
        self.label = label
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.isAuto = isAuto
    }

    var id: String { isAuto ? "auto" : url.absoluteString }
    var shortLabel: String { height > 0 ? "\(height)p" : label }
}

struct FilmSSRVariant: Decodable, Sendable, Equatable {
    let url: URL
    let label: String
    let width: Int
    let height: Int
    let bandwidth: Int
}

struct FilmSSRSourceLine: Decodable, Sendable, Equatable {
    let id: String
    let label: String
    let url: URL
    let variants: [FilmSSRVariant]
}

struct FilmSSRSubtitle: Decodable, Sendable, Equatable {
    let url: URL
    let label: String
    let lang: String
}

struct FilmSSRMedia: Decodable, Sendable, Equatable {
    let url: URL
    let page: URL
    let userAgent: String
    let policy: String?
    let cors: Bool?
    let origins: [String]
    let playlists: [URL]
    let subtitles: [FilmSSRSubtitle]
    let subDiag: String?
    let variants: [FilmSSRVariant]
    let sourceLines: [FilmSSRSourceLine]
}

struct FilmSource: Sendable {
    let url: URL
    let page: URL
    let userAgent: String
    let referrerPolicy: String
    let cors: Bool
    let origins: Set<String>
    let cookies: [HTTPCookie]
    let playlists: Set<URL>

    static func origin(_ url: URL) -> String {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return "" }
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.string?.lowercased() ?? ""
    }

    static func sessionCookies(_ cookies: [HTTPCookie], for origins: Set<String>) -> [HTTPCookie] { [] }

    func request(_ resource: URL, method: String, range: String?, allowGzip: Bool = false, cookies: [HTTPCookie] = []) -> URLRequest {
        var req = URLRequest(url: resource)
        req.httpMethod = method
        return req
    }
}

enum MediaSessionRelay {
    static func localLANIPv4() -> String? { nil }
}

final class VideoDiskCache: @unchecked Sendable {
    static let shared = VideoDiskCache()
    struct Entry: Sendable { let data: Data }
    func readManifest(for url: URL) -> String? { nil }
    func containsSegment(for url: URL) -> Bool { false }
    func readSegmentAsync(for url: URL, completion: @escaping @Sendable (Entry?) -> Void) { completion(nil) }
}

private final class AtomicInt64: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64
    init(_ initial: Int64) { self.value = initial }
    func get() -> Int64 { lock.withLock { value } }
    func set(_ next: Int64) { lock.withLock { value = next } }
}

private final class AtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ initial: Bool) { self.value = initial }
    func get() -> Bool { lock.withLock { value } }
    func set(_ next: Bool) { lock.withLock { value = next } }
}

private final class AtomicInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int
    init(_ initial: Int) { self.value = initial }
    func get() -> Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

@main
struct VerifyOfflineManagerMain {
    static func main() async {
        await runAllTests()
        print("[PASS] OfflineDownloadManager regression suite (all 7 Codex review scenarios + baseline)")
    }

    @MainActor
    static func runAllTests() async {
        let baseTmp = FileManager.default.temporaryDirectory
            .appending(path: "getav-offline-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: baseTmp) }

        let playlistURL = URL(string: "https://cdn.example.com/v/1080/index.m3u8")!
        let pageURL = URL(string: "https://getav.ws/zh/v/silkc-248")!
        let subURL = URL(string: "https://getav.ws/api/subtitle-proxy?id=1")!
        let film = Film(url: pageURL, title: "SILKC-248", code: "SILKC-248", cover: nil, duration: "01:00")
        let variant = VideoQualityOption(url: playlistURL, label: "1080p", width: 1920, height: 1080, bandwidth: 5_500_000)
        let source = FilmSource(
            url: playlistURL,
            page: pageURL,
            userAgent: "TestUA",
            referrerPolicy: "strict-origin-when-cross-origin",
            cors: true,
            origins: [FilmSource.origin(playlistURL), FilmSource.origin(pageURL)],
            cookies: [],
            playlists: [playlistURL]
        )
        let subtitle = SubtitleTrack(url: subURL, label: "AI 精校中字", lang: "zh")
        let sampleM3U8 = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:6
        #EXTINF:6.0,
        seg-0.ts
        #EXTINF:6.0,
        seg-1.ts
        #EXT-X-ENDLIST
        """
        let sampleVTT = Data("WEBVTT\n\n00:00:31.000 --> 00:00:35.000\n测试中文字幕\n".utf8)
        let segData = Data([1, 2, 3, 4, 5, 6, 7, 8])

        func makeManager(
            name: String,
            manifestDelayMs: Int = 80,
            segmentDelayMs: Int = 250,
            subtitleFails: AtomicBool = AtomicBool(false),
            subtitleFetchCount: AtomicInt = AtomicInt(0),
            availableBytes: AtomicInt64 = AtomicInt64(10 * 1024 * 1024 * 1024),
            nilCapacity: Bool = false
        ) -> OfflineDownloadManager {
            let dir = baseTmp.appending(path: name, directoryHint: .isDirectory)
            return OfflineDownloadManager(
                rootDirectory: dir,
                readDiskManifest: { _ in nil },
                readDiskSegment: { _ in nil },
                dataFetcher: { url, _, _, _ in
                    if url.path.hasSuffix(".m3u8") {
                        try await Task.sleep(for: .milliseconds(manifestDelayMs))
                        return (Data(sampleM3U8.utf8), url)
                    }
                    try await Task.sleep(for: .milliseconds(segmentDelayMs))
                    return (segData, url)
                },
                subtitleFetcher: { _, _ in
                    subtitleFetchCount.increment()
                    if subtitleFails.get() {
                        throw URLError(.badServerResponse)
                    }
                    return sampleVTT
                },
                cookieLoader: { _ in [] },
                capacityProvider: { _ in nilCapacity ? nil : availableBytes.get() }
            )
        }

        // 0. Baseline normal completion
        do {
            let mgr = makeManager(name: "baseline", manifestDelayMs: 20, segmentDelayMs: 30)
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(350))
            let rec = mgr.record(for: film)
            precondition(rec?.status == .completed, "Baseline should complete, got \(String(describing: rec))")
            precondition(rec?.completedSegments == 2 && rec?.downloadedBytes == 16, "Baseline bytes mismatch: \(String(describing: rec))")
            precondition(rec?.hasSubtitle == true && mgr.localSubtitleText(for: rec!)?.contains("测试中文字幕") == true, "Baseline subtitle missing")
            precondition(mgr.completedRecord(for: film.libraryKey) != nil, "Baseline completedRecord should exist")
        }

        // 1. P0: Rapid pause -> immediate resume -> pause (5 rounds, must NEVER complete!)
        for round in 1...5 {
            let mgr = makeManager(name: "rapid-pause-\(round)", manifestDelayMs: 60, segmentDelayMs: 350)
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(140)) // manifest written, segments in-flight
            mgr.pause(filmKey: film.libraryKey)
            mgr.resume(filmKey: film.libraryKey) // immediate resume (0ms gap!)
            try? await Task.sleep(for: .milliseconds(60))
            mgr.pause(filmKey: film.libraryKey)
            precondition(mgr.record(for: film)?.status == .paused, "Round \(round): should be paused immediately")
            try? await Task.sleep(for: .milliseconds(600))
            let finalRec = mgr.record(for: film)
            precondition(finalRec?.status == .paused, "Round \(round): rapid pause->resume->pause leaked to \(String(describing: finalRec?.status))")
        }

        // 1b. Delete while downloading leaves directory gone and no resurrection
        do {
            let mgr = makeManager(name: "delete-in-flight", manifestDelayMs: 50, segmentDelayMs: 250)
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(120))
            let dir = mgr.movieDirectory(for: mgr.record(for: film)!)
            mgr.delete(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(400))
            precondition(mgr.record(for: film) == nil, "Deleted record must stay nil")
            precondition(!FileManager.default.fileExists(atPath: dir.path), "Deleted directory must stay removed")
        }

        // 2. P1: Pause BEFORE initial manifest arrives (10ms) -> wait -> resume -> must complete cleanly
        do {
            let mgr = makeManager(name: "early-pause", manifestDelayMs: 120, segmentDelayMs: 40)
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(15))
            mgr.pause(filmKey: film.libraryKey)
            precondition(mgr.record(for: film)?.status == .paused, "Early pause should enter paused")
            try? await Task.sleep(for: .milliseconds(60))
            mgr.resume(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(450))
            let rec = mgr.record(for: film)
            precondition(rec?.status == .completed && rec?.completedSegments == 2 && rec?.downloadedBytes == 16,
                         "Early pause resume must succeed, got: \(String(describing: rec))")
        }

        // 3. P1: Missing or empty index.m3u8 must NOT mark completed and completedRecord must return nil
        for variantCase in ["missing", "empty"] {
            let mgr = makeManager(name: "manifest-\(variantCase)", manifestDelayMs: 30, segmentDelayMs: 250)
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(100))
            mgr.pause(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(60))
            let dir = mgr.movieDirectory(for: mgr.record(for: film)!)
            let m3u8 = dir.appending(path: "index.m3u8", directoryHint: .notDirectory)
            if variantCase == "missing" {
                try? FileManager.default.removeItem(at: m3u8)
            } else {
                try? Data().write(to: m3u8, options: .atomic)
            }
            mgr.resume(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(400))
            let rec = mgr.record(for: film)
            precondition(rec?.status == .failed, "Manifest \(variantCase) must fail, got \(String(describing: rec))")
            precondition(mgr.completedRecord(for: film.libraryKey) == nil, "Manifest \(variantCase) completedRecord must be nil")
            precondition(FileManager.default.fileExists(atPath: dir.appending(path: "manifest_source.json").path),
                         "Manifest \(variantCase) must preserve manifest_source.json")
        }

        // 4. P1: Truncated 1-byte seg-0.ts placed while paused must be discarded & re-downloaded to full 8 bytes (16 total)
        do {
            let mgr = makeManager(name: "truncated-segment", manifestDelayMs: 30, segmentDelayMs: 250)
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(100))
            mgr.pause(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(60))
            let dir = mgr.movieDirectory(for: mgr.record(for: film)!)
            try! Data([0x47]).write(to: dir.appending(path: "seg-0.ts"), options: .atomic)
            mgr.resume(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(700))
            let rec = mgr.record(for: film)
            precondition(rec?.status == .completed, "Truncated segment recovery must complete, got \(String(describing: rec))")
            precondition(rec?.downloadedBytes == 16, "Truncated 1-byte segment must be re-downloaded (expected 16 bytes, got \(rec?.downloadedBytes ?? -1))")
        }

        // 5. P2: Corrupted subtitle.vtt + refetch failure -> must clear hasSubtitle to false; valid subtitle stays true without refetch
        do {
            let subFails = AtomicBool(false)
            let subFetches = AtomicInt(0)
            let mgr1 = makeManager(name: "subtitle-corrupt", manifestDelayMs: 30, segmentDelayMs: 250, subtitleFails: subFails, subtitleFetchCount: subFetches)
            mgr1.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(110))
            mgr1.pause(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(80))
            let dir = mgr1.movieDirectory(for: mgr1.record(for: film)!)
            // Replace subtitle.vtt with invalid HTML & simulate refetch failure on rebuilt manager
            try! Data("<html>blocked</html>".utf8).write(to: dir.appending(path: "subtitle.vtt"), options: .atomic)
            subFails.set(true)
            let mgr2 = makeManager(name: "subtitle-corrupt", manifestDelayMs: 30, segmentDelayMs: 40, subtitleFails: subFails, subtitleFetchCount: subFetches)
            mgr2.resume(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(350))
            let rec = mgr2.record(for: film)
            precondition(rec?.status == .completed, "Corrupt subtitle must not block video completion, got \(String(describing: rec))")
            precondition(rec?.hasSubtitle == false, "Corrupt subtitle + refetch fail must reset hasSubtitle=false, got \(String(describing: rec?.hasSubtitle))")
            precondition(mgr2.localSubtitleText(for: rec!) == nil, "localSubtitleText must return nil")

            // Valid subtitle must not refetch on resume
            let validFetches = AtomicInt(0)
            let mgr3 = makeManager(name: "subtitle-valid-reuse", manifestDelayMs: 30, segmentDelayMs: 250, subtitleFetchCount: validFetches)
            mgr3.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(110))
            mgr3.pause(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(80))
            let beforeResumeFetches = validFetches.get()
            mgr3.resume(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(650))
            precondition(mgr3.record(for: film)?.hasSubtitle == true, "Valid subtitle should remain true")
            precondition(validFetches.get() == beforeResumeFetches, "Valid subtitle on disk must not refetch on resume")
        }

        // 6. P2: 0-byte available capacity must block & auto-pause (not fall through to true); nil capacity still allows
        do {
            let zeroCap = AtomicInt64(0)
            let mgrZero = makeManager(name: "zero-storage", manifestDelayMs: 20, segmentDelayMs: 20, availableBytes: zeroCap)
            precondition(mgrZero.hasEnoughFreeStorage() == false, "0-byte available capacity MUST return false")
            mgrZero.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(180))
            let pausedRec = mgrZero.record(for: film)
            precondition(pausedRec?.status == .paused && pausedRec?.errorMessage == OfflineDownloadManager.lowStorageMessage,
                         "0-byte storage must auto-pause with lowStorageMessage, got \(String(describing: pausedRec))")

            // Free space and resume -> must complete!
            zeroCap.set(5 * 1024 * 1024 * 1024)
            mgrZero.resume(filmKey: film.libraryKey)
            try? await Task.sleep(for: .milliseconds(350))
            precondition(mgrZero.record(for: film)?.status == .completed,
                         "Resuming after freeing space must complete, got \(String(describing: mgrZero.record(for: film)))")

            // nil capacity (unknown OS value) should allow
            let mgrNil = makeManager(name: "nil-storage", nilCapacity: true)
            precondition(mgrNil.hasEnoughFreeStorage() == true, "nil capacity should return true")
        }

        // 7. P2 (Re-review): Pause after 1/2 completed -> 0ms immediate resume (3 rounds)
        // Must NOT regress completedSegments to 0 and MUST NOT re-download seg-0.ts (fetchCount == 1)
        for round in 1...3 {
            let seg0Fetches = AtomicInt(0)
            let dir = baseTmp.appending(path: "immediate-resume-no-redownload-\(round)", directoryHint: .isDirectory)
            let mgr = OfflineDownloadManager(
                rootDirectory: dir,
                readDiskManifest: { _ in nil },
                readDiskSegment: { _ in nil },
                dataFetcher: { url, _, _, _ in
                    if url.path.hasSuffix(".m3u8") {
                        try await Task.sleep(for: .milliseconds(20))
                        return (Data(sampleM3U8.utf8), url)
                    }
                    if url.lastPathComponent == "seg-0.ts" {
                        seg0Fetches.increment()
                        try await Task.sleep(for: .milliseconds(40))
                        return (segData, url)
                    }
                    try await Task.sleep(for: .milliseconds(400))
                    return (segData, url)
                },
                subtitleFetcher: { _, _ in sampleVTT },
                cookieLoader: { _ in [] },
                capacityProvider: { _ in 10 * 1024 * 1024 * 1024 }
            )
            mgr.startDownload(film: film, variant: variant, source: source, subtitle: subtitle)
            try? await Task.sleep(for: .milliseconds(140))
            precondition(mgr.record(for: film)?.completedSegments == 1,
                         "Round \(round): expected 1 completed segment before pause, got \(String(describing: mgr.record(for: film)))")
            mgr.pause(filmKey: film.libraryKey)
            mgr.resume(filmKey: film.libraryKey) // 0ms immediate resume!
            try? await Task.sleep(for: .milliseconds(25))
            let afterResumeCount = mgr.record(for: film)?.completedSegments ?? -1
            precondition(afterResumeCount >= 1,
                         "Round \(round): completedSegments regressed to \(afterResumeCount) after immediate resume")
            try? await Task.sleep(for: .milliseconds(550))
            let finalRec = mgr.record(for: film)
            precondition(finalRec?.status == .completed && finalRec?.completedSegments == 2 && finalRec?.downloadedBytes == 16,
                         "Round \(round): expected 2/2 16 bytes completed, got \(String(describing: finalRec))")
            precondition(seg0Fetches.get() == 1,
                         "Round \(round): seg-0.ts must only be fetched ONCE, got \(seg0Fetches.get())")
        }
    }
}
