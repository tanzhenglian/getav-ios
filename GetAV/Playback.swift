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
    @Published private(set) var hasPlayed = false
    @Published private(set) var needsSiteConfirmation = false
    @Published private(set) var externalPlaybackActive = false
    @Published private(set) var subtitleTracks: [SubtitleTrack] = []
    @Published private(set) var selectedSubtitleTrack: SubtitleTrack? = nil
    @Published private(set) var activeSubtitleText: String? = nil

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
    private var playingSince: Date?
    private var lastFailure: String?

    private var active = false
    private var generation = 0
    private var frames = [String: WKFrameInfo]()
    private var resolving: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var relay: MediaSessionRelay?
    private var source: FilmSource?
    private var itemObservation: NSKeyValueObservation?
    private var playbackObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var routeObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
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
        Task { _ = try? await evaluate("window.missavFilm?.setAllowAudio?.(false); window.__getavAllowAudio = false;") }
        reloadFilm()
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
                    if let value, let (source, tracks) = await self.makeSource(value),
                       !Task.isCancelled, self.generation == current {
                        PerfLog.logger.info("Playback resolved reused=\(reused) ms=\(PerfLog.elapsedMs(since: started)) attempt=\(attempt) subs=\(tracks.count)")
                        self.timeout?.cancel()
                        self.source = source
                        self.subtitleTracks = tracks
                        if self.excerptLength == nil, let firstTrack = tracks.first {
                            self.selectSubtitleTrack(firstTrack)
                        }
                        self.webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
                        self.frames.removeAll()
                        if self.renewals > 0 || self.isExternalOutputActive {
                            self.connectRelay(source, preferLAN: self.isExternalOutputActive)
                            return
                        }
                        let cookies = source.cookies.filter { cookie in
                            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                            let host = source.url.host?.lowercased() ?? ""
                            let urlPath = source.url.path.isEmpty ? "/" : source.url.path
                            let prefix = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
                            return (host == domain || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))) &&
                                (urlPath == cookie.path || urlPath.hasPrefix(prefix)) && (!cookie.isSecure || source.url.scheme == "https")
                        }
                        var options: [String: Any] = [
                            AVURLAssetHTTPCookiesKey: cookies, AVURLAssetHTTPUserAgentKey: source.userAgent
                        ]
                        if source.playlists.contains(source.url) { options[AVURLAssetOverrideMIMETypeKey] = "application/vnd.apple.mpegurl" }
                        self.install(AVURLAsset(url: source.url, options: options), resumeAt: self.resumeTime)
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

    private func makeSource(_ value: [String: Any]) async -> (FilmSource, [SubtitleTrack])? {
        guard let address = value["url"] as? String, let url = URL(string: address),
              let document = value["page"] as? String, let page = URL(string: document),
              let userAgent = value["userAgent"] as? String, !userAgent.isEmpty else { return nil }
        let origins = Set((value["origins"] as? [String] ?? []).compactMap(URL.init(string:)).map(FilmSource.origin))
            .union([FilmSource.origin(url), FilmSource.origin(page)])
        let cookies = FilmSource.sessionCookies(await webView.configuration.websiteDataStore.httpCookieStore.allCookies(), for: origins)
        let playlists = Set((value["playlists"] as? [String] ?? []).compactMap(URL.init(string:)))
        let result = FilmSource(url: url, page: page, userAgent: userAgent,
                                referrerPolicy: value["policy"] as? String ?? "strict-origin-when-cross-origin",
                                cors: value["cors"] as? Bool ?? false, origins: origins, cookies: cookies, playlists: playlists)
        guard result.permits(url) else { return nil }
        let rawSubs = value["subtitles"] as? [[String: Any]] ?? []
        let tracks: [SubtitleTrack] = rawSubs.compactMap { item in
            guard let rawURL = item["url"] as? String, let subURL = URL(string: rawURL) else { return nil }
            let label = (item["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "字幕"
            let lang = (item["lang"] as? String) ?? "zh"
            return SubtitleTrack(url: subURL, label: label, lang: lang)
        }
        return (result, tracks)
    }

    private func install(_ asset: AVURLAsset, resumeAt seconds: Double, seamless: Bool = false) {
        if seamless {
            detachItemObservers()
        } else {
            removeItem()
            status = "正在缓冲"
        }
        let item = AVPlayerItem(asset: asset)
        item.startsOnFirstEligibleVariant = true
        if let excerptLength {
            item.forwardPlaybackEndTime = CMTime(seconds: excerptLength, preferredTimescale: 600)
            item.preferredForwardBufferDuration = 2
        }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                                                   object: item, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            Task { @MainActor in self?.recover(item, error: error) }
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
                    self.playing = true
                    self.hasPlayed = true
                case .paused:
                    if self.usingSystemControls, item.status == .readyToPlay, self.playing {
                        self.wantsPlayback = false
                    }
                    self.playingSince = nil
                    self.status = "已暂停"
                    self.playing = false
                case .waitingToPlayAtSpecifiedRate:
                    self.playingSince = nil
                    self.status = "正在缓冲"
                    self.playing = self.wantsPlayback
                    self.armTimeout(for: item)
                @unknown default: break
                }
            }
        }
        player.replaceCurrentItem(with: item)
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
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero,
                    toleranceAfter: .zero) { [weak self] finished in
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
        if player.timeControlStatus != .paused {
            wantsPlayback = false
            player.pause()
        } else {
            wantsPlayback = true
            if timeline.duration > 0 && timeline.elapsed >= timeline.duration - 0.3 { seek(to: 0) }
            player.play()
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
        let position = item.currentTime().seconds
        let start = position.isFinite ? position : 0
        let buffered = bufferedEnd(for: item, at: start)
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled, self.player.currentItem === item,
                  item.status == .unknown || (self.wantsPlayback && self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate) else { return }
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

    private func connectRelay(_ source: FilmSource, preferLAN: Bool = false, seamless: Bool = false) {
        if !seamless {
            removeItem()
            mode = .loading
            status = preferLAN ? "正在通过局域网代理准备投屏" : "正在使用站点会话连接片源"
        }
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
                guard let self, self.active, self.generation == current else { return }
                if !seamless {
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
    }

    private func removeItem() {
        detachItemObservers()
        playing = false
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
        resolving?.cancel()
        resolving = nil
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
