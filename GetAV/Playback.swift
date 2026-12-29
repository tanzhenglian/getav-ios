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
    let isHighestFastStart: Bool

    init(
        url: URL,
        label: String,
        width: Int = 0,
        height: Int,
        bandwidth: Int,
        isAuto: Bool = false,
        isHighestFastStart: Bool = false
    ) {
        self.url = url
        self.label = label
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.isAuto = isAuto
        self.isHighestFastStart = isHighestFastStart
    }

    var id: String {
        if isHighestFastStart { return "highest-fast-start" }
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
    enum Mode: Equatable { case loading, native, webPlayer, error(String) }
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
    private var rawVariants: [VideoQualityOption] = []
    private var playingSince: Date?
    private var lastFailure: String?

    private var active = false
    private var generation = 0
    private var frames = [String: WKFrameInfo]()
    private var resolving: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var fastStartUpgradeTask: Task<Void, Never>?
    private var fastStartUpgradePending = false
    private var relay: MediaSessionRelay?
    private var source: FilmSource?
    private var itemObservation: NSKeyValueObservation?
    private var playbackObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var routeObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var endObserver: NSObjectProtocol?
    private var usingLANRelay = false

    private let excerptLength: Double?
    var usingSystemControls = false

    init(entry: URL, excerptLength: Double? = nil, existingWebView: WKWebView? = nil) {
        self.excerptLength = excerptLength
        if let existingWebView {
            super.init(reusing: existingWebView, entry: entry)
        } else {
            super.init(entry: entry, autoplay: true)
            webView.frame.size = CGSize(width: 390, height: 700)
            installMediaScripts(allowAudio: false)
        }
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        player.externalPlaybackVideoGravity = .resizeAspect
    }

    func start(at seconds: Double, rate: Double, volume: Double) {
        guard !active else { return }
        active = true
        let audioSession = AVAudioSession.sharedInstance()
        try? audioSession.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo)
        try? audioSession.setActive(true)
        webView.configuration.websiteDataStore.httpCookieStore.add(self)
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
        webView.configuration.userContentController.add(WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: "filmFrame")
        webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        if !ownsWebView,
           let current = webView.url,
           Site.allows(current),
           current.lastPathComponent.lowercased() == entry.lastPathComponent.lowercased() {
            began()
            loaded()
        } else {
            open()
        }
    }

    private func installMediaScripts(allowAudio: Bool) {
        guard ownsWebView else { return }
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        if allowAudio {
            let allowScript = WKUserScript(
                source: "window.__getavAllowAudio = true;",
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .defaultClient
            )
            controller.addUserScript(allowScript)
            return
        }
        let scripts: [(String, WKContentWorld)] = [("PlaylistObserver", .page), ("FilmMedia", .defaultClient)]
        for (name, world) in scripts {
            guard let url = Bundle.main.url(forResource: name, withExtension: "js"),
                  let source = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)
            controller.addUserScript(script)
        }
    }

    /// 切换为内嵌站点网页播放器（可使用 GetAV 原生精校字幕、有码/无码线路切换等）。
    func switchToWebPlayer() {
        guard active else { return }
        reset()
        mode = .webPlayer
        status = "网页播放器"
        installMediaScripts(allowAudio: true)
        webView.configuration.userContentController.removeAllContentRuleLists()
        webView.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        load(URLRequest(url: entry, cachePolicy: .useProtocolCachePolicy))
    }

    /// 从网页播放器切回原生 AVPlayer 模式。
    func switchToNativePlayer() {
        guard active else { return }
        reloadFilm()
    }

    /// 切换播放清晰度，保留当前进度无缝续播。
    func selectQuality(_ option: VideoQualityOption) {
        guard active, mode == .native, let currentSource = source, selectedQuality?.id != option.id else { return }
        fastStartUpgradeTask?.cancel()
        fastStartUpgradeTask = nil
        fastStartUpgradePending = false
        resolving?.cancel()
        resolving = nil
        let live = pendingSeek ?? player.currentTime().seconds
        if live.isFinite && live > 0 {
            resumeTime = live
        }
        selectedQuality = option
        let targetURL = option.isHighestFastStart ? (rawVariants.first?.url ?? option.url) : option.url
        let syntheticMaster: String? = option.isAuto ? Self.buildSyntheticMasterPlaylist(for: rawVariants) : nil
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

    /// 方案 1：480p 首片秒开并播放稳住 3 秒后，自动无缝切回并锁定最高清（1080p/4K），避免误降 240p。
    private func scheduleFastStartUpgradeIfNeeded() {
        guard fastStartUpgradePending, fastStartUpgradeTask == nil,
              selectedQuality?.isHighestFastStart == true,
              let highest = rawVariants.first else { return }
        let current = generation
        fastStartUpgradeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled, self.active, self.mode == .native,
                  self.generation == current, self.fastStartUpgradePending,
                  self.selectedQuality?.isHighestFastStart == true,
                  let currentSource = self.source else { return }
            self.fastStartUpgradeTask = nil
            self.fastStartUpgradePending = false
            guard currentSource.url != highest.url else { return }
            let live = self.pendingSeek ?? self.player.currentTime().seconds
            if live.isFinite && live > 0 {
                self.resumeTime = live
            }
            self.installQualitySource(url: highest.url, syntheticMaster: nil, basedOn: currentSource, seamless: true)
        }
    }

    func selectSubtitleTrack(_ track: SubtitleTrack?) {
        selectedSubtitleTrack = track
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleCues = []
        activeSubtitleText = nil
        guard let track, let source else { return }
        subtitleTask = Task { [weak self] in
            let cues = await Self.fetchSubtitles(track: track, source: source)
            guard let self, !Task.isCancelled, self.selectedSubtitleTrack?.id == track.id else { return }
            self.subtitleCues = cues
            self.refreshActiveSubtitle(at: self.timeline.elapsed)
        }
    }

    private static func fetchSubtitles(track: SubtitleTrack, source: FilmSource) async -> [SubtitleCue] {
        var req = source.request(track.url, method: "GET", range: nil)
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
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return [] }
            let text = String(decoding: data, as: UTF8.self)
            return WebVTTParser.parse(text)
        } catch {
            return []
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
            self.showError("站点未及时返回片源，可切换网页播放器或稍后重试。")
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

    private func allowWebAudioInClientWorld() {
        let script = """
            window.__getavAllowAudio = true;
            window.missavFilm?.setAllowAudio?.(true);
            document.querySelectorAll('video,audio').forEach(function(e){e.muted=false;});
        """
        let knownFrames = Array(frames.values)
        Task { [weak self] in
            guard let self, self.mode == .webPlayer else { return }
            _ = try? await self.evaluate(script)
            for frame in knownFrames {
                _ = try? await self.webView.evaluateJavaScript(script, in: frame, contentWorld: .defaultClient)
            }
        }
    }

    override func committed() {
        if mode == .webPlayer {
            allowWebAudioInClientWorld()
        } else {
            loaded()
        }
    }

    override func loaded() {
        if mode == .webPlayer {
            allowWebAudioInClientWorld()
            return
        }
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
                    self.showError("此片源受内容保护，建议切换网页播放器观看。")
                    return
                case "prime":
                    await self.webView.setAllMediaPlaybackSuspended(false)
                    primed = true
                case "media":
                    if let value, let (source, tracks, options, fixedVariants) = await self.makeSource(value),
                       !Task.isCancelled, self.generation == current {
                        PerfLog.logger.info("Playback resolved reused=\(reused) ms=\(PerfLog.elapsedMs(since: started)) attempt=\(attempt) subs=\(tracks.count) qualities=\(options.count)")
                        self.timeout?.cancel()
                        self.subtitleTracks = tracks
                        self.rawVariants = fixedVariants
                        self.qualityOptions = options
                        let defaultChoice = options.first(where: { $0.isHighestFastStart })
                            ?? options.first(where: { $0.url == source.url })
                            ?? options.first
                        self.selectedQuality = defaultChoice
                        if self.excerptLength == nil, let firstTrack = tracks.first {
                            self.selectSubtitleTrack(firstTrack)
                        }
                        self.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
                        if self.ownsWebView {
                            self.unloadToBlank()
                        }
                        self.frames.removeAll()

                        // 方案 1：默认「最高清」起播先用 480p（绝不进 240p）秒出首帧，播稳 3 秒后自动切回并锁定最高清
                        var activeSource = source
                        if self.excerptLength == nil,
                           defaultChoice?.isHighestFastStart == true,
                           let fastStart = Self.fastStartVariant(in: fixedVariants) {
                            self.fastStartUpgradePending = true
                            activeSource = FilmSource(
                                url: fastStart.url,
                                page: source.page,
                                userAgent: source.userAgent,
                                referrerPolicy: source.referrerPolicy,
                                cors: source.cors,
                                origins: source.origins.union([FilmSource.origin(fastStart.url)]),
                                cookies: source.cookies,
                                playlists: source.playlists.union([fastStart.url]),
                                syntheticMasterPlaylist: nil
                            )
                        } else {
                            self.fastStartUpgradePending = false
                        }
                        self.source = activeSource

                        let needsRelay = self.renewals > 0 || self.isExternalOutputActive ||
                            activeSource.syntheticMasterPlaylist != nil ||
                            activeSource.url.pathExtension.lowercased() != "m3u8"
                        if needsRelay {
                            self.connectRelay(activeSource, preferLAN: self.isExternalOutputActive)
                            return
                        }
                        self.installDirect(activeSource, resumeAt: self.resumeTime)
                        return
                    }
                default: break
                }
                attempt += 1
                let delayMs = attempt < 8 ? 250 : 400
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self, !Task.isCancelled, self.active, self.generation == current, self.mode == .loading else { return }
            self.showError("暂未解析到直连视频流，可点下方切换网页播放器直接观看。")
        }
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

    /// 选取 >=480p 且低于最高清的最低清晰度作为秒开档（典型为 480p，绝不回落 240p）。
    private static func fastStartVariant(in fixedVariants: [VideoQualityOption]) -> VideoQualityOption? {
        guard fixedVariants.count > 1, let highest = fixedVariants.first else { return nil }
        return fixedVariants
            .filter { $0.url != highest.url && $0.height >= 480 && ($0.height < highest.height || highest.height == 0) }
            .min { lhs, rhs in
                if lhs.height != rhs.height { return lhs.height < rhs.height }
                return lhs.bandwidth < rhs.bandwidth
            }
    }

    private static func calibratedBandwidth(height: Int, rawBandwidth: Int) -> Int {
        if height >= 2160 { return 4_500_000 }
        if height >= 1440 { return 2_600_000 }
        if height >= 1080 { return 1_400_000 }
        if height >= 720 { return 850_000 }
        if height >= 480 { return 450_000 }
        if height >= 360 { return 300_000 }
        if height > 0 { return 180_000 }
        return rawBandwidth > 0 ? rawBandwidth : 700_000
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

    private func makeSource(_ value: [String: Any]) async -> (FilmSource, [SubtitleTrack], [VideoQualityOption], [VideoQualityOption])? {
        guard let address = value["url"] as? String, let url = URL(string: address),
              let document = value["page"] as? String, let page = URL(string: document),
              let userAgent = value["userAgent"] as? String, !userAgent.isEmpty else { return nil }
        let rawVariantDicts = value["variants"] as? [[String: Any]] ?? []
        let fixedVariants: [VideoQualityOption] = rawVariantDicts.compactMap { item in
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
        var origins = Set((value["origins"] as? [String] ?? []).compactMap(URL.init(string:)).map(FilmSource.origin))
            .union([FilmSource.origin(url), FilmSource.origin(page)])
        var playlists = Set((value["playlists"] as? [String] ?? []).compactMap(URL.init(string:)))
        for variant in fixedVariants {
            origins.insert(FilmSource.origin(variant.url))
            playlists.insert(variant.url)
        }
        // 多清晰度时默认提供「最高清（480p 秒开升清）」+「自动（自适应）」+ 各手动固定清晰度
        var displayOptions = fixedVariants
        if fixedVariants.count > 1, let highest = fixedVariants.first {
            let autoOption = VideoQualityOption(
                url: url,
                label: "自动（自适应）",
                width: 0,
                height: 0,
                bandwidth: 0,
                isAuto: true
            )
            let highestOption = VideoQualityOption(
                url: highest.url,
                label: "最高清（480p 秒开升清）",
                width: highest.width,
                height: highest.height,
                bandwidth: highest.bandwidth,
                isHighestFastStart: true
            )
            displayOptions.insert(autoOption, at: 0)
            displayOptions.insert(highestOption, at: 0)
        }
        let cookies = FilmSource.sessionCookies(await webView.configuration.websiteDataStore.httpCookieStore.allCookies(), for: origins)
        let result = FilmSource(
            url: fixedVariants.first?.url ?? url,
            page: page,
            userAgent: userAgent,
            referrerPolicy: value["policy"] as? String ?? "strict-origin-when-cross-origin",
            cors: value["cors"] as? Bool ?? false,
            origins: origins,
            cookies: cookies,
            playlists: playlists,
            syntheticMasterPlaylist: nil
        )
        guard result.permits(url) else { return nil }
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
        return (result, tracks, displayOptions, fixedVariants)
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
            // 海外高延迟 CDN 抖动大，适当加大前向缓冲窗口，平抑单分片拥塞导致的频繁起停
            item.preferredForwardBufferDuration = 35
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
        itemObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.active, self.player.currentItem === item else { return }
                switch item.status {
                case .readyToPlay:
                    self.needsSiteConfirmation = false
                    self.mode = .native
                    if seconds.isFinite && seconds > 0.5 {
                        self.performSeek(to: seconds, restoring: true)
                    } else {
                        self.updateTimeline()
                    }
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
                    self.wantsPlayback = true
                    if self.playingSince == nil { self.playingSince = Date() }
                    self.timeout?.cancel()
                    self.status = "正在播放"
                    self.buffering = false
                    self.ended = false
                    self.playing = true
                    self.hasPlayed = true
                    self.scheduleFastStartUpgradeIfNeeded()
                case .paused:
                    if self.usingSystemControls, item.status == .readyToPlay, self.playing {
                        self.wantsPlayback = false
                    }
                    self.playingSince = nil
                    self.buffering = false
                    self.fastStartUpgradeTask?.cancel()
                    self.fastStartUpgradeTask = nil
                    if !self.ended && (item.status == .readyToPlay || !self.wantsPlayback) {
                        self.status = "已暂停"
                    }
                    self.playing = false
                case .waitingToPlayAtSpecifiedRate:
                    self.playingSince = nil
                    self.status = "正在缓冲"
                    self.buffering = self.wantsPlayback
                    self.ended = false
                    self.playing = self.wantsPlayback
                    self.armTimeout(for: item)
                @unknown default: break
                }
            }
        }
        player.replaceCurrentItem(with: item)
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
        if let playingSince, Date().timeIntervalSince(playingSince) >= 30 {
            renewals = 0
            refreshedAfterDenial = false
            lastFailure = nil
        }
    }

    func seek(to seconds: Double) {
        guard mode == .native, seconds.isFinite, timeline.canSeek else { return }
        performSeek(to: min(timeline.end, max(timeline.start, seconds)))
    }

    private func performSeek(to target: Double, restoring: Bool = false) {
        guard let item = player.currentItem else { return }
        seekSequence += 1
        let request = seekSequence
        resumeTime = target
        pendingSeek = target
        updateTimeline()
        let tolerance = CMTime(seconds: 1.0, preferredTimescale: 600)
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
            }
        }
    }

    func skip(_ offset: Int) {
        let current = player.currentTime().seconds
        seek(to: (pendingSeek ?? (current.isFinite ? current : timeline.elapsed)) + Double(offset))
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
        reloadSource()
    }

    private func reloadSource() {
        reset()
        installMediaScripts(allowAudio: false)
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
        guard active, mode != .webPlayer, player.currentItem === item, let source else { return }
        let now = item.currentTime().seconds
        resumeTime = pendingSeek ?? (now.isFinite && now > 0 ? now : resumeTime)
        let cause = error ?? (item.error as NSError?)
        let log = item.errorLog()?.events.last
        let upstream = relay?.recentFailure
        let httpStatus = upstream?.httpStatus ?? log?.errorStatusCode
        lastFailure = upstream?.reason ?? cause.map { "\($0.domain) \($0.code)" }
            ?? log.map { "\($0.errorDomain) \($0.errorStatusCode)" } ?? detail ?? lastFailure
        if httpStatus == 401 || httpStatus == 403 {
            needsSiteConfirmation = true
            if upstream == nil, let httpStatus { lastFailure = "媒体请求返回 HTTP \(httpStatus)" }
            if refreshedAfterDenial {
                showError("站点刷新后仍拒绝媒体请求。可前往影片页确认访问权限，或切换网页播放器。")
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
            showError("刷新片源后仍无法继续播放，可切换网页播放器或稍后重试。")
        }
    }

    private var isExternalOutputActive: Bool {
        player.isExternalPlaybackActive ||
            AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    private func ensureLANRelayForExternalPlayback() {
        guard active, mode != .webPlayer, let source, isExternalOutputActive else { return }
        let current = player.currentTime().seconds
        if current.isFinite && current > 0 { resumeTime = current }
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
        let next = MediaSessionRelay(source: source)
        relay = next
        usingLANRelay = false
        cookiesDidChange(in: webView.configuration.websiteDataStore.httpCookieStore)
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
                    self.showError("无法建立媒体会话，可切换网页播放器或重新载入。")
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
        } else if mode == .webPlayer {
            showError("网页播放器加载失败：\(description)")
        }
    }

    private func detachItemObservers() {
        timeout?.cancel()
        seekSequence += 1
        pendingSeek = nil
        playingSince = nil
        itemObservation = nil
        playbackObservation = nil
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
    }

    private func removeItem() {
        detachItemObservers()
        playing = false
        buffering = false
        ended = false
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func reset() {
        generation += 1
        cookieSync?.cancel()
        subtitleTask?.cancel()
        subtitleTask = nil
        subtitleCues = []
        activeSubtitleText = nil
        qualityOptions = []
        rawVariants = []
        selectedQuality = nil
        resolving?.cancel()
        resolving = nil
        fastStartUpgradeTask?.cancel()
        fastStartUpgradeTask = nil
        fastStartUpgradePending = false
        webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        removeItem()
        relay?.stop()
        relay = nil
        usingLANRelay = false
        source = nil
        frames.removeAll()
    }

    private func showError(_ message: String) {
        let position = hasPlayed ? "上次进度 \(PlayerPreferences.clock(resumeTime))。" : ""
        let detail = lastFailure.map { "（\($0)）" } ?? ""
        reset()
        mode = .error(position + message + detail)
    }

    func stop() {
        active = false
        webView.configuration.websiteDataStore.httpCookieStore.remove(self)
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        externalPlaybackObservation = nil
        externalPlaybackActive = false
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        reset()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "filmFrame", contentWorld: .defaultClient)
        if ownsWebView {
            webView.stopLoading()
        }
    }
}
