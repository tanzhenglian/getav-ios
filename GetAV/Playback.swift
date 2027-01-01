import AVFAudio
import AVKit
import SwiftUI
import WebKit

struct SubtitleTrack: Equatable, Hashable, Identifiable, Sendable {
    let url: URL
    let label: String
    let lang: String

    var id: URL { url }
}

struct SubtitleCue: Equatable, Sendable {
    let start: Double
    let end: Double
    let text: String
}

struct VideoQualityOption: Equatable, Hashable, Identifiable, Sendable {
    let url: URL
    let label: String
    let width: Int
    let height: Int
    let bandwidth: Int
    let isAuto: Bool

    init(
        url: URL,
        label: String,
        width: Int = 0,
        height: Int,
        bandwidth: Int,
        isAuto: Bool = false
    ) {
        self.url = url
        self.label = label
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.isAuto = isAuto
    }

    var id: String {
        if isAuto { return "auto" }
        return url.absoluteString
    }

    var shortLabel: String {
        if isAuto { return "自动" }
        if height >= 2160 { return "4K" }
        if height > 0 { return "\(height)p" }
        return label
    }
}

struct VideoSourceLine: Equatable, Hashable, Identifiable, Sendable {
    let id: String
    let label: String
    let url: URL
    let variants: [VideoQualityOption]
}

/// 轻量 WebVTT 字幕解析器，支持原生 AVPlayer 画面叠加显示 GetAV AI 精校字幕。
enum WebVTTParser {
    static func parse(_ content: String) -> [SubtitleCue] {
        let normalized = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timingIndex = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingLine = lines[timingIndex]
            let parts = timingLine.components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? "") else {
                continue
            }
            guard end > start else { continue }
            let rawText = lines[(timingIndex + 1)...].joined(separator: "\n")
            let cleaned = rawText
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            cues.append(SubtitleCue(start: start, end: end, text: cleaned))
        }
        return cues.sorted { $0.start < $1.start }
    }

    static func activeText(in cues: [SubtitleCue], at time: Double) -> String? {
        guard !cues.isEmpty, time.isFinite else { return nil }
        var low = 0
        var high = cues.count - 1
        var candidate = -1
        while low <= high {
            let mid = (low + high) / 2
            if cues[mid].start <= time {
                candidate = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard candidate >= 0 else { return nil }
        // 处理重叠字幕：向前扫描最多 4 条
        var matched: [String] = []
        let floorIndex = max(0, candidate - 4)
        for idx in floorIndex...candidate {
            let cue = cues[idx]
            if time >= cue.start && time <= cue.end {
                matched.append(cue.text)
            }
        }
        return matched.isEmpty ? nil : matched.joined(separator: "\n")
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + s
        } else {
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        }
    }
}

@MainActor
final class Playback: WebSession, ObservableObject, WKScriptMessageHandler, WKHTTPCookieStoreObserver {
    enum Mode: Equatable { case loading, native, error(String) }
    @Published private(set) var mode: Mode = .loading
    @Published private(set) var status = "正在读取片源"
    struct Timeline: Equatable {
        var elapsed = 0.0
        var start = 0.0
        var end = 0.0
        var duration = 0.0
        var canSeek: Bool { end > start }
    }
    @Published private(set) var timeline = Timeline()
    @Published private(set) var playing = false
    @Published private(set) var buffering = false
    @Published private(set) var ended = false
    @Published private(set) var hasPlayed = false
    @Published private(set) var needsSiteConfirmation = false
    @Published private(set) var externalPlaybackActive = false
    @Published private(set) var subtitleTracks: [SubtitleTrack] = []
    @Published private(set) var selectedSubtitleTrack: SubtitleTrack? = nil
    @Published private(set) var activeSubtitleText: String? = nil
    @Published private(set) var qualityOptions: [VideoQualityOption] = []
    @Published private(set) var selectedQuality: VideoQualityOption? = nil
    @Published private(set) var sourceLines: [VideoSourceLine] = []
    @Published private(set) var selectedSourceLine: VideoSourceLine? = nil

    let player = AVPlayer()
    private var timeObserver: Any?
    private var pendingSeek: Double?
    private var seekSequence = 0
    private var resumeTime = 0.0
    private var wantsPlayback = true
    private var renewals = 0
    private var refreshedAfterDenial = false
    private var cookieSync: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var subtitleCues: [SubtitleCue] = []
    private var activeSubtitleRawVTT: String?
    private var rawVariants: [VideoQualityOption] = []
    private var playingSince: Date?
    private var lastFailure: String?

    private var active = false
    private var filmFrameHandlerInstalled = false
    private var generation = 0
    private var frames = [String: WKFrameInfo]()
    private var resolving: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var relay: MediaSessionRelay?
    private var offlineServer: OfflineMediaServer?
    private var activeOfflineRecord: OfflineMovieRecord?
    private var source: FilmSource?

    var downloadableVariants: [VideoQualityOption] {
        OfflineDownloadManager.selectableVariants(from: rawVariants)
    }

    var activeDownloadContext: (source: FilmSource, subtitle: SubtitleTrack?, preloadedSubtitleText: String?)? {
        guard let source else { return nil }
        return (source, selectedSubtitleTrack ?? subtitleTracks.first, activeSubtitleRawVTT)
    }
    enum SeekSource: String {
        case slider, skip, jump, restore, other
    }

    private struct ActiveSeekDiag {
        let seq: Int
        let from: Double
        let target: Double
        let source: SeekSource
        let startedAt: ContinuousClock.Instant
        let wasPlaying: Bool
    }

    private static let normalForwardBufferDuration: TimeInterval = 35
    private static let seekRecoveryForwardBufferDuration: TimeInterval = 3
    private static let seekImmediatePlayMinBuffer: Double = 2.5
    private static let autoSeekCap480BitRate: Double = 1_300_000

    private var activeSeekDiag: ActiveSeekDiag?
    private var activeSeekRecoverySeq: Int?
    private var seekCallbackCompletedSeq: Int?
    private var seekImmediatePlayTriggeredSeq: Int?
    private var skipCoalesceTask: Task<Void, Never>?
    private var seekBitrateReleaseTask: Task<Void, Never>?
    private var itemObservation: NSKeyValueObservation?
    private var bufferRangesObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var bufferLikelyObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var playbackObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var routeObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var accessLogObserver: NSObjectProtocol?
    private var lastLoggedResolution: String?
    private var usingLANRelay = false

    private let excerptLength: Double?
    var usingSystemControls = false {
        didSet {
            guard usingSystemControls != oldValue, active else { return }
            let cur = player.currentItem?.currentTime().seconds ?? 0
            let safeCur = cur.isFinite ? cur : 0
            let bufRem = player.currentItem.map { max(0, bufferedEnd(for: $0, at: safeCur) - safeCur) } ?? 0
            PlaybackDiag.log("FULLSCREEN active=\(usingSystemControls) cur=\(String(format: "%.1f", safeCur)) bufRem=\(String(format: "%.1f", bufRem))")
        }
    }

    init(entry: URL, excerptLength: Double? = nil, existingWebView: WKWebView? = nil) {
        self.excerptLength = excerptLength
        if let existingWebView {
            super.init(reusing: existingWebView, entry: entry)
        } else {
            super.init(entry: entry, autoplay: true, lazy: true)
        }
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.externalPlaybackVideoGravity = .resizeAspect
    }

    override func configureWebView(_ webView: WKWebView) {
        webView.frame.size = CGSize(width: 390, height: 700)
        installMediaScripts(on: webView)
        if active && !filmFrameHandlerInstalled {
            filmFrameHandlerInstalled = true
            webView.configuration.userContentController.add(WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: "filmFrame")
        }
    }

    private func preparePlaybackSession(at seconds: Double, rate: Double, volume: Double) {
        active = true
        wantsPlayback = true
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
        try? audioSession.setActive(true)
        WKWebsiteDataStore.default().httpCookieStore.add(self)
        mode = .loading
        resumeTime = seconds
        setRate(rate)
        setVolume(volume)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.updateTimeline() }
        }
        externalPlaybackObservation = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
            let isExternal = player.isExternalPlaybackActive
            Task { @MainActor in
                guard let self else { return }
                self.externalPlaybackActive = isExternal
                if isExternal { self.ensureLANRelayForExternalPlayback() }
            }
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.ensureLANRelayForExternalPlayback() }
        }
    }

    func start(at seconds: Double, rate: Double, volume: Double) {
        guard !active else { return }
        PlaybackDiag.reset("WEBVIEW entry=\(entry.lastPathComponent) resume=\(Int(seconds))")
        preparePlaybackSession(at: seconds, rate: rate, volume: volume)
        let targetWebView = webView
        if !filmFrameHandlerInstalled {
            filmFrameHandlerInstalled = true
            targetWebView.configuration.userContentController.add(WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: "filmFrame")
        }
        targetWebView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        if !ownsWebView,
           let current = targetWebView.url,
           Site.allows(current),
           current.lastPathComponent.lowercased() == entry.lastPathComponent.lowercased() {
            began()
            loaded()
        } else {
            open()
        }
    }

    /// 详情页单请求 SSR 直出片源：完全跳过隐藏 WKWebView 创建与网页 JS 渲染，直接起播；校验失败时平滑回退 WebView。
    func startWithSSRMedia(_ ssrMedia: FilmSSRMedia, at seconds: Double, rate: Double, volume: Double) {
        guard !active else { return }
        PlaybackDiag.reset("SSR entry=\(entry.lastPathComponent) resume=\(Int(seconds))")
        preparePlaybackSession(at: seconds, rate: rate, volume: volume)
        status = "正在连接片源"
        let current = generation
        let started = ContinuousClock.now
        resolving = Task { [weak self] in
            guard let self else { return }
            let built = await self.makeSource(from: ssrMedia)
            guard !Task.isCancelled, self.active, self.generation == current, self.mode == .loading else { return }
            self.resolving = nil
            guard let (source, tracks, options, fixedVariants, lines) = built else {
                PerfLog.logger.info("Playback SSR fallback-to-webview ms=\(PerfLog.elapsedMs(since: started))")
                self.open()
                return
            }
            PerfLog.logger.info("Playback resolved transport=ssr ms=\(PerfLog.elapsedMs(since: started)) subs=\(tracks.count) qualities=\(options.count) lines=\(lines.count)")
            self.activateResolvedMedia(source: source, tracks: tracks, options: options, fixedVariants: fixedVariants, lines: lines)
        }
    }

    /// 100% 离线播放已缓存到本地的影片：直连本地回环服务与本地字幕，无需联网或解析网页。
    func startWithOfflineRecord(_ record: OfflineMovieRecord, at seconds: Double, rate: Double, volume: Double) {
        guard !active else { return }
        PlaybackDiag.reset("OFFLINE entry=\(entry.lastPathComponent) q=\(record.qualityLabel) resume=\(Int(seconds))")
        preparePlaybackSession(at: seconds, rate: rate, volume: volume)
        loadOfflineRecord(record, at: seconds)
    }

    private func loadOfflineRecord(_ record: OfflineMovieRecord, at seconds: Double) {
        activeOfflineRecord = record
        mode = .loading
        status = "正在载入离线影片"
        let current = generation
        let dir = OfflineDownloadManager.shared.movieDirectory(for: record)
        let server = OfflineMediaServer(directory: dir)
        offlineServer = server
        if let vtt = OfflineDownloadManager.shared.localSubtitleText(for: record) {
            let track = SubtitleTrack(url: entry, label: record.subtitleLabel ?? "中文字幕", lang: "zh")
            subtitleTracks = [track]
            selectedSubtitleTrack = track
            subtitleCues = WebVTTParser.parse(vtt)
            refreshActiveSubtitle(at: seconds)
        }
        let offlineOption = VideoQualityOption(
            url: entry,
            label: "离线 · \(record.qualityLabel)",
            width: 0,
            height: record.qualityHeight,
            bandwidth: 0
        )
        qualityOptions = []
        selectedQuality = offlineOption
        resolving = Task { [weak self] in
            do {
                let preferLAN = self?.isExternalOutputActive ?? false
                let localURL = try await server.start(preferLAN: preferLAN)
                guard let self, self.active, !Task.isCancelled, self.generation == current, self.offlineServer === server else {
                    server.stop()
                    return
                }
                self.usingLANRelay = preferLAN && localURL.host != "127.0.0.1"
                self.install(AVURLAsset(url: localURL), resumeAt: self.resumeTime)
            } catch {
                guard let self, self.active, !Task.isCancelled, self.generation == current else { return }
                self.showError("离线影片读取失败，请尝试重新载入或重新缓存。", preserveOffline: true)
            }
        }
    }

    /// 上游详情 SSR 已确认命中 IP 限流/封禁时，直接熔断播放器，避免再发起第二次主站请求。
    func failRateLimited(_ message: String) {
        guard !active else { return }
        active = true
        needsSiteConfirmation = false
        showError(message)
    }

    private func installMediaScripts(on targetWebView: WKWebView? = nil) {
        guard ownsWebView else { return }
        guard let target = targetWebView ?? (hasWebView ? webView : nil) else { return }
        let controller = target.configuration.userContentController
        controller.removeAllUserScripts()
        let scripts: [(String, WKContentWorld)] = [("PlaylistObserver", .page), ("FilmMedia", .defaultClient)]
        for (name, world) in scripts {
            guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
                  let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
            controller.addUserScript(script)
        }
    }

    /// 切换播放线路（如无码 / 原版 / 4K 原版 / 中字），保留当前进度与清晰度偏好无缝续播。
    func selectSourceLine(_ line: VideoSourceLine) {
        guard active, mode == .native, let currentSource = source, selectedSourceLine?.id != line.id else { return }
        resolving?.cancel()
        resolving = nil
        let live = pendingSeek ?? player.currentTime().seconds
        if live.isFinite && live > 0 {
            resumeTime = live
        }
        let previousQuality = selectedQuality
        selectedSourceLine = line
        rawVariants = line.variants
        let displayOptions = Self.buildQualityOptions(from: line.variants, fallbackURL: line.url)
        qualityOptions = displayOptions
        let matchedQuality: VideoQualityOption?
        if previousQuality == nil || previousQuality?.isAuto == true {
            matchedQuality = displayOptions.first(where: { $0.isAuto }) ?? line.variants.first ?? displayOptions.first
        } else if let prev = previousQuality, prev.height > 0 {
            matchedQuality = line.variants.first(where: { $0.height == prev.height }) ?? line.variants.first ?? displayOptions.first
        } else {
            matchedQuality = line.variants.first ?? displayOptions.first
        }
        selectedQuality = matchedQuality
        let targetURL = matchedQuality?.isAuto == true ? line.url : (matchedQuality?.url ?? line.url)
        let syntheticMaster: String? = matchedQuality?.isAuto == true ? Self.buildSyntheticMasterPlaylist(for: line.variants) : nil
        PlaybackDiag.log("SWITCH_LINE line=\(line.label) q=\(matchedQuality?.label ?? "-") abr=\(syntheticMaster != nil)")
        installQualitySource(url: targetURL, syntheticMaster: syntheticMaster, basedOn: currentSource, seamless: true)
    }

    /// 切换播放清晰度，保留当前进度无缝续播。
    func selectQuality(_ option: VideoQualityOption) {
        guard active, mode == .native, let currentSource = source, selectedQuality?.id != option.id else { return }
        resolving?.cancel()
        resolving = nil
        let live = pendingSeek ?? player.currentTime().seconds
        if live.isFinite && live > 0 {
            resumeTime = live
        }
        selectedQuality = option
        let targetURL = option.url
        let syntheticMaster: String? = option.isAuto ? Self.buildSyntheticMasterPlaylist(for: rawVariants) : nil
        PlaybackDiag.log("SWITCH_QUALITY q=\(option.label) abr=\(syntheticMaster != nil)")
        installQualitySource(url: targetURL, syntheticMaster: syntheticMaster, basedOn: currentSource, seamless: true)
    }

    private func installQualitySource(url: URL, syntheticMaster: String?, basedOn currentSource: FilmSource, seamless: Bool) {
        var updatedOrigins = currentSource.origins
        updatedOrigins.insert(FilmSource.origin(url))
        var updatedPlaylists = currentSource.playlists
        updatedPlaylists.insert(url)
        let nextSource = FilmSource(
            url: url,
            page: currentSource.page,
            userAgent: currentSource.userAgent,
            referrerPolicy: currentSource.referrerPolicy,
            cors: currentSource.cors,
            origins: updatedOrigins,
            cookies: currentSource.cookies,
            playlists: updatedPlaylists,
            syntheticMasterPlaylist: syntheticMaster
        )
        source = nextSource
        let needsRelay = relay != nil || isExternalOutputActive ||
            nextSource.syntheticMasterPlaylist != nil ||
            nextSource.url.pathExtension.lowercased() != "m3u8"
        if needsRelay {
            relay?.stop()
            relay = nil
            connectRelay(nextSource, preferLAN: isExternalOutputActive, seamless: seamless, fallbackDirectOnError: nextSource.syntheticMasterPlaylist == nil)
        } else {
            installDirect(nextSource, resumeAt: resumeTime, seamless: seamless)
        }
    }

    func selectSubtitleTrack(_ track: SubtitleTrack?) {
        selectedSubtitleTrack = track
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleCues = []
        activeSubtitleRawVTT = nil
        activeSubtitleText = nil
        guard let track, let source else { return }
        subtitleTask = Task { [weak self] in
            let loaded = await Self.fetchSubtitles(track: track, source: source)
            guard let self, !Task.isCancelled, self.selectedSubtitleTrack?.id == track.id else { return }
            self.subtitleCues = loaded.cues
            self.activeSubtitleRawVTT = loaded.rawVTT
            self.refreshActiveSubtitle(at: self.timeline.elapsed)
        }
    }

    private static func fetchSubtitles(track: SubtitleTrack, source: FilmSource) async -> (cues: [SubtitleCue], rawVTT: String?) {
        var req = source.request(track.url, method: "GET", range: nil, allowGzip: true, cookies: source.cookies)
        req.timeoutInterval = 15
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        for cookie in source.cookies {
            config.httpCookieStorage?.setCookie(cookie)
        }
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response) = try await session.data(for: req)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard (200..<300).contains(code) else {
                PlaybackDiag.log("SUB_FAIL status=\(code) url=\(track.url.lastPathComponent)")
                return ([], nil)
            }
            guard OfflineDownloadManager.isValidWebVTT(data) else {
                PlaybackDiag.log("SUB_INVALID status=\(code) bytes=\(data.count) url=\(track.url.lastPathComponent)")
                return ([], nil)
            }
            let text = String(decoding: data, as: UTF8.self)
            let cues = WebVTTParser.parse(text)
            PlaybackDiag.log("SUB_OK status=\(code) bytes=\(data.count) cues=\(cues.count) url=\(track.url.lastPathComponent)")
            return (cues, text)
        } catch {
            PlaybackDiag.log("SUB_ERR err=\(error.localizedDescription) url=\(track.url.lastPathComponent)")
            return ([], nil)
        }
    }

    private func refreshActiveSubtitle(at seconds: Double) {
        guard mode == .native, selectedSubtitleTrack != nil, !subtitleCues.isEmpty else {
            if activeSubtitleText != nil { activeSubtitleText = nil }
            return
        }
        let next = WebVTTParser.activeText(in: subtitleCues, at: seconds)
        if activeSubtitleText != next {
            activeSubtitleText = next
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard active, mode == .loading, !message.frameInfo.isMainFrame,
              let slot = message.body as? String, UUID(uuidString: slot) != nil,
              frames[slot] != nil || frames.count < 64 else { return }
        frames[slot] = message.frameInfo
    }

    override func began() {
        guard active, source == nil, mode == .loading else { return }
        reset()
        status = renewals == 0 ? "正在读取片源" : "正在刷新片源，准备从 \(PlayerPreferences.clock(resumeTime)) 继续"
        let current = generation
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, !Task.isCancelled, self.generation == current, self.source == nil, self.mode == .loading else { return }
            self.showError("站点未及时返回片源，请稍后重试。")
        }
    }

    private func inspect(stage: String) async -> [String: Any]? {
        var frame: WKFrameInfo?
        for _ in 0..<4 {
            let records = try? await webView.evaluateJavaScript("window.__missavObservedHLS?.() || []", in: frame,
                                                                 contentWorld: .page) as? [[String: Any]]
            guard !Task.isCancelled else { return nil }
            let value = try? await webView.callAsyncJavaScript("return window.missavFilm?.inspect(records, stage)",
                arguments: ["records": records ?? [], "stage": stage], in: frame, contentWorld: .defaultClient) as? [String: Any]
            guard value?["kind"] as? String == "frame" else { return value }
            guard let slot = value?["slot"] as? String, let child = frames[slot] else { return nil }
            frame = child
        }
        return nil
    }

    override func committed() {
        loaded()
    }

    override func loaded() {
        guard active, mode == .loading, source == nil, resolving == nil else { return }
        let current = generation
        let started = ContinuousClock.now
        let reused = !ownsWebView
        resolving = Task { [weak self] in
            var primed = false
            var adTicks = 0
            var attempt = 0
            while attempt < 65 {
                guard let self, !Task.isCancelled, self.active, self.generation == current, self.mode == .loading else { return }
                let passiveLimit = self.webView.isLoading ? 3 : 1
                if attempt == passiveLimit { self.status = "正在从当前会话查找视频流" }
                let stage = attempt < passiveLimit ? "passive" : (primed ? "load" : "prepare")
                let value = await self.inspect(stage: stage)
                guard !Task.isCancelled, self.generation == current, self.mode == .loading else { return }
                switch value?["kind"] as? String {
                case "ad":
                    self.status = "正在等待/跳过前置广告..."
                    if adTicks == 0 {
                        await self.webView.setAllMediaPlaybackSuspended(false)
                    }
                    adTicks += 1
                    if adTicks < 45 {
                        try? await Task.sleep(for: .milliseconds(400))
                        continue
                    }
                case "ipBanned":
                    self.needsSiteConfirmation = false
                    self.showError("当前 IP 已被站点临时限制，请切换网络或代理节点后重试")
                    return
                case "gate":
                    self.needsSiteConfirmation = true
                    self.showError("站点要求验证。完成后可从上次进度继续。")
                    return
                case "protected":
                    self.needsSiteConfirmation = false
                    self.showError("此片源受内容保护，暂无法播放。")
                    return
                case "prime":
                    await self.webView.setAllMediaPlaybackSuspended(false)
                    primed = true
                case "media":
                    if let value, let (source, tracks, options, fixedVariants, lines) = await self.makeSource(value),
                       !Task.isCancelled, self.generation == current {
                        PerfLog.logger.info("Playback resolved reused=\(reused) ms=\(PerfLog.elapsedMs(since: started)) attempt=\(attempt) subs=\(tracks.count) qualities=\(options.count) lines=\(lines.count)")
                        if self.hasWebView {
                            self.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
                            if self.ownsWebView {
                                self.unloadToBlank()
                            }
                        }
                        self.frames.removeAll()
                        self.activateResolvedMedia(source: source, tracks: tracks, options: options, fixedVariants: fixedVariants, lines: lines)
                        return
                    }
                default: break
                }
                attempt += 1
                let delayMs = attempt < 8 ? 250 : 400
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self, !Task.isCancelled, self.active, self.generation == current, self.mode == .loading else { return }
            self.showError("暂未解析到直连视频流，请重新载入或稍后重试。")
        }
    }

    private var highestFixedQuality: VideoQualityOption? {
        rawVariants.max { lhs, rhs in
            if lhs.height != rhs.height { return lhs.height < rhs.height }
            return lhs.bandwidth < rhs.bandwidth
        }
    }

    private func activateResolvedMedia(
        source: FilmSource,
        tracks: [SubtitleTrack],
        options: [VideoQualityOption],
        fixedVariants: [VideoQualityOption],
        lines: [VideoSourceLine]
    ) {
        timeout?.cancel()
        subtitleTracks = tracks
        sourceLines = lines
        selectedSourceLine = lines.first
        rawVariants = fixedVariants
        qualityOptions = options
        // 投屏大屏时优先直出最高固定清晰度（单档），避免电视锁死低档或同时拉多档；本机观看默认「自动（自适应）」。
        let castingAtStart = isExternalOutputActive
        let defaultChoice: VideoQualityOption? = if castingAtStart, let best = highestFixedQuality {
            best
        } else {
            options.first(where: { $0.isAuto })
                ?? fixedVariants.first
                ?? options.first(where: { $0.url == source.url })
                ?? options.first
        }
        selectedQuality = defaultChoice
        let resolvedSource: FilmSource
        if castingAtStart, let best = defaultChoice, !best.isAuto, source.syntheticMasterPlaylist != nil {
            var updatedOrigins = source.origins
            updatedOrigins.insert(FilmSource.origin(best.url))
            var updatedPlaylists = source.playlists
            updatedPlaylists.insert(best.url)
            resolvedSource = FilmSource(
                url: best.url,
                page: source.page,
                userAgent: source.userAgent,
                referrerPolicy: source.referrerPolicy,
                cors: source.cors,
                origins: updatedOrigins,
                cookies: source.cookies,
                playlists: updatedPlaylists,
                syntheticMasterPlaylist: nil
            )
        } else {
            resolvedSource = source
        }
        PlaybackDiag.log("ACTIVATE line=\(selectedSourceLine?.label ?? "-") q=\(defaultChoice?.label ?? "-") abr=\(resolvedSource.syntheticMasterPlaylist != nil) variants=\(fixedVariants.count) lines=\(lines.count) subs=\(tracks.count)")
        self.source = resolvedSource
        if excerptLength == nil, let firstTrack = tracks.first {
            selectSubtitleTrack(firstTrack)
        }

        let needsRelay = renewals > 0 || castingAtStart ||
            resolvedSource.syntheticMasterPlaylist != nil ||
            resolvedSource.url.pathExtension.lowercased() != "m3u8"
        if needsRelay {
            connectRelay(resolvedSource, preferLAN: castingAtStart)
            return
        }
        installDirect(resolvedSource, resumeAt: resumeTime)
    }

    private func makeSource(from ssr: FilmSSRMedia) async -> (FilmSource, [SubtitleTrack], [VideoQualityOption], [VideoQualityOption], [VideoSourceLine])? {
        guard !ssr.userAgent.isEmpty else { return nil }
        func isSafeHTTPS(_ candidate: URL) -> Bool {
            candidate.scheme?.lowercased() == "https" &&
                candidate.user == nil &&
                candidate.password == nil &&
                !(candidate.host?.isEmpty ?? true)
        }
        let parsedLines: [VideoSourceLine] = ssr.sourceLines.compactMap { line in
            guard !line.id.isEmpty, !line.label.isEmpty, isSafeHTTPS(line.url) else { return nil }
            let variants: [VideoQualityOption] = line.variants.compactMap { v in
                guard isSafeHTTPS(v.url) else { return nil }
                let label = !v.label.isEmpty ? v.label : (v.height >= 2160 ? "4K (2160p)" : (v.height > 0 ? "\(v.height)p" : "默认"))
                return VideoQualityOption(url: v.url, label: label, width: v.width, height: v.height, bandwidth: v.bandwidth)
            }
            return VideoSourceLine(id: line.id, label: line.label, url: variants.first?.url ?? line.url, variants: variants)
        }
        let fallbackVariants: [VideoQualityOption] = ssr.variants.compactMap { v in
            guard isSafeHTTPS(v.url) else { return nil }
            let label = !v.label.isEmpty ? v.label : (v.height >= 2160 ? "4K (2160p)" : (v.height > 0 ? "\(v.height)p" : "默认"))
            return VideoQualityOption(url: v.url, label: label, width: v.width, height: v.height, bandwidth: v.bandwidth)
        }
        let fixedVariants = parsedLines.first?.variants.isEmpty == false ? (parsedLines.first?.variants ?? []) : fallbackVariants
        let primaryURL = parsedLines.first?.url ?? fixedVariants.first?.url ?? ssr.url
        guard isSafeHTTPS(primaryURL) else { return nil }

        var origins = Set(ssr.origins.compactMap(URL.init(string:)).map(FilmSource.origin))
            .union([FilmSource.origin(primaryURL), FilmSource.origin(ssr.url), FilmSource.origin(ssr.page)])
        var playlists = Set(ssr.playlists)
        playlists.insert(primaryURL)
        for variant in fixedVariants {
            origins.insert(FilmSource.origin(variant.url))
            playlists.insert(variant.url)
        }
        for line in parsedLines {
            origins.insert(FilmSource.origin(line.url))
            playlists.insert(line.url)
            for variant in line.variants {
                origins.insert(FilmSource.origin(variant.url))
                playlists.insert(variant.url)
            }
        }
        for sub in ssr.subtitles where isSafeHTTPS(sub.url) {
            origins.insert(FilmSource.origin(sub.url))
        }
        let displayOptions = Self.buildQualityOptions(from: fixedVariants, fallbackURL: primaryURL)
        let syntheticMaster = Self.buildSyntheticMasterPlaylist(for: fixedVariants)
        let cookies = FilmSource.sessionCookies(await WKWebsiteDataStore.default().httpCookieStore.allCookies(), for: origins)
        let result = FilmSource(
            url: primaryURL,
            page: ssr.page,
            userAgent: ssr.userAgent,
            referrerPolicy: ssr.policy ?? "strict-origin-when-cross-origin",
            cors: ssr.cors ?? true,
            origins: origins,
            cookies: cookies,
            playlists: playlists,
            syntheticMasterPlaylist: syntheticMaster
        )
        guard result.permits(primaryURL) else { return nil }
        let tracks: [SubtitleTrack] = ssr.subtitles.compactMap { sub in
            guard isSafeHTTPS(sub.url) else { return nil }
            let label = sub.label.isEmpty ? "字幕" : sub.label
            return SubtitleTrack(url: sub.url, label: label, lang: sub.lang.isEmpty ? "zh" : sub.lang)
        }
        if tracks.isEmpty, let diag = ssr.subDiag, !diag.isEmpty {
            PlaybackDiag.log("SUB_EMPTY_SSR \(diag)")
        }
        return (result, tracks, displayOptions, fixedVariants, parsedLines)
    }

    private func installDirect(_ source: FilmSource, resumeAt seconds: Double, seamless: Bool = false) {
        let cookies = source.cookies.filter { cookie in
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let host = source.url.host?.lowercased() ?? ""
            let urlPath = source.url.path.isEmpty ? "/" : source.url.path
            let prefix = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
            return (host == domain || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))) &&
                (urlPath == cookie.path || urlPath.hasPrefix(prefix)) && (!cookie.isSecure || source.url.scheme == "https")
        }
        let options: [String: Any] = [
            AVURLAssetHTTPCookiesKey: cookies, AVURLAssetHTTPUserAgentKey: source.userAgent
        ]
        install(AVURLAsset(url: source.url, options: options), resumeAt: seconds, seamless: seamless)
    }

    /// 按当前站点实测分片字节率校准各档位 BANDWIDTH（避免低估 1080p 码率导致 AVPlayer 误判带宽强行升档卡死）。
    private static func calibratedBandwidth(height: Int, rawBandwidth: Int) -> Int {
        let empirical: Int
        if height >= 2160 {
            empirical = 12_000_000
        } else if height >= 1440 {
            empirical = 8_000_000
        } else if height >= 1080 {
            empirical = 5_500_000
        } else if height >= 720 {
            empirical = 2_400_000
        } else if height >= 480 {
            empirical = 1_100_000
        } else if height >= 360 {
            empirical = 650_000
        } else if height > 0 {
            empirical = 380_000
        } else {
            empirical = 1_200_000
        }
        if rawBandwidth >= Int(Double(empirical) * 0.7) {
            return rawBandwidth
        }
        return empirical
    }

    private static func buildSyntheticMasterPlaylist(for variants: [VideoQualityOption]) -> String? {
        guard variants.count > 1 else { return nil }
        // 按 >=480p 升序排前、<480p 排后，配合校准后的实测码率避免自动模式误降 240p
        let eligible = variants.filter { $0.height >= 480 }.sorted { lhs, rhs in
            if lhs.height != rhs.height { return lhs.height < rhs.height }
            return lhs.bandwidth < rhs.bandwidth
        }
        let low = variants.filter { $0.height < 480 }.sorted { lhs, rhs in
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            return lhs.bandwidth > rhs.bandwidth
        }
        let ordered = eligible.isEmpty ? low : (eligible + low)
        var lines = ["#EXTM3U", "#EXT-X-VERSION:3"]
        for item in ordered {
            let estimatedBandwidth = calibratedBandwidth(height: item.height, rawBandwidth: item.bandwidth)
            var attrs = ["BANDWIDTH=\(estimatedBandwidth)"]
            if item.height > 0 {
                let width = item.width > 0 ? item.width : max(1, (item.height * 16) / 9)
                attrs.append("RESOLUTION=\(width)x\(item.height)")
            }
            lines.append("#EXT-X-STREAM-INF:\(attrs.joined(separator: ","))")
            lines.append(item.url.absoluteString)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func parseVariants(_ dicts: [[String: Any]]) -> [VideoQualityOption] {
        dicts.compactMap { item in
            guard let rawURL = item["url"] as? String,
                  let variantURL = URL(string: rawURL),
                  variantURL.scheme?.lowercased() == "https",
                  variantURL.user == nil,
                  variantURL.password == nil,
                  let variantHost = variantURL.host, !variantHost.isEmpty else { return nil }
            let width = (item["width"] as? NSNumber)?.intValue ?? 0
            let height = (item["height"] as? NSNumber)?.intValue ?? 0
            let bandwidth = (item["bandwidth"] as? NSNumber)?.intValue ?? 0
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (height >= 2160 ? "4K (2160p)" : (height > 0 ? "\(height)p" : "默认"))
            return VideoQualityOption(url: variantURL, label: label, width: width, height: height, bandwidth: bandwidth)
        }
    }

    private static func buildQualityOptions(from fixedVariants: [VideoQualityOption], fallbackURL: URL) -> [VideoQualityOption] {
        var displayOptions: [VideoQualityOption] = []
        if fixedVariants.count > 1 {
            displayOptions.append(VideoQualityOption(
                url: fallbackURL,
                label: "自动（自适应）",
                width: 0,
                height: 0,
                bandwidth: 0,
                isAuto: true
            ))
        }
        displayOptions.append(contentsOf: fixedVariants)
        return displayOptions
    }

    private func makeSource(_ value: [String: Any]) async -> (FilmSource, [SubtitleTrack], [VideoQualityOption], [VideoQualityOption], [VideoSourceLine])? {
        guard let address = value["url"] as? String, let url = URL(string: address),
              let document = value["page"] as? String, let page = URL(string: document),
              let userAgent = value["userAgent"] as? String, !userAgent.isEmpty else { return nil }
        let rawLineDicts = value["sourceLines"] as? [[String: Any]] ?? []
        let parsedLines: [VideoSourceLine] = rawLineDicts.compactMap { item in
            guard let id = item["id"] as? String, !id.isEmpty,
                  let label = item["label"] as? String, !label.isEmpty,
                  let rawURL = item["url"] as? String,
                  let lineURL = URL(string: rawURL),
                  lineURL.scheme?.lowercased() == "https",
                  lineURL.user == nil,
                  lineURL.password == nil,
                  let lineHost = lineURL.host, !lineHost.isEmpty else { return nil }
            let variants = Self.parseVariants(item["variants"] as? [[String: Any]] ?? [])
            return VideoSourceLine(id: id, label: label, url: variants.first?.url ?? lineURL, variants: variants)
        }
        let fixedVariants = parsedLines.first?.variants.isEmpty == false
            ? (parsedLines.first?.variants ?? [])
            : Self.parseVariants(value["variants"] as? [[String: Any]] ?? [])
        let primaryURL = parsedLines.first?.url ?? fixedVariants.first?.url ?? url
        var origins = Set((value["origins"] as? [String] ?? []).compactMap(URL.init(string:)).map(FilmSource.origin))
            .union([FilmSource.origin(primaryURL), FilmSource.origin(url), FilmSource.origin(page)])
        var playlists = Set((value["playlists"] as? [String] ?? []).compactMap(URL.init(string:)))
        playlists.insert(primaryURL)
        for variant in fixedVariants {
            origins.insert(FilmSource.origin(variant.url))
            playlists.insert(variant.url)
        }
        for line in parsedLines {
            origins.insert(FilmSource.origin(line.url))
            playlists.insert(line.url)
            for variant in line.variants {
                origins.insert(FilmSource.origin(variant.url))
                playlists.insert(variant.url)
            }
        }
        let rawSubs = value["subtitles"] as? [[String: Any]] ?? []
        let tracks: [SubtitleTrack] = rawSubs.compactMap { item in
            guard let rawURL = item["url"] as? String,
                  let subURL = URL(string: rawURL),
                  subURL.scheme?.lowercased() == "https",
                  subURL.user == nil,
                  subURL.password == nil,
                  let subHost = subURL.host, !subHost.isEmpty else { return nil }
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "字幕"
            let lang = (item["lang"] as? String) ?? "zh"
            return SubtitleTrack(url: subURL, label: label, lang: lang)
        }
        for track in tracks {
            origins.insert(FilmSource.origin(track.url))
        }
        // 多清晰度时默认提供「自动（自适应）」+ 各手动固定清晰度，并生成合成多码率 Master Playlist
        let displayOptions = Self.buildQualityOptions(from: fixedVariants, fallbackURL: primaryURL)
        let syntheticMaster = Self.buildSyntheticMasterPlaylist(for: fixedVariants)
        let cookies = FilmSource.sessionCookies(await WKWebsiteDataStore.default().httpCookieStore.allCookies(), for: origins)
        let result = FilmSource(
            url: primaryURL,
            page: page,
            userAgent: userAgent,
            referrerPolicy: value["policy"] as? String ?? "strict-origin-when-cross-origin",
            cors: value["cors"] as? Bool ?? false,
            origins: origins,
            cookies: cookies,
            playlists: playlists,
            syntheticMasterPlaylist: syntheticMaster
        )
        guard result.permits(primaryURL) else { return nil }
        if tracks.isEmpty, let diag = value["subDiag"] as? String, !diag.isEmpty {
            PlaybackDiag.log("SUB_EMPTY_WV \(diag)")
        }
        return (result, tracks, displayOptions, fixedVariants, parsedLines)
    }

    private func install(_ asset: AVURLAsset, resumeAt seconds: Double, seamless: Bool = false) {
        if seamless {
            detachItemObservers()
        } else {
            removeItem()
            status = "正在缓冲"
        }
        if seconds.isFinite && seconds > 0.5 {
            resumeTime = seconds
            pendingSeek = seconds
        }
        let item = AVPlayerItem(asset: asset)
        item.startsOnFirstEligibleVariant = true
        if let excerptLength {
            item.forwardPlaybackEndTime = CMTime(seconds: excerptLength, preferredTimescale: 600)
            item.preferredForwardBufferDuration = 2
        } else {
            // 正常播放保持 35 秒前向缓冲平抑 CDN 抖动；仅在未缓冲 Seek 恢复期临时降为 3 秒
            item.preferredForwardBufferDuration = Self.normalForwardBufferDuration
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                                                   object: item, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor in self?.recover(item, error: error) }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                             object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                self.timeout?.cancel()
                self.playingSince = nil
                self.buffering = false
                self.playing = false
                self.ended = true
                self.status = "播放完成"
            }
        }
        accessLogObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemNewAccessLogEntry,
                                                                   object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item,
                      let event = item.accessLog()?.events.last else { return }
                let size = item.presentationSize
                let res = size.width > 0 && size.height > 0 ? "\(Int(size.width))x\(Int(size.height))" : "-"
                let indKbps = event.indicatedBitrate > 0 ? Int((event.indicatedBitrate / 1000).rounded()) : 0
                let obsKbps = event.observedBitrate > 0 ? Int((event.observedBitrate / 1000).rounded()) : 0
                let cur = item.currentTime().seconds
                let safeCur = cur.isFinite ? cur : 0
                let bufRem = max(0, self.bufferedEnd(for: item, at: safeCur) - safeCur)
                PlaybackDiag.log("ABR_LOG res=\(res) ind=\(indKbps)k obs=\(obsKbps)k stalls=\(event.numberOfStalls) cur=\(String(format: "%.1f", safeCur)) bufRem=\(String(format: "%.1f", bufRem))")
            }
        }
        sizeObservation = item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                let size = item.presentationSize
                guard size.width > 0 && size.height > 0 else { return }
                let res = "\(Int(size.width))x\(Int(size.height))"
                guard res != self.lastLoggedResolution else { return }
                self.lastLoggedResolution = res
                let cur = item.currentTime().seconds
                let safeCur = cur.isFinite ? cur : 0
                let bufRem = max(0, self.bufferedEnd(for: item, at: safeCur) - safeCur)
                PlaybackDiag.log("ABR_RES \(res) cur=\(String(format: "%.1f", safeCur)) bufRem=\(String(format: "%.1f", bufRem))")
            }
        }
        bufferRangesObservation = item.observe(\.loadedTimeRanges, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.evaluateSeekFastResume(for: item)
            }
        }
        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.evaluateSeekFastResume(for: item)
            }
        }
        bufferLikelyObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                self?.evaluateSeekFastResume(for: item)
            }
        }
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.active, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    PlaybackDiag.log("ITEM_READY resume=\(Int(seconds))")
                    self.needsSiteConfirmation = false
                    self.mode = .native
                    self.updateTimeline()
                    if self.wantsPlayback { self.player.play() }
                case .failed: self.recover(item)
                default: break
                }
            }
        }
        playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch player.timeControlStatus {
                case .playing:
                    let cur = item.currentTime().seconds
                    let safeCur = cur.isFinite ? cur : 0
                    let bufEnd = self.bufferedEnd(for: item, at: safeCur)
                    let size = item.presentationSize
                    let res = size.width > 0 && size.height > 0 ? "\(Int(size.width))x\(Int(size.height))" : "-"
                    PlaybackDiag.log("TC_PLAYING res=\(res) cur=\(String(format: "%.1f", safeCur)) buf=\(String(format: "%.1f", bufEnd)) bufRem=\(String(format: "%.1f", max(0, bufEnd - safeCur)))")
                    self.wantsPlayback = true
                    if self.playingSince == nil { self.playingSince = Date() }
                    self.timeout?.cancel()
                    self.status = "正在播放"
                    self.buffering = false
                    self.ended = false
                    self.playing = true
                    self.hasPlayed = true
                    self.restoreNormalForwardBuffer(on: item)
                    self.scheduleSeekBitrateCapRelease(for: item)
                    self.completeSeekDiagIfReady(item: item)
                case .paused:
                    if self.usingSystemControls, item.status == .readyToPlay, self.playing {
                        self.wantsPlayback = false
                    }
                    let cur = item.currentTime().seconds
                    let safeCur = cur.isFinite ? cur : 0
                    let bufRem = max(0, self.bufferedEnd(for: item, at: safeCur) - safeCur)
                    PlaybackDiag.log("TC_PAUSED user=\(!self.wantsPlayback) cur=\(String(format: "%.1f", safeCur)) bufRem=\(String(format: "%.1f", bufRem))")
                    self.restoreNormalForwardBuffer(on: item)
                    self.seekBitrateReleaseTask?.cancel()
                    self.seekBitrateReleaseTask = nil
                    self.playingSince = nil
                    self.buffering = false
                    if !self.ended && (item.status == .readyToPlay || !self.wantsPlayback) {
                        self.status = "已暂停"
                    }
                    self.playing = false
                case .waitingToPlayAtSpecifiedRate:
                    let cur = item.currentTime().seconds
                    let buf = cur.isFinite ? self.bufferedEnd(for: item, at: cur) : 0
                    let contig = cur.isFinite ? self.contiguousBufferedSeconds(for: item, at: cur) : 0
                    PlaybackDiag.log("TC_WAITING reason=\(player.reasonForWaitingToPlay?.rawValue ?? "-") cur=\(String(format: "%.1f", cur.isFinite ? cur : -1)) buf=\(String(format: "%.1f", buf)) contig=\(String(format: "%.1f", contig)) empty=\(item.isPlaybackBufferEmpty) likely=\(item.isPlaybackLikelyToKeepUp)")
                    self.seekBitrateReleaseTask?.cancel()
                    self.seekBitrateReleaseTask = nil
                    self.playingSince = nil
                    self.status = "正在缓冲"
                    self.buffering = self.wantsPlayback
                    self.ended = false
                    self.playing = self.wantsPlayback
                    self.evaluateSeekFastResume(for: item)
                    self.armTimeout(for: item)
                @unknown default: break
                }
            }
        }
        player.replaceCurrentItem(with: item)
        // 断点续播在 play() 之前立即 seek，避免 AVPlayer 先白拉 seg=0~3 再取消跳到目标分片
        if seconds.isFinite && seconds > 0.5 {
            performSeek(to: seconds, restoring: true, source: .restore)
        }
        if wantsPlayback { player.play() }
        armTimeout(for: item)
    }

    private func updateTimeline() {
        guard mode == .native, let item = player.currentItem, item.status == .readyToPlay else { return }
        let measured = item.duration.seconds
        let duration = measured.isFinite && measured > 0 ? measured : 0
        let range = item.seekableTimeRanges.last?.timeRangeValue
        let lower = duration > 0 ? 0 : range?.start.seconds ?? 0
        let upper = duration > 0 ? duration : range?.end.seconds ?? 0
        let now = pendingSeek ?? player.currentTime().seconds
        let safeNow = now.isFinite ? max(0, now) : 0
        let next = Timeline(elapsed: safeNow,
                            start: lower.isFinite ? max(0, lower) : 0,
                            end: upper.isFinite ? max(0, upper) : 0, duration: duration)
        if timeline != next { timeline = next }
        refreshActiveSubtitle(at: safeNow)
        if pendingSeek == nil, now.isFinite, now > 0 { resumeTime = now }
        if player.timeControlStatus == .playing {
            completeSeekDiagIfReady(item: item)
        }
        if let playingSince, Date().timeIntervalSince(playingSince) >= 30 {
            renewals = 0
            refreshedAfterDenial = false
            lastFailure = nil
        }
    }

    private func isPositionBuffered(_ item: AVPlayerItem, at position: Double) -> Bool {
        item.loadedTimeRanges.map(\.timeRangeValue).contains { range in
            range.start.seconds <= position + 0.5 && range.end.seconds >= position + 2.0
        }
    }

    private func completeSeekDiagIfReady(item: AVPlayerItem) {
        guard let diag = activeSeekDiag, pendingSeek == nil, player.timeControlStatus == .playing else { return }
        let cur = item.currentTime().seconds
        guard cur.isFinite, abs(cur - diag.target) <= 4.0 else { return }
        activeSeekDiag = nil
        let size = item.presentationSize
        let res = size.width > 0 && size.height > 0 ? "\(Int(size.width))x\(Int(size.height))" : "-"
        let bufRem = max(0, bufferedEnd(for: item, at: cur) - cur)
        PlaybackDiag.log("SEEK_PLAYING seq=\(diag.seq) src=\(diag.source.rawValue) cur=\(String(format: "%.1f", cur)) res=\(res) ms=\(PlaybackDiag.elapsedMs(since: diag.startedAt)) bufRem=\(String(format: "%.1f", bufRem))")
    }

    func seek(to seconds: Double, source: SeekSource = .other) {
        guard mode == .native, seconds.isFinite, timeline.canSeek else { return }
        let target = min(timeline.end, max(timeline.start, seconds))
        if source == .skip, let item = player.currentItem, !isPositionBuffered(item, at: target) {
            // 连续双击快进/快退：立即更新界面目标时间，180ms 内合并网络预热与 Seek，避免连点产生多次无效下载
            resumeTime = target
            pendingSeek = target
            updateTimeline()
            skipCoalesceTask?.cancel()
            skipCoalesceTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, !Task.isCancelled else { return }
                self.skipCoalesceTask = nil
                self.performSeek(to: target, restoring: false, source: .skip)
            }
            return
        }
        skipCoalesceTask?.cancel()
        skipCoalesceTask = nil
        performSeek(to: target, restoring: false, source: source)
    }

    /// 严格计算覆盖当前播放位置的连续可播放缓冲时长（不含存在间隙的前方区间）。
    private func contiguousBufferedSeconds(for item: AVPlayerItem, at position: Double) -> Double {
        guard position.isFinite else { return 0 }
        let coveringEnds = item.loadedTimeRanges.map(\.timeRangeValue).compactMap { range -> Double? in
            let start = range.start.seconds
            let end = range.end.seconds
            guard start.isFinite, end.isFinite, start <= position + 0.15, end > position else { return nil }
            return end
        }
        guard let maxEnd = coveringEnds.max() else { return 0 }
        return max(0, maxEnd - position)
    }

    private func restoreNormalForwardBuffer(on item: AVPlayerItem?) {
        activeSeekRecoverySeq = nil
        seekCallbackCompletedSeq = nil
        seekImmediatePlayTriggeredSeq = nil
        guard let item else { return }
        item.preferredForwardBufferDuration = excerptLength != nil ? 2 : Self.normalForwardBufferDuration
    }

    private func scheduleSeekBitrateCapRelease(for item: AVPlayerItem) {
        guard selectedQuality?.isAuto == true, item.preferredPeakBitRate > 0 else { return }
        seekBitrateReleaseTask?.cancel()
        seekBitrateReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled, self.active, self.player.currentItem === item,
                  self.player.timeControlStatus == .playing,
                  self.selectedQuality?.isAuto == true else { return }
            self.seekBitrateReleaseTask = nil
            item.preferredPeakBitRate = 0
            PlaybackDiag.log("ABR_CAP bps=0k reason=seek_release")
        }
    }

    /// 当未缓冲 Seek 回调完成且覆盖当前位置的连续缓冲达到阈值时，主动调用一次 playImmediately 避免空等 35s 缓冲。
    private func evaluateSeekFastResume(for item: AVPlayerItem) {
        guard active, mode == .native, player.currentItem === item,
              let seq = activeSeekRecoverySeq, seq == seekSequence,
              seekCallbackCompletedSeq == seq,
              seekImmediatePlayTriggeredSeq != seq,
              wantsPlayback,
              player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
              player.reasonForWaitingToPlay == .toMinimizeStalls,
              !item.isPlaybackBufferEmpty,
              let diag = activeSeekDiag else { return }
        let cur = item.currentTime().seconds
        guard cur.isFinite, abs(cur - diag.target) <= 4.0 else { return }
        let contiguous = contiguousBufferedSeconds(for: item, at: cur)
        guard contiguous >= Self.seekImmediatePlayMinBuffer else { return }
        seekImmediatePlayTriggeredSeq = seq
        restoreNormalForwardBuffer(on: item)
        let targetRate = player.defaultRate > 0 ? player.defaultRate : 1.0
        PlaybackDiag.log("SEEK_PLAY_IMMEDIATELY seq=\(seq) cur=\(String(format: "%.1f", cur)) contig=\(String(format: "%.1f", contiguous)) likely=\(item.isPlaybackLikelyToKeepUp) rate=\(targetRate)")
        player.playImmediately(atRate: targetRate)
    }

    private func performSeek(to target: Double, restoring: Bool = false, source: SeekSource = .other) {
        guard let item = player.currentItem else { return }
        seekSequence += 1
        let request = seekSequence
        let rawFrom = item.currentTime().seconds
        let from = rawFrom.isFinite ? max(0, rawFrom) : timeline.elapsed
        let alreadyBuffered = isPositionBuffered(item, at: target)
        let startedAt = ContinuousClock.now
        resumeTime = target
        pendingSeek = target
        updateTimeline()
        if !restoring {
            activeSeekDiag = ActiveSeekDiag(
                seq: request,
                from: from,
                target: target,
                source: source,
                startedAt: startedAt,
                wasPlaying: wantsPlayback
            )
            let useFastSeekRecovery = !alreadyBuffered && excerptLength == nil && wantsPlayback
            let useAuto480Recovery = useFastSeekRecovery && selectedQuality?.isAuto == true && abs(target - from) > 30
            if useFastSeekRecovery {
                activeSeekRecoverySeq = request
                seekCallbackCompletedSeq = nil
                seekImmediatePlayTriggeredSeq = nil
                item.preferredForwardBufferDuration = Self.seekRecoveryForwardBufferDuration
            } else {
                restoreNormalForwardBuffer(on: item)
            }
            if useAuto480Recovery {
                seekBitrateReleaseTask?.cancel()
                seekBitrateReleaseTask = nil
                item.preferredPeakBitRate = Self.autoSeekCap480BitRate
                PlaybackDiag.log("ABR_CAP bps=\(Int(Self.autoSeekCap480BitRate / 1000))k reason=seek480")
            }
            PlaybackDiag.log("SEEK_START seq=\(request) src=\(source.rawValue) from=\(String(format: "%.1f", from)) target=\(String(format: "%.1f", target)) buffered=\(alreadyBuffered) wantsPlay=\(wantsPlayback) fast480=\(useAuto480Recovery)")
            // 与 AVPlayer.seek 并行通知中继提前清理旧预取并预热新目标分片
            if !alreadyBuffered {
                relay?.prepareForSeek(to: target, sequence: request, preferFastStartVariant: useAuto480Recovery)
            }
        }
        let tolerance = source == .jump ? CMTime.zero : CMTime(seconds: 1.0, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance,
                    toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekSequence == request, self.player.currentItem === item else { return }
                if restoring && !finished {
                    self.recover(item, detail: "播放器未能恢复进度")
                    return
                }
                self.pendingSeek = nil
                self.updateTimeline()
                if !restoring {
                    let cur = item.currentTime().seconds
                    let safeCur = cur.isFinite ? cur : target
                    let bufRem = max(0, self.bufferedEnd(for: item, at: safeCur) - safeCur)
                    let contig = self.contiguousBufferedSeconds(for: item, at: safeCur)
                    PlaybackDiag.log("SEEK_CB seq=\(request) finished=\(finished) ms=\(PlaybackDiag.elapsedMs(since: startedAt)) cur=\(String(format: "%.1f", safeCur)) bufRem=\(String(format: "%.1f", bufRem)) contig=\(String(format: "%.1f", contig)) empty=\(item.isPlaybackBufferEmpty) likely=\(item.isPlaybackLikelyToKeepUp)")
                    if !self.wantsPlayback {
                        self.activeSeekDiag = nil
                        self.restoreNormalForwardBuffer(on: item)
                    } else if finished {
                        if self.activeSeekRecoverySeq == request {
                            self.seekCallbackCompletedSeq = request
                        }
                        self.completeSeekDiagIfReady(item: item)
                        self.evaluateSeekFastResume(for: item)
                    }
                }
            }
        }
    }

    func skip(_ offset: Int) {
        let current = player.currentTime().seconds
        seek(to: (pendingSeek ?? (current.isFinite ? current : timeline.elapsed)) + Double(offset), source: .skip)
    }

    func togglePlayback() {
        guard mode == .native else { return }
        // 中途缓冲时禁止误触暂停；播完时一键重播
        if buffering && wantsPlayback { return }
        if ended {
            ended = false
            wantsPlayback = true
            seek(to: 0)
            player.play()
            return
        }
        if player.timeControlStatus != .paused {
            wantsPlayback = false
            player.pause()
        } else {
            wantsPlayback = true
            if timeline.duration > 0 && timeline.elapsed >= timeline.duration - 0.3 { seek(to: 0) }
            player.play()
            if let item = player.currentItem, item.status == .unknown {
                armTimeout(for: item)
            }
        }
    }

    func setRate(_ value: Double) {
        let rate = Float(PlayerPreferences.rates.contains(value) ? value : 1)
        let running = player.timeControlStatus == .playing
        player.defaultRate = rate
        if running { player.rate = rate }
    }

    func setVolume(_ value: Double) {
        player.volume = Float(min(1, max(0, value)))
    }

    func reloadFilm() {
        renewals = 0
        refreshedAfterDenial = false
        needsSiteConfirmation = false
        lastFailure = nil
        if let record = activeOfflineRecord {
            reset(preserveOffline: true)
            loadOfflineRecord(record, at: resumeTime)
            return
        }
        reloadSource()
    }

    private func reloadSource() {
        reset()
        installMediaScripts()
        mode = .loading
        load(URLRequest(url: entry, cachePolicy: .reloadIgnoringLocalCacheData))
    }

    private func bufferedEnd(for item: AVPlayerItem, at position: Double) -> Double {
        item.loadedTimeRanges.map(\.timeRangeValue).filter {
            $0.start.seconds <= position + 1 && $0.end.seconds >= position
        }.map { $0.end.seconds }.max() ?? position
    }

    private func armTimeout(for item: AVPlayerItem) {
        timeout?.cancel()
        guard wantsPlayback else { return }
        let position = item.currentTime().seconds
        let start = position.isFinite ? position : 0
        let buffered = bufferedEnd(for: item, at: start)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, self.wantsPlayback, self.player.currentItem === item,
                  item.status == .unknown || self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate else { return }
            let now = item.currentTime().seconds
            if now > start + 0.25 || self.bufferedEnd(for: item, at: start) > buffered + 0.25 {
                self.armTimeout(for: item)
            } else {
                self.recover(item, detail: "缓冲连续 30 秒没有进展")
            }
        }
    }

    private func recover(_ item: AVPlayerItem, error: NSError? = nil, detail: String? = nil) {
        guard active, player.currentItem === item else { return }
        let now = item.currentTime().seconds
        resumeTime = pendingSeek ?? (now.isFinite && now > 0 ? now : resumeTime)
        let cause = error ?? (item.error as NSError?)
        let log = item.errorLog()?.events.last
        if offlineServer != nil {
            lastFailure = cause.map { "\($0.domain) \($0.code)" }
                ?? log.map { "\($0.errorDomain) \($0.errorStatusCode)" } ?? detail ?? lastFailure
            showError("离线影片播放异常，请尝试重新载入或重新缓存。", preserveOffline: true)
            return
        }
        guard let source else { return }
        let upstream = relay?.recentFailure
        let httpStatus = upstream?.httpStatus ?? log?.errorStatusCode
        lastFailure = upstream?.reason ?? cause.map { "\($0.domain) \($0.code)" }
            ?? log.map { "\($0.errorDomain) \($0.errorStatusCode)" } ?? detail ?? lastFailure
        if httpStatus == 401 || httpStatus == 403 {
            needsSiteConfirmation = true
            if upstream == nil, let httpStatus { lastFailure = "媒体请求返回 HTTP \(httpStatus)" }
            if refreshedAfterDenial {
                showError("站点刷新后仍拒绝媒体请求，请前往影片页确认访问权限。")
            } else {
                refreshedAfterDenial = true
                renewals += 1
                reloadSource()
            }
        } else if relay == nil {
            connectRelay(source, preferLAN: isExternalOutputActive)
        } else if usingLANRelay,
                  (!isExternalOutputActive || cause?.code == NSURLErrorAppTransportSecurityRequiresSecureConnection),
                  let loopback = relay?.entryURL(preferLAN: false) {
            usingLANRelay = false
            install(AVURLAsset(url: loopback), resumeAt: resumeTime)
        } else if renewals < 2 {
            renewals += 1
            reloadSource()
        } else {
            showError("刷新片源后仍无法继续播放，请稍后重试。")
        }
    }

    private var isExternalOutputActive: Bool {
        player.isExternalPlaybackActive ||
            AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    private func ensureLANRelayForExternalPlayback() {
        guard active, isExternalOutputActive else { return }
        let current = player.currentTime().seconds
        if current.isFinite && current > 0 { resumeTime = current }
        if let offlineServer {
            guard !usingLANRelay, let lanURL = offlineServer.entryURL(preferLAN: true), lanURL.host != "127.0.0.1" else { return }
            usingLANRelay = true
            install(AVURLAsset(url: lanURL), resumeAt: resumeTime, seamless: mode == .native)
            return
        }
        guard let source else { return }
        // 进入隔空播放且仍处于「自动」多码率模式时，自动切到最高固定清晰度单档直出，避免电视锁死低档或同时拉多档。
        if selectedQuality?.isAuto == true, let best = highestFixedQuality {
            selectedQuality = best
            PlaybackDiag.log("AIRPLAY_QUALITY_UPGRADE q=\(best.label)")
            installQualitySource(url: best.url, syntheticMaster: nil, basedOn: source, seamless: mode == .native)
            return
        }
        if let relay {
            guard !usingLANRelay, let lanURL = relay.entryURL(preferLAN: true), lanURL.host != "127.0.0.1" else { return }
            usingLANRelay = true
            install(AVURLAsset(url: lanURL), resumeAt: resumeTime, seamless: mode == .native)
        } else if MediaSessionRelay.localLANIPv4() != nil {
            connectRelay(source, preferLAN: true, seamless: mode == .native)
        }
    }

    private func connectRelay(_ source: FilmSource, preferLAN: Bool = false, seamless: Bool = false, fallbackDirectOnError: Bool = false) {
        if !seamless {
            removeItem()
            mode = .loading
            status = preferLAN ? "正在通过局域网代理准备投屏" : "正在使用站点会话连接片源"
        }
        resolving?.cancel()
        let next = MediaSessionRelay(source: source, initialResumeSeconds: resumeTime)
        relay = next
        usingLANRelay = false
        cookiesDidChange(in: WKWebsiteDataStore.default().httpCookieStore)
        let current = generation
        resolving = Task { [weak self] in
            do {
                let local = try await next.start(preferLAN: preferLAN)
                guard let self, self.active, !Task.isCancelled, self.generation == current, self.relay === next else {
                    next.stop()
                    return
                }
                self.usingLANRelay = preferLAN && local.host != "127.0.0.1"
                let livePos = self.player.currentTime().seconds
                if seamless && livePos.isFinite && livePos > 0 { self.resumeTime = livePos }
                self.install(AVURLAsset(url: local), resumeAt: self.resumeTime, seamless: seamless)
            } catch {
                guard let self, self.active, !Task.isCancelled, self.generation == current, self.relay === next else { return }
                self.relay = nil
                self.usingLANRelay = false
                if fallbackDirectOnError {
                    self.installDirect(source, resumeAt: self.resumeTime, seamless: seamless)
                } else if !seamless {
                    self.showError("无法建立媒体会话，请重新载入。")
                }
            }
        }
    }

    func cookiesDidChange(in store: WKHTTPCookieStore) {
        cookieSync?.cancel()
        guard let relay else { return }
        cookieSync = Task { [weak self] in
            let cookies = await store.allCookies()
            guard !Task.isCancelled, self?.relay === relay else { return }
            relay.updateWebCookies(cookies)
        }
    }

    override func failed(_ description: String) {
        guard active else { return }
        if mode == .loading && source == nil {
            showError(description)
        }
    }

    private func detachItemObservers() {
        timeout?.cancel()
        skipCoalesceTask?.cancel()
        skipCoalesceTask = nil
        seekBitrateReleaseTask?.cancel()
        seekBitrateReleaseTask = nil
        activeSeekDiag = nil
        activeSeekRecoverySeq = nil
        seekCallbackCompletedSeq = nil
        seekImmediatePlayTriggeredSeq = nil
        seekSequence += 1
        pendingSeek = nil
        playingSince = nil
        lastLoggedResolution = nil
        itemObservation = nil
        bufferRangesObservation = nil
        bufferEmptyObservation = nil
        bufferLikelyObservation = nil
        sizeObservation = nil
        playbackObservation = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        if let accessLogObserver { NotificationCenter.default.removeObserver(accessLogObserver) }
        accessLogObserver = nil
    }

    private func removeItem() {
        detachItemObservers()
        playing = false
        buffering = false
        ended = false
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func reset(preserveOffline: Bool = false) {
        generation += 1
        cookieSync?.cancel()
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleCues = []
        activeSubtitleRawVTT = nil
        activeSubtitleText = nil
        qualityOptions = []
        rawVariants = []
        selectedQuality = nil
        sourceLines = []
        selectedSourceLine = nil
        resolving?.cancel()
        resolving = nil
        if hasWebView {
            webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
        removeItem()
        relay?.stop()
        relay = nil
        offlineServer?.stop()
        offlineServer = nil
        if !preserveOffline {
            activeOfflineRecord = nil
        }
        usingLANRelay = false
        source = nil
        frames.removeAll()
    }

    private func showError(_ message: String, preserveOffline: Bool = false) {
        let position = hasPlayed ? "上次进度 \(PlayerPreferences.clock(resumeTime))。" : ""
        let detail = lastFailure.map { "（\($0)）" } ?? ""
        reset(preserveOffline: preserveOffline)
        mode = .error(position + message + detail)
    }

    func stop() {
        active = false
        WKWebsiteDataStore.default().httpCookieStore.remove(self)
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        externalPlaybackObservation = nil
        externalPlaybackActive = false
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        reset()
        if hasWebView {
            if filmFrameHandlerInstalled {
                filmFrameHandlerInstalled = false
                webView.configuration.userContentController.removeScriptMessageHandler(forName: "filmFrame", contentWorld: .defaultClient)
            }
            if ownsWebView {
                webView.stopLoading()
            }
        }
    }
}
