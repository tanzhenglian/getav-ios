import Combine
import Foundation
import Network
import WebKit

struct Film: Identifiable, Hashable, Codable, Sendable {
    let url: URL
    var title: String
    var badges: [String]
    var cover: URL?
    var preview: URL?
    var duration: String?
    let group: String

    var id: URL { url }
    var code: String { url.lastPathComponent.uppercased() }
    var libraryKey: String { url.lastPathComponent.lowercased() }

    init(url: URL, title: String, badges: [String] = [], cover: URL? = nil,
         preview: URL? = nil, duration: String? = nil, group: String = "大家正在看") {
        self.url = url
        self.title = title
        self.badges = badges
        self.cover = cover
        self.preview = preview
        self.duration = duration
        self.group = group
    }

    /// 合并同一影片后续补齐的封面、标题、时长与标签；replaceCover 为 true 时允许用本轮实时有效封面替换缓存兜底封面。
    mutating func merge(from newer: Film, replaceCover: Bool = false) -> Bool {
        var changed = false
        if let newCover = newer.cover, (cover == nil || (replaceCover && cover != newCover)) {
            cover = newCover
            changed = true
        }
        if preview == nil, let newPreview = newer.preview {
            preview = newPreview
            changed = true
        }
        let isTruncated = title.hasSuffix("…") || title.hasSuffix("...")
        let newerIsTruncated = newer.title.hasSuffix("…") || newer.title.hasSuffix("...")
        let shouldUpgradeTitle = !newer.title.isEmpty && newer.title != newer.code && (
            title.isEmpty || title == code ||
            (isTruncated && !newerIsTruncated && newer.title.count > title.count)
        )
        if shouldUpgradeTitle {
            title = newer.title
            changed = true
        }
        if badges.isEmpty, !newer.badges.isEmpty {
            badges = newer.badges
            changed = true
        }
        if duration == nil, let newDuration = newer.duration {
            duration = newDuration
            changed = true
        }
        return changed
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        url = try values.decode(URL.self, forKey: .url)
        cover = try values.decodeIfPresent(URL.self, forKey: .cover)
        preview = try values.decodeIfPresent(URL.self, forKey: .preview)
        group = try values.decodeIfPresent(String.self, forKey: .group) ?? "大家正在看"
        title = try values.decode(String.self, forKey: .title)
        badges = try values.decodeIfPresent([String].self, forKey: .badges) ?? []
        duration = try values.decodeIfPresent(String.self, forKey: .duration)
    }
}

struct CatalogLink: Codable, Hashable, Identifiable, Sendable {
    var name: String
    let url: URL
    var portrait: URL? = nil
    var id: URL { url }
    var directoryKey: String { url.pathComponents.suffix(2).joined(separator: "/") }

    /// 合并同一演员/标签后续补齐的头像与名称。
    mutating func merge(from newer: CatalogLink) -> Bool {
        var changed = false
        if portrait == nil, let newPortrait = newer.portrait {
            portrait = newPortrait
            changed = true
        }
        if name.isEmpty, !newer.name.isEmpty {
            name = newer.name
            changed = true
        }
        return changed
    }
}

/// 站点导航分类组（动态解析自站点首页导航 DOM，包含直达入口与折叠子菜单）。
struct NavigationGroup: Codable, Hashable, Identifiable, Sendable {
    let name: String
    let url: URL?
    let children: [CatalogLink]

    var id: String { name }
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

struct FilmMetadata: Decodable, Sendable {
    let title: String?
    let cover: URL?
    let actors: [CatalogLink]
    let tags: [CatalogLink]
    let hasRelatedSection: Bool
    let media: FilmSSRMedia?
}

enum CatalogPage: String, Hashable, Sendable {
    case home, listing, detail, actors, tags
}

enum BrowseChannel: String, Hashable {
    case recent = "latest?sort=uploadDate&page=1"
    case hot = "hot"
    case censored = "censored"
    case uncensored = "uncensored"
    case uncensoredLeak = "censored?source=uc&sort=latest&page=1"
    case subtitle = "subtitle?type=refined&page=1"
    case fourK = "4k"
    case actors = "stars"
    case tags = "genres"
    case studios = "studios"
    case series = "series"
    case codes = "codes"
    case directors = "directors"

    var pathSlug: String {
        String(rawValue.split(separator: "?", maxSplits: 1).first ?? "")
    }

    var title: String {
        switch self {
        case .recent: "最近更新"
        case .hot: "热门影片"
        case .censored: "有码"
        case .uncensored: "无码"
        case .uncensoredLeak: "AI 去码"
        case .subtitle: "精校字幕"
        case .fourK: "4K 超清"
        case .actors: "演员"
        case .tags: "题材分类"
        case .studios: "片商"
        case .series: "系列"
        case .codes: "番号前缀"
        case .directors: "导演"
        }
    }
}

private struct Recommendations: Decodable, Sendable {
    let found: Bool
    let more: Bool
    let busy: Bool
    let empty: Bool
}

@MainActor
private final class CatalogNetwork {
    struct Route: Equatable {
        let online: Bool
        let interfaces: [Int]
    }

    static let shared = CatalogNetwork()
    let updates = CurrentValueSubject<Route?, Never>(nil)
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let route = Route(online: path.status == .satisfied,
                              interfaces: path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map(\.index).sorted())
            Task { @MainActor [weak self] in self?.updates.send(route) }
        }
        monitor.start(queue: DispatchQueue(label: "GetAV.catalog.network"))
    }
}

struct ListingControls: Decodable, Sendable {
    let sorts: [CatalogLink]
    let selectedSort: String?
    let currentPage: Int
    let lastPage: Int?
    let pageURL: URL?
}

struct GateRect: Decodable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private struct Listing: Decodable, Sendable {
    let films: [Film]
    let controls: ListingControls?
    let detail: FilmMetadata?
    let home: Recommendations?
    let directory: [CatalogLink]?
    let feeds: [CatalogLink]?
    let navigationGroups: [NavigationGroup]?
    let empty: Bool?
    let emptyResults: Bool?
    let gate: Bool?
    let ipBanned: Bool?
    let gateRect: GateRect?
    let next: URL?
    let searchAction: URL?
    let searchField: String?
}

private struct DecodedListing: Sendable {
    let listing: Listing
    let films: [Film]
    let directory: [CatalogLink]
    let feeds: [CatalogLink]
    let navigationGroups: [NavigationGroup]
}

@MainActor
final class Catalog: WebSession, ObservableObject, WKScriptMessageHandler {
    enum State: Equatable { case loading, ready, website, error(String) }
    enum Continuation: Equatable { case idle, loading, verify, failed(String) }
    enum Cursor: Hashable { case link(URL), recommendations }

    @Published private(set) var state: State = .loading
    @Published private(set) var films: [Film] = []
    @Published private(set) var previewFilms: [Film] = []
    /// 用户正在滚动浏览首页时，新到达的实时推荐先暂存于此，避免正在看的卡片突然被替换。
    @Published private(set) var pendingHomeFilms: [Film]? = nil
    /// 暂存批次中相较当前已展示列表真正新增的影片数量。
    @Published private(set) var pendingHomeNewCount = 0
    @Published private(set) var metadata: FilmMetadata?
    @Published private(set) var finishedReadingRelated = false
    /// 详情页首次单请求 SSR 是否已出结果（成功带出 media、命中限流、或确认需回退 WebView）。
    @Published private(set) var detailFastFetchResolved = false
    @Published private(set) var isRateLimited = false
    @Published private(set) var directory: [CatalogLink] = []
    @Published private(set) var navigationGroups: [NavigationGroup] = []
    @Published private(set) var controls: ListingControls?
    @Published private(set) var hasActiveWebView = false
    /// 递增此计数用于通知外层弹出/重新弹出居中安全验证浮层（即使 state 已处于 .website）。
    @Published private(set) var verificationSheetNonce: UInt64 = 0
    /// Cloudflare 验证框在网页中的真实坐标与尺寸，用于在不改动 DOM 的前提下裁切出极简居中验证框。
    @Published private(set) var gateRect: GateRect?
    /// 由 CatalogSurface 同步：当前是否正在展示验证浮层，用于隐藏首页顶部重复提醒。
    @Published var isVerificationPresented = false
    /// 由 HomeView 同步：用户已离开顶部开始浏览时延后替换推荐列表。
    var deferHomeReplacement = false
    private var forceImmediateHomeApply = false

    /// 首页在加载中、网络失败或安全验证弹窗期间继续展示上次缓存的首屏；站点明确返回成功时以站点结果为准。
    var displayFilms: [Film] {
        guard films.isEmpty else { return films }
        switch state {
        case .loading, .error, .website: return previewFilms
        case .ready: return films
        }
    }

    @Published private(set) var currentListingURL: URL
    private var listStartURL: URL?
    private var fallbackSearchURL: URL?
    private var pageNumbers: [URL: Int] = [:]
    private var firstDisplayedPage = 1
    private var feeds: [CatalogLink] = []
    @Published private(set) var cursor: Cursor?
    @Published private(set) var continuation: Continuation = .idle
    private var pendingPage: Cursor?
    private var completedPages: Set<URL> = []
    private var filmKeys: Set<String> = []
    private var filmIndexByKey: [String: Int] = [:]
    private var latestHomeFilms: [Film] = []
    private var latestHomeKeys: Set<String> = []
    private var latestHomeIndexByKey: [String: Int] = [:]
    private var cachedHomeMetadataByKey: [String: Film] = [:]
    private var fallbackCoverKeys: Set<String> = []
    private var metadataCacheEpoch: UInt64 = 0
    private var deferredBaselineKeys: Set<String> = []
    private var deferredVisibleCount = 0
    private var deferredBannerSuppressed = false
    private var stagingShortHomeFirstBatch = false
    private var directoryKeys: Set<String> = []
    private var directoryIndexByKey: [String: Int] = [:]
    private var action: URL?
    private var field: String?
    private let page: CatalogPage
    private let preferDirectWebView: Bool
    private var reading: Task<Void, Never>?
    private var fastFetchTask: Task<Void, Never>?
    private var enrichRelatedTask: Task<Void, Never>?
    private var attemptedEnrichKeys: Set<String> = []
    private var pendingLoadTask: Task<Void, Never>?
    private var pageGeneration: UInt64 = 0
    private var readGeneration: UInt64 = 0
    private var networkChanges: AnyCancellable?
    @Published private var retryTask: Task<Void, Never>?
    private var retryCount = 0
    private var needsRecovery = false
    private var awaitingHomeBatch = true
    private var clickedMore = false
    private var active = false
    private var activeOwners: Set<String> = []
    private var handlersInstalled = false
    private var borrowedByPlayer = false
    private var rulesBypassedForGate = false
    private var savedSnapshotCount = 0
    private var savedSnapshotNavigationGroups: [NavigationGroup] = []
    private var lastRecommendationDOMKeys: [String] = []
    private var consecutiveDuplicatePages = 0
    private var maxSeenIndex = 0
    private var preloadThreshold = 12
    private static let homeInitialTargetCount = 24
    private static let maxConsecutiveDuplicatePages = 3
    private var loadStartedAt: ContinuousClock.Instant?
    private let prefetchScope = UUID().uuidString

    private static let extractorSource: String? = Bundle.main.url(forResource: "Catalog", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private static let playlistObserverSource: String? = Bundle.main.url(forResource: "PlaylistObserver", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    private static let filmMediaSource: String? = Bundle.main.url(forResource: "FilmMedia", withExtension: "js")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }

    private var rulesProfile: CatalogContentRules.Profile {
        page == .detail ? .detail : .catalog
    }

    init(url: URL = Site.home, page: CatalogPage = .listing, fallbackSearchURL: URL? = nil, preferDirectWebView: Bool = false) {
        self.page = page
        self.fallbackSearchURL = fallbackSearchURL
        self.preferDirectWebView = preferDirectWebView
        self.currentListingURL = url
        super.init(entry: url, autoplay: page == .detail, lazy: page != .home)
    }

    override func configureWebView(_ webView: WKWebView) {
        webView.frame.size = CGSize(width: 390, height: 780)
        webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)

        let controller = webView.configuration.userContentController
        if let source = Self.extractorSource {
            let register = "window.__missavExtract = (\(source));"
            controller.addUserScript(WKUserScript(
                source: register, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient
            ))
        }
        let domReady = "window.webkit?.messageHandlers?.pageReady?.postMessage(location.href);"
        controller.addUserScript(WKUserScript(
            source: domReady, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient
        ))
        if page == .detail {
            if let observerJS = Self.playlistObserverSource {
                controller.addUserScript(WKUserScript(
                    source: observerJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
                ))
            }
            if let mediaJS = Self.filmMediaSource {
                controller.addUserScript(WKUserScript(
                    source: mediaJS, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient
                ))
            }
        }
        if !rulesBypassedForGate, let cachedRules = CatalogContentRules.shared.cachedRuleList(for: rulesProfile) {
            controller.add(cachedRules)
        }
        if active {
            installMessageHandlers(on: controller)
        }
        hasActiveWebView = true
    }

    private func installMessageHandlers(on controller: WKUserContentController) {
        guard !handlersInstalled else { return }
        handlersInstalled = true
        let proxy = WeakScriptMessageHandler(self)
        controller.add(proxy, contentWorld: .defaultClient, name: "pageReady")
        if page == .detail {
            controller.add(proxy, contentWorld: .defaultClient, name: "filmRecommendations")
        }
    }

    private func removeMessageHandlers(from controller: WKUserContentController) {
        guard handlersInstalled else { return }
        handlersInstalled = false
        controller.removeScriptMessageHandler(forName: "pageReady", contentWorld: .defaultClient)
        if page == .detail {
            controller.removeScriptMessageHandler(forName: "filmRecommendations", contentWorld: .defaultClient)
        }
    }

    var isRecommendationFeed: Bool { page == .home }
    var isRetrying: Bool { retryTask != nil }
    var needsSiteVerification: Bool { state == .website || continuation == .verify }

    var reusableDetailWebView: WKWebView? {
        guard page == .detail,
              hasWebView,
              let current = webView.url,
              Site.allows(current),
              current.lastPathComponent.lowercased() == entry.lastPathComponent.lowercased(),
              hasCommittedDocument else { return nil }
        return webView
    }

    func bootstrapHome() {
        guard page == .home else { return }
        let started = ContinuousClock.now
        activate()
        Task(priority: .userInitiated) { [weak self] in
            guard let snapshot = await HomeSnapshot.load(), let self else { return }
            self.restoreHome(snapshot)
            PerfLog.logger.info("Home snapshot restored ms=\(PerfLog.elapsedMs(since: started)) count=\(snapshot.films.count)")
        }
    }

    func restoreHome(_ snapshot: HomeSnapshot) {
        guard page == .home else { return }
        let activeDomain = Site.activeHost
        if navigationGroups.isEmpty, let cachedGroups = snapshot.navigationGroups {
            let validGroups = Self.sanitizeNavigationGroups(cachedGroups, matchingHost: activeDomain)
            if !validGroups.isEmpty {
                navigationGroups = validGroups
            }
        }
        guard films.isEmpty, previewFilms.isEmpty else { return }
        let allowed = snapshot.films.filter { Site.allows($0.url) && Site.matchesHost($0.url, domain: activeDomain) }
        guard !allowed.isEmpty else { return }
        previewFilms = allowed
        captureCachedHomeMetadata(rebuild: false)
        HomeCovers.shared.prefetch(films: allowed, limit: HomeSnapshot.count, heroFirst: true, scope: "\(prefetchScope).snapshot")
    }

    func link(to channel: BrowseChannel) -> CatalogLink {
        let targetSlug = channel.rawValue
        let siteURL: URL?
        if !targetSlug.contains("?") {
            siteURL = feeds.first {
                $0.url.lastPathComponent == channel.pathSlug && Site.matchesHost($0.url, domain: Site.activeHost)
            }?.url
        } else {
            siteURL = nil
        }
        let baseString = Site.home.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fallback = URL(string: "\(baseString)/\(targetSlug)") ?? Site.home
        return CatalogLink(name: channel.title, url: siteURL ?? fallback)
    }

    private var defaultOwner: String {
        page == .home ? "home" : "default"
    }

    func searchURL(for query: String) -> URL {
        if let action, Site.matchesHost(action, domain: Site.activeHost),
           let field, var parts = URLComponents(url: action, resolvingAgainstBaseURL: false) {
            var items = (parts.queryItems ?? []).filter { $0.name != field }
            items.append(URLQueryItem(name: field, value: query))
            parts.queryItems = items
            if let url = parts.url { return url }
        }
        var parts = URLComponents(url: Site.home.appending(component: "search"), resolvingAgainstBaseURL: false)
        parts?.queryItems = [URLQueryItem(name: "q", value: query)]
        return parts?.url ?? Site.home
    }

    func preloadMoreIfNeeded(currentIndex: Int, totalCount: Int, threshold: Int = 12) {
        guard totalCount > 0 else { return }
        if currentIndex > maxSeenIndex { maxSeenIndex = currentIndex }
        preloadThreshold = threshold
        if page == .home, pendingHomeFilms != nil, deferredVisibleCount > 0, currentIndex + 1 >= deferredVisibleCount {
            dismissPendingHomeBanner()
        }
        let remaining = totalCount - 1 - currentIndex
        guard remaining <= threshold else { return }
        guard state == .ready, pendingPage == nil, cursor != nil, continuation == .idle else { return }
        activate()
        loadMore()
    }

    func loadMore(retrying: Bool = false) {
        guard active, !borrowedByPlayer, state == .ready, pendingPage == nil, let cursor,
              continuation == .idle || retrying else { return }
        if retrying {
            if needsRecovery {
                retryCount = 0
                retryInterruptedLoad()
                return
            }
            clickedMore = false
        }
        cancelReading()
        pendingPage = cursor
        continuation = .loading
        switch cursor {
        case .link(let url):
            loadLinkPage(url, cachePolicy: .useProtocolCachePolicy)
        case .recommendations:
            readPage()
        }
    }

    override func open() {
        resetRecovery()
        openFirstPage(cachePolicy: .useProtocolCachePolicy)
    }

    func visiblePage(for ids: [URL]) -> Int {
        ids.compactMap { pageNumbers[$0] }.min() ?? firstDisplayedPage
    }

    func sort(by option: CatalogLink) {
        guard controls?.sorts.contains(option) == true else { return }
        replaceListing(with: option.url)
    }

    func jump(to number: Int) {
        guard number > 0, let controls, number <= (controls.lastPage ?? Int.max),
              let base = controls.pageURL, var parts = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return }
        var query = (parts.queryItems ?? []).filter { $0.name != "page" }
        query.append(URLQueryItem(name: "page", value: String(number)))
        parts.queryItems = query
        parts.fragment = nil
        if let url = parts.url { replaceListing(with: url) }
    }

    func applyListingURL(_ url: URL) {
        guard page == .listing, Site.allows(url) else { return }
        let normalized = Site.rewritingToActiveHost(url)
        guard normalized != currentListingURL else { return }
        fallbackSearchURL = nil
        listStartURL = normalized
        currentListingURL = normalized
        if active {
            open()
        }
    }

    private func replaceListing(with url: URL) {
        guard active, state == .ready, Site.allows(url) else { return }
        fallbackSearchURL = nil
        listStartURL = url
        currentListingURL = url
        open()
    }

    private func dismissPendingHomeBanner() {
        pendingHomeFilms = nil
        pendingHomeNewCount = 0
        deferredBaselineKeys.removeAll()
        deferredVisibleCount = 0
        deferredBannerSuppressed = true
    }

    private func resetHomeTracking() {
        pendingHomeFilms = nil
        pendingHomeNewCount = 0
        deferredBaselineKeys.removeAll()
        deferredVisibleCount = 0
        deferredBannerSuppressed = false
        stagingShortHomeFirstBatch = false
        fallbackCoverKeys.removeAll()
        latestHomeFilms.removeAll()
        latestHomeKeys.removeAll()
        latestHomeIndexByKey.removeAll()
    }

    private func persistHomeSnapshotIfReady(_ candidates: [Film], hasMore: Bool, forceUpdate: Bool = false) {
        guard !candidates.isEmpty else { return }
        guard candidates.count >= HomeSnapshot.count || !hasMore else { return }
        let navChanged = !navigationGroups.isEmpty && navigationGroups != savedSnapshotNavigationGroups
        guard savedSnapshotCount == 0 || savedSnapshotCount < HomeSnapshot.count || navChanged || forceUpdate else { return }
        HomeSnapshot.save(candidates, navigationGroups: navigationGroups)
        savedSnapshotCount = min(candidates.count, HomeSnapshot.count)
        savedSnapshotNavigationGroups = navigationGroups
    }

    private func beginHomeRecommendationBatch() {
        cursor = .recommendations
        pendingPage = .recommendations
        continuation = .loading
        clickedMore = false
        readPage()
    }

    private func commitHomeFirstBatch(_ new: [Film], visible: [Film], liveCoverKeys: Set<String>) {
        let indexMap = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.libraryKey, $0) })
        let deferring = page == .home && !visible.isEmpty && deferHomeReplacement && !forceImmediateHomeApply
        if deferring {
            let visibleKeys = visible.map(\.libraryKey)
            let visibleKeySet = Set(visibleKeys)
            let incomingKeys = new.map(\.libraryKey)
            let prefixMatches = incomingKeys.count >= visibleKeys.count &&
                Array(incomingKeys.prefix(visibleKeys.count)) == visibleKeys
            let unseenCount = new.reduce(into: 0) { count, film in
                if !visibleKeySet.contains(film.libraryKey) { count += 1 }
            }
            if prefixMatches {
                films = new
                filmIndexByKey = indexMap
                filmKeys = Set(indexMap.keys)
                previewFilms = []
                dismissPendingHomeBanner()
                forceImmediateHomeApply = false
                HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).snapshot")
            } else if unseenCount == 0 {
                var kept = visible
                let newByKey = Dictionary(uniqueKeysWithValues: new.map { ($0.libraryKey, $0) })
                for index in kept.indices {
                    let key = kept[index].libraryKey
                    if let fresh = newByKey[key] {
                        _ = kept[index].merge(from: fresh, replaceCover: liveCoverKeys.contains(key))
                    }
                }
                films = kept
                filmIndexByKey = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1.libraryKey, $0) })
                filmKeys = Set(filmIndexByKey.keys)
                previewFilms = []
                deferredBaselineKeys = visibleKeySet
                deferredVisibleCount = visible.count
                deferredBannerSuppressed = false
                pendingHomeFilms = nil
                pendingHomeNewCount = 0
                forceImmediateHomeApply = false
                HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).snapshot")
            } else {
                var combined = visible
                var combinedIndex = Dictionary(uniqueKeysWithValues: combined.enumerated().map { ($1.libraryKey, $0) })
                var combinedKeys = Set(combinedIndex.keys)
                for candidate in new {
                    let key = candidate.libraryKey
                    if let existingIndex = combinedIndex[key], existingIndex < combined.count {
                        _ = combined[existingIndex].merge(from: candidate, replaceCover: liveCoverKeys.contains(key))
                    } else if combinedKeys.insert(key).inserted {
                        combinedIndex[key] = combined.count
                        combined.append(candidate)
                    }
                }
                films = combined
                filmIndexByKey = combinedIndex
                filmKeys = combinedKeys
                previewFilms = []
                deferredBaselineKeys = visibleKeySet
                deferredVisibleCount = visible.count
                deferredBannerSuppressed = false
                pendingHomeFilms = latestHomeFilms
                pendingHomeNewCount = unseenCount
                HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).snapshot")
            }
        } else {
            films = new
            filmIndexByKey = indexMap
            filmKeys = Set(indexMap.keys)
            previewFilms = []
            dismissPendingHomeBanner()
            forceImmediateHomeApply = false
            HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).snapshot")
        }
    }

    @discardableResult
    private func syncCacheEpochIfNeeded() -> Bool {
        let currentEpoch = HomeCovers.shared.cacheEpoch
        guard metadataCacheEpoch != currentEpoch else { return false }
        metadataCacheEpoch = currentEpoch
        cachedHomeMetadataByKey.removeAll()
        previewFilms.removeAll()
        return true
    }

    nonisolated private static func preferNewerMetadata(existing: Film, newer: Film) -> Film {
        var merged = newer
        _ = merged.merge(from: existing)
        return merged
    }

    private func captureCachedHomeMetadata(rebuild: Bool) {
        guard page == .home else { return }
        if syncCacheEpochIfNeeded() { return }
        var target: [String: Film] = rebuild ? [:] : cachedHomeMetadataByKey
        for film in previewFilms + films + latestHomeFilms {
            let key = film.libraryKey
            if let existing = target[key] {
                target[key] = rebuild ? Self.preferNewerMetadata(existing: existing, newer: film)
                                      : Self.preferNewerMetadata(existing: film, newer: existing)
            } else {
                target[key] = film
            }
        }
        cachedHomeMetadataByKey = target
    }

    private func enrichFromCachedHomeMetadata(_ incoming: [Film]) -> (films: [Film], liveCoverKeys: Set<String>) {
        let liveCoverKeys = Set(incoming.compactMap { $0.cover != nil ? $0.libraryKey : nil })
        guard page == .home else { return (incoming, liveCoverKeys) }
        syncCacheEpochIfNeeded()
        guard !cachedHomeMetadataByKey.isEmpty else { return (incoming, liveCoverKeys) }
        let enriched = incoming.map { film in
            guard let cached = cachedHomeMetadataByKey[film.libraryKey] else { return film }
            var copy = film
            let hadLiveCover = copy.cover != nil
            _ = copy.merge(from: cached)
            if !hadLiveCover && copy.cover != nil {
                fallbackCoverKeys.insert(copy.libraryKey)
            }
            return copy
        }
        return (enriched, liveCoverKeys)
    }

    func applyPendingHomeUpdates() {
        let latest = !latestHomeFilms.isEmpty ? latestHomeFilms : (pendingHomeFilms ?? [])
        guard !latest.isEmpty else { return }
        films = latest
        filmIndexByKey = Dictionary(uniqueKeysWithValues: latest.enumerated().map { ($1.libraryKey, $0) })
        filmKeys = Set(filmIndexByKey.keys)
        previewFilms = []
        stagingShortHomeFirstBatch = false
        dismissPendingHomeBanner()
        maxSeenIndex = 0
        forceImmediateHomeApply = false
        HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).snapshot")
        persistHomeSnapshotIfReady(latest, hasMore: cursor == .recommendations)
        if cursor == .recommendations && films.count < Self.homeInitialTargetCount { loadMore() }
    }

    func switchHomeDomain(to url: URL) {
        guard page == .home, entry != url else { return }
        entry = url
        listStartURL = nil
        feeds.removeAll()
        navigationGroups.removeAll()
        action = nil
        field = nil
        films.removeAll()
        filmIndexByKey.removeAll()
        previewFilms.removeAll()
        cachedHomeMetadataByKey.removeAll()
        if hasWebView {
            webView.stopLoading()
            SiteFetcher.shared.unregister(anchor: webView)
        }
        rulesBypassedForGate = false
        HomeSnapshot.clear()
        refresh()
    }

    func refresh() {
        forceImmediateHomeApply = true
        dismissPendingHomeBanner()
        resetRecovery()
        openFirstPage(cachePolicy: .reloadIgnoringLocalCacheData, preserveDetail: page == .detail && metadata != nil)
    }

    func refreshAndWait() async {
        refresh()
        let targetGeneration = pageGeneration
        while !Task.isCancelled && state == .loading && pageGeneration == targetGeneration {
            try? await Task.sleep(for: .milliseconds(120))
        }
    }

    private func openFirstPage(cachePolicy: URLRequest.CachePolicy, preserveDetail: Bool = false) {
        cancelReading()
        HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).front")
        HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).more")
        HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).enrich")
        if page != .home {
            HomeCovers.shared.cancelPrefetch(scope: "\(prefetchScope).snapshot")
        }
        if page == .home {
            captureCachedHomeMetadata(rebuild: true)
        }
        savedSnapshotCount = 0
        savedSnapshotNavigationGroups.removeAll()
        lastRecommendationDOMKeys.removeAll()
        consecutiveDuplicatePages = 0
        maxSeenIndex = 0
        pendingPage = nil
        cursor = nil
        completedPages.removeAll()
        controls = nil
        pageNumbers.removeAll()
        firstDisplayedPage = 1
        filmKeys.removeAll()
        resetHomeTracking()
        directoryKeys.removeAll()
        directoryIndexByKey.removeAll()
        if page != .home && !preserveDetail {
            films.removeAll()
            filmIndexByKey.removeAll()
            previewFilms.removeAll()
        }
        awaitingHomeBatch = true
        clickedMore = false
        if !preserveDetail {
            metadata = nil
            detailFastFetchResolved = false
            isRateLimited = false
        }
        finishedReadingRelated = false
        gateRect = nil
        directory.removeAll()
        continuation = .idle
        state = .loading
        loadStartedAt = .now

        let targetURL = listStartURL ?? entry
        if currentListingURL != targetURL {
            currentListingURL = targetURL
        }
        switch page {
        case .listing, .actors, .tags:
            loadLinkPage(targetURL, cachePolicy: cachePolicy)
        case .detail:
            startDetailFastFetch(url: targetURL, cachePolicy: cachePolicy)
        case .home:
            loadWithRules(URLRequest(url: targetURL, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    private func loadLinkPage(_ url: URL, cachePolicy: URLRequest.CachePolicy) {
        guard !preferDirectWebView, SiteFetcher.shared.isAvailable else {
            loadWithRules(URLRequest(url: url, cachePolicy: cachePolicy))
            return
        }
        let started = ContinuousClock.now
        let mode = page.rawValue
        let generation = pageGeneration
        fastFetchTask?.cancel()
        fastFetchTask = Task { [weak self] in
            defer {
                if let self, self.pageGeneration == generation {
                    self.fastFetchTask = nil
                }
            }
            let fetched = await SiteFetcher.shared.fetchAndExtract(url: url, mode: mode)
            guard let self, !Task.isCancelled, self.pageGeneration == generation else { return }
            if let fetched, let decoded = await Self.decode(fetched.raw),
               !Task.isCancelled, self.pageGeneration == generation {
                let listing = decoded.listing
                if listing.ipBanned == true {
                    self.failed("当前 IP 已被站点临时限制，请切换网络或代理节点后重试")
                    return
                }
                if listing.gate != true {
                    if self.page == .actors || self.page == .tags {
                        if !decoded.directory.isEmpty || listing.empty == true {
                            self.receive(listing, films: [], entries: decoded.directory, resolvedURL: fetched.finalURL)
                            self.state = .ready
                            PerfLog.logger.info("Catalog \(mode, privacy: .public) transport=fetch ms=\(PerfLog.elapsedMs(since: started)) count=\(decoded.directory.count)")
                            return
                        }
                    } else if self.page == .listing {
                        if !decoded.films.isEmpty || listing.empty == true {
                            let fallback = self.fallbackSearchURL
                            self.fallbackSearchURL = nil
                            if decoded.films.isEmpty, self.pendingPage == nil,
                               self.listStartURL == nil, let fallback, Site.allows(fallback) {
                                self.listStartURL = fallback
                                self.open()
                                return
                            }
                            self.receive(listing, films: decoded.films, entries: [], resolvedURL: fetched.finalURL)
                            self.state = .ready
                            PerfLog.logger.info("Catalog \(mode, privacy: .public) transport=fetch ms=\(PerfLog.elapsedMs(since: started)) count=\(decoded.films.count)")
                            return
                        }
                    }
                }
            }
            guard !Task.isCancelled, self.pageGeneration == generation else { return }
            PerfLog.logger.info("Catalog \(mode, privacy: .public) transport=fetch-fallback ms=\(PerfLog.elapsedMs(since: started))")
            self.loadWithRules(URLRequest(url: url, cachePolicy: cachePolicy))
        }
    }

    private func startDetailFastFetch(url: URL, cachePolicy: URLRequest.CachePolicy) {
        guard SiteFetcher.shared.isAvailable else {
            detailFastFetchResolved = true
            loadWithRules(URLRequest(url: url, cachePolicy: cachePolicy))
            return
        }
        let started = ContinuousClock.now
        let generation = pageGeneration
        fastFetchTask?.cancel()
        fastFetchTask = Task { [weak self] in
            defer {
                if let self, self.pageGeneration == generation {
                    self.fastFetchTask = nil
                }
            }
            let fetched = await SiteFetcher.shared.fetchAndExtract(url: url, mode: CatalogPage.detail.rawValue)
            guard let self, !Task.isCancelled, self.pageGeneration == generation else { return }
            if let fetched,
               let decoded = await Self.decode(fetched.raw),
               !Task.isCancelled, self.pageGeneration == generation {
                if decoded.listing.ipBanned == true {
                    self.isRateLimited = true
                    self.detailFastFetchResolved = true
                    self.failed("当前 IP 已被站点临时限制，请切换网络或代理节点后重试")
                    return
                }
                if fetched.finalURL.lastPathComponent.lowercased() == self.entry.lastPathComponent.lowercased(),
                   decoded.listing.gate != true, let detail = decoded.listing.detail {
                    self.metadata = FilmMetadata(
                        title: detail.title,
                        cover: detail.cover,
                        actors: detail.actors.filter { Site.allows($0.url) },
                        tags: detail.tags.filter { Site.allows($0.url) },
                        hasRelatedSection: detail.hasRelatedSection,
                        media: detail.media
                    )
                    let related = Self.mergeDuplicates(decoded.films)
                    if !related.isEmpty {
                        self.films = related
                        // 首播期间延迟 1.2s 再拉取相关推荐封面，让首屏视频 manifest 与首片独占 CDN 带宽
                        let deferMs = detail.media != nil ? 1200 : 0
                        self.enrichRelatedCoversIfNeeded(related, delayMs: deferMs)
                    }
                    self.state = .ready
                    self.resetRecovery()
                    self.detailFastFetchResolved = true
                    PerfLog.logger.info("Catalog detail transport=fetch ms=\(PerfLog.elapsedMs(since: started)) actors=\(detail.actors.count) tags=\(detail.tags.count) related=\(related.count) hasMedia=\(detail.media != nil)")
                    if !related.isEmpty || !detail.hasRelatedSection {
                        self.finishedReadingRelated = true
                        return
                    }
                    self.loadWithRules(URLRequest(url: url, cachePolicy: cachePolicy))
                    return
                }
            }
            guard !Task.isCancelled, self.pageGeneration == generation else { return }
            self.detailFastFetchResolved = true
            PerfLog.logger.info("Catalog detail transport=fetch-fallback ms=\(PerfLog.elapsedMs(since: started))")
            self.loadWithRules(URLRequest(url: url, cachePolicy: cachePolicy))
        }
    }

    private struct RelatedCardsResponse: Decodable, Sendable {
        struct Movie: Decodable, Sendable {
            let id: String
            let title: String?
            let img: String?
            let localImg: String?
            let durationFormatted: String?
            let durationSeconds: Double?
            let previewVideoUrl: String?
            let localM3u8PathUc: String?
            let localM3u8Path4k: String?
            let subtitleLanguages: [String]?
        }

        let success: Bool?
        let movies: [Movie]?
    }

    private static func resolveRelatedStaticURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.localizedCaseInsensitiveContains("placeholder.") else { return nil }
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            return URL(string: trimmed)
        }
        if trimmed.hasPrefix("/") {
            return URL(string: "https://static.worldstatic.com" + trimmed)
        }
        return nil
    }

    private static func formatRelatedDuration(formatted: String?, seconds: Double?) -> String? {
        if let formatted, !formatted.isEmpty {
            var clean = formatted.replacingOccurrences(of: #"\.\d+$"#, with: "", options: .regularExpression)
            if clean.hasPrefix("0"), clean.count >= 8, clean[clean.index(after: clean.startIndex)] != ":" {
                clean.removeFirst()
            }
            if !clean.isEmpty { return clean }
        }
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// GetAV 详情页的「相似推荐」在 SSR 中仅含番号链接，通过单次批量接口 `/api/recommendations/cards` 一次性补齐全部封面、标题、时长与角标。
    private func enrichRelatedCoversIfNeeded(_ related: [Film], delayMs: Int = 0) {
        guard page == .detail else { return }
        let targets = Array(related.filter { $0.cover == nil && !attemptedEnrichKeys.contains($0.libraryKey) }.prefix(24))
        guard !targets.isEmpty, enrichRelatedTask == nil else {
            if delayMs == 0 {
                HomeCovers.shared.prefetch(films: related, limit: 6, scope: prefetchScope)
            }
            return
        }
        let codes = targets.map(\.code)
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = Site.activeHost
        parts.path = "/api/recommendations/cards"
        parts.queryItems = [
            URLQueryItem(name: "ids", value: codes.joined(separator: ",")),
            URLQueryItem(name: "locale", value: "zh")
        ]
        guard let cardsURL = parts.url else { return }
        for target in targets {
            attemptedEnrichKeys.insert(target.libraryKey)
        }
        let generation = pageGeneration
        enrichRelatedTask = Task { [weak self] in
            defer {
                if let self, self.pageGeneration == generation {
                    self.enrichRelatedTask = nil
                }
            }
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self, !Task.isCancelled, self.pageGeneration == generation else { return }
            let outcome = await SiteFetcher.shared.fetchJSON(
                url: cardsURL,
                preferredWebView: self.hasWebView ? self.webView : nil,
                timeoutSeconds: 10
            )
            guard !Task.isCancelled, self.pageGeneration == generation else { return }
            guard case .data(let data) = outcome,
                  let response = try? JSONDecoder().decode(RelatedCardsResponse.self, from: data),
                  let movies = response.movies, !movies.isEmpty else { return }

            var cardByKey: [String: RelatedCardsResponse.Movie] = [:]
            for movie in movies {
                cardByKey[movie.id.lowercased()] = movie
            }

            var updated = self.films
            var enrichedBatch: [Film] = []
            var changed = false
            for idx in updated.indices {
                let key = updated[idx].libraryKey
                guard let movie = cardByKey[key] else { continue }
                let cover = Self.resolveRelatedStaticURL(movie.localImg) ?? Self.resolveRelatedStaticURL(movie.img)
                let preview = Self.resolveRelatedStaticURL(movie.previewVideoUrl)
                let duration = Self.formatRelatedDuration(formatted: movie.durationFormatted, seconds: movie.durationSeconds)
                var badges: [String] = []
                if movie.localM3u8Path4k != nil { badges.append("4K") }
                if movie.localM3u8PathUc != nil || (movie.previewVideoUrl?.localizedCaseInsensitiveContains("-uc_") == true) {
                    badges.append("无码")
                }
                if movie.subtitleLanguages?.contains(where: { $0.lowercased().hasPrefix("zh") }) == true {
                    badges.append("字幕")
                }
                let newer = Film(
                    url: updated[idx].url,
                    title: movie.title ?? updated[idx].title,
                    badges: badges,
                    cover: cover,
                    preview: preview,
                    duration: duration,
                    group: updated[idx].group
                )
                if updated[idx].merge(from: newer, replaceCover: true) {
                    changed = true
                    if updated[idx].cover != nil {
                        enrichedBatch.append(updated[idx])
                    }
                }
            }
            if changed {
                self.films = updated
                if !enrichedBatch.isEmpty {
                    HomeCovers.shared.prefetch(films: enrichedBatch, limit: 12, scope: "\(self.prefetchScope).enrich")
                }
            }
        }
    }

    private func loadWithRules(_ request: URLRequest) {
        pendingLoadTask?.cancel()
        pendingLoadTask = nil
        let targetWebView = webView
        let controller = targetWebView.configuration.userContentController
        if rulesBypassedForGate {
            CatalogContentRules.shared.remove(from: controller)
            load(request)
            return
        }
        if let cached = CatalogContentRules.shared.cachedRuleList(for: rulesProfile) {
            controller.removeAllContentRuleLists()
            controller.add(cached)
            load(request)
            return
        }
        let profile = rulesProfile
        let generation = pageGeneration
        pendingLoadTask = Task { [weak self] in
            defer {
                if let self, self.pageGeneration == generation {
                    self.pendingLoadTask = nil
                }
            }
            guard let self else { return }
            await CatalogContentRules.shared.apply(profile, to: targetWebView.configuration.userContentController)
            guard !Task.isCancelled, self.pageGeneration == generation else { return }
            self.load(request)
        }
    }

    func pauseForPlayback() {
        borrowedByPlayer = true
        cancelReading()
        retryTask?.cancel()
        retryTask = nil
    }

    func resumeAfterPlayback() {
        guard borrowedByPlayer else { return }
        borrowedByPlayer = false
        attachNavigationDelegate()
        if hasWebView {
            webView.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        }
        if active && page == .detail && !finishedReadingRelated && hasWebView && hasCommittedDocument {
            readPage()
        }
    }

    func activate(owner: String? = nil) {
        activeOwners.insert(owner ?? defaultOwner)
        guard !active else { return }
        active = true
        if hasWebView {
            installMessageHandlers(on: webView.configuration.userContentController)
        }
        retryCount = 0
        let updates = CatalogNetwork.shared.updates
        var previous = updates.value
        networkChanges = updates.removeDuplicates().sink { [weak self] route in
            let changed = previous != nil && previous != route
            previous = route
            guard let self, route?.online == true, !self.borrowedByPlayer else { return }
            self.retryCount = 0
            if self.needsRecovery { self.scheduleRetry() }
            else if changed && (self.state == .loading || self.continuation == .loading) {
                self.retryInterruptedLoad()
            }
        }
        guard !borrowedByPlayer else { return }
        if needsRecovery { scheduleRetry(); return }

        let hasLiveWeb = hasWebView
        let webURL = hasLiveWeb ? webView.url : nil
        let isWebLoading = hasLiveWeb && webView.isLoading
        let canReadWeb = hasLiveWeb && (!isWebLoading || hasCommittedDocument)

        if let pending = pendingPage {
            guard fastFetchTask == nil, pendingLoadTask == nil else { return }
            switch pending {
            case .link(let nextURL):
                if !hasLiveWeb || (webURL != nextURL && !isWebLoading) {
                    loadLinkPage(nextURL, cachePolicy: .useProtocolCachePolicy)
                } else if canReadWeb {
                    readPage()
                }
            case .recommendations:
                if canReadWeb { readPage() }
            }
            return
        }

        if state != .ready && fastFetchTask == nil && pendingLoadTask == nil {
            let hostMismatch = page == .home && (webURL.map { !Site.matchesHost($0, domain: Site.activeHost) } ?? false)
            if !hasLiveWeb || (webURL == nil && !isWebLoading) || (hostMismatch && !isWebLoading) {
                open()
            } else if canReadWeb {
                readPage()
            }
        } else if fastFetchTask == nil && pendingLoadTask == nil {
            if page == .home && awaitingHomeBatch && canReadWeb {
                readPage()
            } else if page == .detail && !finishedReadingRelated {
                if canReadWeb {
                    readPage()
                } else if !hasLiveWeb {
                    loadWithRules(URLRequest(url: entry, cachePolicy: .useProtocolCachePolicy))
                }
            }
        }
    }

    func deactivate(owner: String? = nil) {
        activeOwners.remove(owner ?? defaultOwner)
        guard active, activeOwners.isEmpty else { return }
        active = false
        if hasWebView {
            removeMessageHandlers(from: webView.configuration.userContentController)
        }
        networkChanges = nil
        retryTask?.cancel()
        retryTask = nil
        HomeCovers.shared.cancelPrefetch(prefix: prefetchScope)
        cancelReading()
    }

    private func cancelReading() {
        pageGeneration &+= 1
        readGeneration &+= 1
        reading?.cancel()
        reading = nil
        fastFetchTask?.cancel()
        fastFetchTask = nil
        enrichRelatedTask?.cancel()
        enrichRelatedTask = nil
        attemptedEnrichKeys.removeAll()
        pendingLoadTask?.cancel()
        pendingLoadTask = nil
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard active, !borrowedByPlayer, hasWebView, fastFetchTask == nil, message.frameInfo.isMainFrame else { return }
        if message.name == "pageReady" {
            guard let current = webView.url, Site.allows(current) else { return }
            if state != .ready || pendingPage != nil || (page == .home && awaitingHomeBatch) || (page == .detail && !finishedReadingRelated) {
                readPage()
            }
            return
        }
        guard page == .detail, message.name == "filmRecommendations",
              let current = webView.url, Site.allows(current),
              message.body as? String == current.path(percentEncoded: true),
              current.lastPathComponent.lowercased() == entry.lastPathComponent.lowercased() else { return }
        readPage()
    }

    override func began() {
        guard !borrowedByPlayer else { return }
        readGeneration &+= 1
        reading?.cancel()
        reading = nil
        retryTask?.cancel()
        retryTask = nil
        needsRecovery = false
        if pendingPage == nil {
            if state != .website && (page != .detail || metadata == nil) {
                state = .loading
            }
            awaitingHomeBatch = true
            if page == .home { filmKeys.removeAll(); cursor = nil }
        }
    }

    override func failed(_ description: String) {
        guard !borrowedByPlayer else { return }
        readGeneration &+= 1
        reading?.cancel()
        reading = nil
        if pendingPage != nil {
            pendingPage = nil
            if stagingShortHomeFirstBatch {
                stagingShortHomeFirstBatch = false
                continuation = .idle
                state = .error(description)
            } else {
                continuation = .failed(description)
            }
        } else if page == .detail && metadata != nil {
            if !needsRecovery {
                finishedReadingRelated = true
            }
        } else {
            state = .error(description)
        }
    }

    override func interrupted() {
        recover("本次载入已中断，请重试。")
    }

    override func navigationFailed(_ error: NSError) {
        let networkErrors = [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorTimedOut,
                             NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
                             NSURLErrorDataNotAllowed]
        if error.domain == NSURLErrorDomain && networkErrors.contains(error.code) {
            recover(error.localizedDescription)
        } else { failed(error.localizedDescription) }
    }

    private func recover(_ message: String) {
        needsRecovery = true
        failed(message)
        if retryCount >= 2 && page == .detail && metadata != nil {
            finishedReadingRelated = true
        }
        scheduleRetry()
    }

    private func resetRecovery() {
        retryTask?.cancel()
        retryTask = nil
        retryCount = 0
        needsRecovery = false
    }

    private func scheduleRetry() {
        guard active, !borrowedByPlayer, needsRecovery, retryTask == nil, retryCount < 2,
              CatalogNetwork.shared.updates.value?.online != false else { return }
        let delay = retryCount == 0 ? 1 : 3
        retryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self else { return }
            self.retryTask = nil
            guard self.active, !self.borrowedByPlayer, self.needsRecovery,
                  CatalogNetwork.shared.updates.value?.online != false else { return }
            self.retryCount += 1
            self.retryInterruptedLoad()
        }
    }

    private func retryInterruptedLoad() {
        retryTask?.cancel()
        retryTask = nil
        needsRecovery = false
        cancelReading()
        var target = pendingPage
        if case .failed = continuation { target = cursor }
        if let target {
            pendingPage = target
            continuation = .loading
            clickedMore = false
            let url: URL
            switch target {
            case .link(let next): url = next
            case .recommendations: url = entry
            }
            loadWithRules(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        } else if page == .detail && metadata != nil {
            loadWithRules(URLRequest(url: entry, cachePolicy: .reloadIgnoringLocalCacheData))
        } else {
            openFirstPage(cachePolicy: .reloadIgnoringLocalCacheData)
        }
    }

    override func committed() {
        guard active, !borrowedByPlayer, fastFetchTask == nil else { return }
        readPage()
    }

    override func loaded() {
        guard !needsRecovery, !borrowedByPlayer, fastFetchTask == nil else { return }
        if page == .home && (reading != nil || (state == .ready && pendingPage == nil && !awaitingHomeBatch)) { return }
        if page == .detail && finishedReadingRelated { return }
        readPage()
    }

    func openSiteVerification() {
        resetRecovery()
        let targetWebView = webView
        enterGateMode()
        if pendingPage != nil {
            continuation = .verify
        } else {
            state = .website
        }
        verificationSheetNonce &+= 1
        if targetWebView.url == nil && !targetWebView.isLoading {
            load(URLRequest(url: entry, cachePolicy: .reloadIgnoringLocalCacheData))
        }
        if active && reading == nil {
            readPage()
        }
    }

    private func enterGateMode() {
        guard hasWebView else { return }
        if page == .home {
            SiteFetcher.shared.unregister(anchor: webView)
        }
        if !rulesBypassedForGate {
            rulesBypassedForGate = true
            CatalogContentRules.shared.remove(from: webView.configuration.userContentController)
        }
    }

    private func restoreRulesIfNeeded() {
        guard rulesBypassedForGate, hasWebView else { return }
        rulesBypassedForGate = false
        let profile = rulesProfile
        let targetWebView = webView
        let generation = pageGeneration
        Task { [weak self] in
            guard let list = await CatalogContentRules.shared.ruleList(for: profile) else { return }
            guard let self, !Task.isCancelled,
                  !self.rulesBypassedForGate,
                  self.pageGeneration == generation else { return }
            let controller = targetWebView.configuration.userContentController
            controller.removeAllContentRuleLists()
            controller.add(list)
        }
    }

    private func receiveRecommendations(_ status: Recommendations, films incoming: [Film], quietPolls: Int) -> Bool {
        let firstPage = pendingPage == nil
        let settled = !status.busy && (status.more || quietPolls >= 3)
        var complete = false
        var madeProgress = false
        if status.found && !incoming.isEmpty && (firstPage || (!status.busy && settled)) {
            let enrichedBatch = enrichFromCachedHomeMetadata(Self.mergeDuplicates(incoming))
            let dedupedIncoming = enrichedBatch.films
            let liveCoverKeys = enrichedBatch.liveCoverKeys
            let replaceableCoverKeys = fallbackCoverKeys.intersection(liveCoverKeys)
            let incomingDOMKeys = dedupedIncoming.map(\.libraryKey)
            let domAdvanced = !firstPage && (
                incomingDOMKeys.count > lastRecommendationDOMKeys.count ||
                incomingDOMKeys != lastRecommendationDOMKeys
            )
            let replace = firstPage && filmKeys.isEmpty && !stagingShortHomeFirstBatch
            if replace && !displayFilms.isEmpty && !settled && dedupedIncoming.count < displayFilms.count {
                return false
            }
            var newlyCovered: [Film] = []
            var appended: [Film] = []

            if replace {
                let visible = displayFilms
                let visibleByKey = Dictionary(uniqueKeysWithValues: visible.map { ($0.libraryKey, $0) })
                var seenKeys: Set<String> = []
                var new = dedupedIncoming.filter { seenKeys.insert($0.libraryKey).inserted }
                for index in new.indices {
                    if let existing = visibleByKey[new[index].libraryKey] {
                        let hadCover = new[index].cover != nil
                        _ = new[index].merge(from: existing)
                        if !hadCover && new[index].cover != nil {
                            fallbackCoverKeys.insert(new[index].libraryKey)
                        }
                    }
                }
                let indexMap = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.libraryKey, $0) })
                latestHomeFilms = new
                latestHomeIndexByKey = indexMap
                latestHomeKeys = Set(indexMap.keys)
                appended = new
                let targetVisibleCount = min(visible.count, HomeSnapshot.count)
                if !visible.isEmpty && status.more && new.count < targetVisibleCount {
                    stagingShortHomeFirstBatch = true
                    fallbackCoverKeys.subtract(liveCoverKeys)
                    lastRecommendationDOMKeys = incomingDOMKeys
                    consecutiveDuplicatePages = 0
                    restoreRulesIfNeeded()
                    SiteFetcher.shared.register(anchor: webView)
                    HomeCovers.shared.prefetch(films: new, limit: 8, heroFirst: true, scope: "\(prefetchScope).front")
                    beginHomeRecommendationBatch()
                    return true
                }
                commitHomeFirstBatch(new, visible: visible, liveCoverKeys: liveCoverKeys)
                if settled {
                    persistHomeSnapshotIfReady(latestHomeFilms, hasMore: status.more)
                }
                HomeCovers.shared.prefetch(films: new, limit: 8, heroFirst: true, scope: "\(prefetchScope).front")
                if let started = loadStartedAt {
                    PerfLog.logger.info("Catalog home first-batch transport=webview ms=\(PerfLog.elapsedMs(since: started)) count=\(new.count)")
                    loadStartedAt = nil
                }
            } else if stagingShortHomeFirstBatch {
                let latestMerged = Self.mergeIncomingFilms(
                    dedupedIncoming,
                    into: &latestHomeFilms,
                    indexByKey: &latestHomeIndexByKey,
                    filmKeys: &latestHomeKeys,
                    replaceableCoverKeys: replaceableCoverKeys
                )
                appended = latestMerged.appended
                newlyCovered = latestMerged.newlyCovered
                if !appended.isEmpty {
                    HomeCovers.shared.prefetch(films: appended, limit: 6, scope: "\(prefetchScope).more")
                }
                if !newlyCovered.isEmpty {
                    HomeCovers.shared.prefetch(films: newlyCovered, limit: 8, scope: "\(prefetchScope).enrich")
                }
            } else {
                var activeList = films
                var activeIndex = filmIndexByKey
                let merged = Self.mergeIncomingFilms(
                    dedupedIncoming,
                    into: &activeList,
                    indexByKey: &activeIndex,
                    filmKeys: &filmKeys,
                    replaceableCoverKeys: replaceableCoverKeys
                )
                newlyCovered = merged.newlyCovered
                appended = merged.appended
                if merged.changedExisting || !appended.isEmpty {
                    films = activeList
                    filmIndexByKey = activeIndex
                }
                let latestMerged = Self.mergeIncomingFilms(
                    dedupedIncoming,
                    into: &latestHomeFilms,
                    indexByKey: &latestHomeIndexByKey,
                    filmKeys: &latestHomeKeys,
                    replaceableCoverKeys: replaceableCoverKeys
                )
                if latestMerged.changedExisting || !latestMerged.appended.isEmpty {
                    if !deferredBannerSuppressed && !deferredBaselineKeys.isEmpty {
                        let unseenCount = latestHomeFilms.reduce(into: 0) { count, film in
                            if !deferredBaselineKeys.contains(film.libraryKey) { count += 1 }
                        }
                        if unseenCount > 0 {
                            pendingHomeFilms = latestHomeFilms
                            pendingHomeNewCount = unseenCount
                        }
                    }
                }
                if settled {
                    persistHomeSnapshotIfReady(latestHomeFilms, hasMore: status.more, forceUpdate: latestMerged.enrichedFront)
                }
                if !appended.isEmpty {
                    HomeCovers.shared.prefetch(films: appended, limit: 6, scope: "\(prefetchScope).more")
                }
                if !newlyCovered.isEmpty {
                    let heroNeeded = newlyCovered.first?.id == activeList.first?.id
                    HomeCovers.shared.prefetch(films: newlyCovered, limit: 8, heroFirst: heroNeeded, scope: "\(prefetchScope).enrich")
                }
            }
            fallbackCoverKeys.subtract(liveCoverKeys)
            if firstPage || domAdvanced || !appended.isEmpty {
                lastRecommendationDOMKeys = incomingDOMKeys
            }
            if !appended.isEmpty {
                consecutiveDuplicatePages = 0
            } else if domAdvanced {
                consecutiveDuplicatePages += 1
            }
            if !stagingShortHomeFirstBatch {
                state = .ready
            }
            restoreRulesIfNeeded()
            SiteFetcher.shared.register(anchor: webView)
            madeProgress = !appended.isEmpty || (domAdvanced && consecutiveDuplicatePages <= Self.maxConsecutiveDuplicatePages)
            complete = settled && (firstPage || !appended.isEmpty || domAdvanced)
        } else if firstPage && status.empty && quietPolls >= 3 {
            films.removeAll()
            filmIndexByKey.removeAll()
            previewFilms.removeAll()
            resetHomeTracking()
            cachedHomeMetadataByKey.removeAll()
            forceImmediateHomeApply = false
            filmKeys.removeAll()
            savedSnapshotCount = 0
            savedSnapshotNavigationGroups.removeAll()
            lastRecommendationDOMKeys.removeAll()
            consecutiveDuplicatePages = 0
            HomeSnapshot.clear()
            complete = true
        }
        let reachedEnd = !firstPage && quietPolls >= 6 && (!incoming.isEmpty || status.empty)
        guard complete || reachedEnd else { return false }
        if stagingShortHomeFirstBatch {
            let visible = displayFilms
            let targetVisibleCount = min(visible.count, HomeSnapshot.count)
            let canContinueStaging = status.more && madeProgress && !reachedEnd && latestHomeFilms.count < targetVisibleCount
            if canContinueStaging {
                beginHomeRecommendationBatch()
                return true
            }
            stagingShortHomeFirstBatch = false
            let stalledShortWithMore = status.more && latestHomeFilms.count < targetVisibleCount
            if stalledShortWithMore && !visible.isEmpty {
                films = visible
                filmIndexByKey = Dictionary(uniqueKeysWithValues: visible.enumerated().map { ($1.libraryKey, $0) })
                filmKeys = Set(filmIndexByKey.keys)
                previewFilms = []
                cursor = .recommendations
                pendingPage = nil
                continuation = .idle
                awaitingHomeBatch = false
                clickedMore = false
                state = .ready
                restoreRulesIfNeeded()
                SiteFetcher.shared.register(anchor: webView)
                resetRecovery()
                return true
            }
            if !latestHomeFilms.isEmpty {
                let stagedLiveCovers = Set(latestHomeFilms.compactMap {
                    $0.cover != nil && !fallbackCoverKeys.contains($0.libraryKey) ? $0.libraryKey : nil
                })
                commitHomeFirstBatch(latestHomeFilms, visible: visible, liveCoverKeys: stagedLiveCovers)
                persistHomeSnapshotIfReady(latestHomeFilms, hasMore: status.more)
            }
            if let started = loadStartedAt {
                let count = latestHomeFilms.count
                PerfLog.logger.info("Catalog home first-batch transport=webview ms=\(PerfLog.elapsedMs(since: started)) count=\(count)")
                loadStartedAt = nil
            }
        }
        cursor = status.more ? .recommendations : nil
        pendingPage = nil
        continuation = .idle
        gateRect = nil
        awaitingHomeBatch = false
        clickedMore = false
        state = .ready
        restoreRulesIfNeeded()
        SiteFetcher.shared.register(anchor: webView)
        resetRecovery()
        if status.more {
            let needsInitialFill = films.count < Self.homeInitialTargetCount
            let userApproachingTail = maxSeenIndex > 0 && (films.count - 1 - maxSeenIndex) <= preloadThreshold
            if firstPage || (madeProgress && (needsInitialFill || userApproachingTail)) {
                loadMore()
            }
        }
        return true
    }

    private func evaluateExtractor(mode: String) async -> String? {
        let hosts = Site.allowedHosts
        if let raw = try? await webView.callAsyncJavaScript(
            "return window.__missavExtract?.(mode, null, null, allowedHosts);",
            arguments: ["mode": mode, "allowedHosts": hosts],
            in: nil,
            contentWorld: .defaultClient
        ) as? String {
            return raw
        }
        guard let source = Self.extractorSource else { return nil }
        _ = try? await evaluate("window.__missavExtract = (\(source)); true;")
        return try? await webView.callAsyncJavaScript(
            "return window.__missavExtract?.(mode, null, null, allowedHosts);",
            arguments: ["mode": mode, "allowedHosts": hosts],
            in: nil,
            contentWorld: .defaultClient
        ) as? String
    }

    private func readPage() {
        readGeneration &+= 1
        let pGen = pageGeneration
        let rGen = readGeneration
        reading?.cancel()
        reading = nil
        guard active, !borrowedByPlayer, hasWebView else { return }
        if state == .ready, let current = webView.url, completedPages.contains(current) {
            if case .link(let target) = pendingPage, target == current {
                pendingPage = nil
                cursor = nil
                continuation = .idle
            }
            return
        }
        guard Self.extractorSource != nil else { return failed("缺少影片列表解析文件。") }
        let mode = page.rawValue
        reading = Task { [weak self] in
            defer {
                if let self, self.readGeneration == rGen {
                    self.reading = nil
                }
            }
            var attempt = 0
            var pollsWithoutMore = 0
            var lastPollHomeKeys: [String] = []
            var emptyResultPolls = 0
            var stableRelatedPolls = 0
            let readStarted = ContinuousClock.now
            while !Task.isCancelled {
                guard let self, !self.borrowedByPlayer,
                      self.pageGeneration == pGen, self.readGeneration == rGen else { return }
                if let raw = await self.evaluateExtractor(mode: mode),
                   let decoded = await Self.decode(raw),
                   !Task.isCancelled, self.pageGeneration == pGen, self.readGeneration == rGen {
                    let listing = decoded.listing
                    if listing.ipBanned == true {
                        self.failed("当前 IP 已被站点临时限制，请切换网络或代理节点后重试")
                        return
                    }
                    let films = decoded.films
                    emptyResultPolls = listing.emptyResults == true ? emptyResultPolls + 1 : 0
                    if self.page == .home, let recommendations = listing.home {
                        self.feeds = decoded.feeds
                        if !decoded.navigationGroups.isEmpty && decoded.navigationGroups != self.navigationGroups {
                            self.navigationGroups = decoded.navigationGroups
                            if self.savedSnapshotCount > 0 && !self.latestHomeFilms.isEmpty {
                                self.persistHomeSnapshotIfReady(self.latestHomeFilms, hasMore: recommendations.more, forceUpdate: true)
                            }
                        }
                        self.action = listing.searchAction.flatMap { Site.allows($0) ? $0 : nil }
                        self.field = listing.searchField
                        let hasRealHomeSignal = recommendations.found || !films.isEmpty || recommendations.empty
                        if self.state == .website && hasRealHomeSignal {
                            self.state = .loading
                            self.gateRect = nil
                            attempt = 0
                        }
                        if self.continuation == .verify && hasRealHomeSignal {
                            self.continuation = .loading
                            self.gateRect = nil
                            self.clickedMore = false
                            attempt = 0
                        }
                        let currentPollKeys = films.map(\.libraryKey)
                        let homeListUnchanged = currentPollKeys == lastPollHomeKeys
                        lastPollHomeKeys = currentPollKeys
                        pollsWithoutMore = (recommendations.found && !recommendations.more && !recommendations.busy && homeListUnchanged)
                            ? pollsWithoutMore + 1 : 0
                        let firstPage = self.pendingPage == nil
                        if self.receiveRecommendations(recommendations, films: films, quietPolls: pollsWithoutMore) { return }
                        if recommendations.more && !recommendations.busy && !self.clickedMore &&
                            (!firstPage || (self.filmKeys.isEmpty && attempt >= 3)) {
                            let action = await self.evaluateExtractor(mode: "advanceRecommendations")
                            guard !Task.isCancelled, self.pageGeneration == pGen, self.readGeneration == rGen else { return }
                            self.clickedMore = action == "clicked"
                        }
                    } else if self.page == .detail, let detail = listing.detail,
                       self.webView.url?.lastPathComponent.lowercased() == self.entry.lastPathComponent.lowercased() {
                        if self.state == .website { attempt = 0 }
                        self.restoreRulesIfNeeded()
                        self.metadata = FilmMetadata(title: detail.title,
                                                     cover: detail.cover,
                                                     actors: detail.actors.filter { Site.allows($0.url) },
                                                     tags: detail.tags.filter { Site.allows($0.url) },
                                                     hasRelatedSection: detail.hasRelatedSection,
                                                     media: detail.media ?? self.metadata?.media)
                        let incomingRelated = Self.mergeDuplicates(films)
                        let existingByKey = Dictionary(uniqueKeysWithValues: self.films.map { ($0.libraryKey, $0) })
                        let related = incomingRelated.map { fresh -> Film in
                            if var prev = existingByKey[fresh.libraryKey] {
                                _ = prev.merge(from: fresh)
                                return prev
                            }
                            return fresh
                        }
                        if !related.isEmpty && related == self.films {
                            stableRelatedPolls += 1
                        } else {
                            stableRelatedPolls = 0
                            if !related.isEmpty {
                                self.films = related
                                HomeCovers.shared.prefetch(films: related, limit: 6, scope: self.prefetchScope)
                                self.enrichRelatedCoversIfNeeded(related)
                            }
                        }
                        self.state = .ready
                        self.gateRect = nil
                        self.resetRecovery()
                        if let started = self.loadStartedAt {
                            PerfLog.logger.info("Catalog detail transport=webview ms=\(PerfLog.elapsedMs(since: started)) related=\(related.count)")
                            self.loadStartedAt = nil
                        }
                        if !related.isEmpty && stableRelatedPolls >= 2 {
                            self.finishedReadingRelated = true
                            return
                        }
                    } else if self.page == .actors || self.page == .tags {
                        let entries = decoded.directory
                        if !entries.isEmpty || listing.empty == true {
                            self.restoreRulesIfNeeded()
                            self.receive(listing, films: [], entries: entries, resolvedURL: self.webView.url)
                            self.state = .ready
                            if let started = self.loadStartedAt {
                                PerfLog.logger.info("Catalog \(mode, privacy: .public) transport=webview ms=\(PerfLog.elapsedMs(since: started)) count=\(entries.count)")
                                self.loadStartedAt = nil
                            }
                            return
                        }
                    } else if self.page == .listing && (!films.isEmpty || listing.empty == true || emptyResultPolls >= 3) {
                        let fallback = self.fallbackSearchURL
                        self.fallbackSearchURL = nil
                        if films.isEmpty, self.pendingPage == nil,
                           self.listStartURL == nil, let fallback, Site.allows(fallback) {
                            self.listStartURL = fallback
                            self.open()
                            return
                        }
                        self.restoreRulesIfNeeded()
                        self.receive(listing, films: films, entries: [], resolvedURL: self.webView.url)
                        self.state = .ready
                        if let started = self.loadStartedAt {
                            PerfLog.logger.info("Catalog listing transport=webview ms=\(PerfLog.elapsedMs(since: started)) count=\(films.count)")
                            self.loadStartedAt = nil
                        }
                        return
                    }
                    if listing.gate == true {
                        self.enterGateMode()
                        if self.gateRect != listing.gateRect {
                            self.gateRect = listing.gateRect
                        }
                        if self.pendingPage != nil {
                            let entering = self.continuation != .verify
                            self.continuation = .verify
                            if entering { self.verificationSheetNonce &+= 1 }
                        } else {
                            let entering = self.state != .website
                            self.state = .website
                            if entering { self.verificationSheetNonce &+= 1 }
                        }
                    }
                }
                guard !Task.isCancelled, self.pageGeneration == pGen, self.readGeneration == rGen else { return }
                attempt += 1
                let elapsedSeconds = Double(PerfLog.elapsedMs(since: readStarted)) / 1000.0
                if self.pendingPage != nil {
                    if elapsedSeconds >= 18 && self.continuation != .verify {
                        if self.page == .home { self.recover("未能载入更多推荐。") }
                        else { self.failed("未能读取更多内容。") }
                        return
                    }
                } else if self.page == .home {
                    if elapsedSeconds >= 18 && self.state != .website {
                        self.recover("暂时无法载入站点的推荐影片。")
                        return
                    }
                } else if self.page != .listing {
                    let timeout: Double = self.page == .detail ? (self.metadata?.hasRelatedSection == true ? 18 : 12) : 14
                    if elapsedSeconds >= timeout && self.state != .website {
                        if self.page == .detail, self.state == .ready { self.finishedReadingRelated = true }
                        if self.state != .ready {
                            switch self.page {
                            case .detail: self.state = .error("暂时无法读取这部影片的详细资料。")
                            default: self.state = .error("暂时无法读取站点目录。")
                            }
                        }
                        return
                    }
                } else if elapsedSeconds >= 16 && self.state != .website {
                    self.failed("暂时无法读取影片列表，请重试。")
                    return
                }
                let interval: Double = attempt < 4 ? 0.25 : (attempt < 8 ? 0.6 : 1.2)
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    private func receive(_ listing: Listing, films incomingFilms: [Film], entries incomingEntries: [CatalogLink], resolvedURL: URL?) {
        resetRecovery()
        let appending = pendingPage != nil
        if !appending {
            filmKeys.removeAll()
            filmIndexByKey.removeAll()
            directoryKeys.removeAll()
            directoryIndexByKey.removeAll()
            pageNumbers.removeAll()
        }
        let mergedFilms = Self.mergeDuplicates(incomingFilms)
        let mergedEntries = Self.mergeDirectoryDuplicates(incomingEntries)
        var newlyCovered: [Film] = []
        var newlyPortraited: [CatalogLink] = []
        let newFilms: [Film]
        let newEntries: [CatalogLink]
        if appending {
            var updatedFilms = films
            let filmMerge = Self.mergeIncomingFilms(
                mergedFilms,
                into: &updatedFilms,
                indexByKey: &filmIndexByKey,
                filmKeys: &filmKeys
            )
            newlyCovered = filmMerge.newlyCovered
            newFilms = filmMerge.appended
            if filmMerge.changedExisting || !newFilms.isEmpty { films = updatedFilms }

            var updatedEntries = directory
            let dirMerge = Self.mergeIncomingDirectory(
                mergedEntries,
                into: &updatedEntries,
                indexByKey: &directoryIndexByKey,
                directoryKeys: &directoryKeys
            )
            newlyPortraited = dirMerge.newlyPortraited
            newEntries = dirMerge.appended
            if dirMerge.changedExisting || !newEntries.isEmpty { directory = updatedEntries }
        } else {
            newFilms = mergedFilms.filter { filmKeys.insert($0.libraryKey).inserted }
            newEntries = mergedEntries.filter { directoryKeys.insert($0.directoryKey).inserted }
            films = newFilms
            filmIndexByKey = Dictionary(uniqueKeysWithValues: newFilms.enumerated().map { ($1.libraryKey, $0) })
            directory = newEntries
            directoryIndexByKey = Dictionary(uniqueKeysWithValues: newEntries.enumerated().map { ($1.directoryKey, $0) })
        }
        if let controls = listing.controls {
            self.controls = controls
            if !appending { firstDisplayedPage = controls.currentPage }
            for film in newFilms { pageNumbers[film.id] = controls.currentPage }
            for item in newEntries { pageNumbers[item.id] = controls.currentPage }
        }
        if !newFilms.isEmpty {
            let tier = appending ? "\(prefetchScope).more" : "\(prefetchScope).front"
            HomeCovers.shared.prefetch(films: newFilms, limit: 8, scope: tier)
        }
        if !newlyCovered.isEmpty {
            HomeCovers.shared.prefetch(films: newlyCovered, limit: 8, scope: "\(prefetchScope).enrich")
        }
        if page == .actors, !newEntries.isEmpty {
            let tier = appending ? "\(prefetchScope).more" : "\(prefetchScope).front"
            HomeCovers.shared.prefetchPortraits(newEntries, limit: 10, scope: tier)
        }
        if page == .actors, !newlyPortraited.isEmpty {
            HomeCovers.shared.prefetchPortraits(newlyPortraited, limit: 10, scope: "\(prefetchScope).enrich")
        }
        if case .link(let url) = pendingPage { completedPages.insert(url) }
        else { completedPages.insert(listStartURL ?? entry) }
        if let resolvedURL { completedPages.insert(resolvedURL) }
        cursor = listing.next.flatMap { Site.allows($0) && !completedPages.contains($0) ? .link($0) : nil }
        pendingPage = nil
        continuation = .idle
        gateRect = nil
        let addedAny = !newFilms.isEmpty || !newEntries.isEmpty
        let currentCount = (page == .actors || page == .tags) ? directory.count : films.count
        if addedAny, cursor != nil, maxSeenIndex > 0, (currentCount - 1 - maxSeenIndex) <= preloadThreshold {
            loadMore()
        }
    }

    nonisolated private static func mergeIncomingFilms(
        _ deduped: [Film],
        into list: inout [Film],
        indexByKey: inout [String: Int],
        filmKeys: inout Set<String>,
        replaceableCoverKeys: Set<String> = []
    ) -> (changedExisting: Bool, enrichedFront: Bool, newlyCovered: [Film], appended: [Film]) {
        var changedExisting = false
        var enrichedFront = false
        var newlyCovered: [Film] = []
        var appended: [Film] = []
        for candidate in deduped {
            let key = candidate.libraryKey
            if let index = indexByKey[key], index < list.count {
                let previousCover = list[index].cover
                let canReplaceCover = replaceableCoverKeys.contains(key)
                if list[index].merge(from: candidate, replaceCover: canReplaceCover) {
                    changedExisting = true
                    if index < HomeSnapshot.count { enrichedFront = true }
                    if list[index].cover != nil && (previousCover == nil || previousCover != list[index].cover) {
                        newlyCovered.append(list[index])
                    }
                }
            } else if filmKeys.insert(key).inserted {
                indexByKey[key] = list.count
                list.append(candidate)
                appended.append(candidate)
            }
        }
        return (changedExisting, enrichedFront, newlyCovered, appended)
    }

    nonisolated private static func mergeIncomingDirectory(
        _ deduped: [CatalogLink],
        into list: inout [CatalogLink],
        indexByKey: inout [String: Int],
        directoryKeys: inout Set<String>
    ) -> (changedExisting: Bool, newlyPortraited: [CatalogLink], appended: [CatalogLink]) {
        var changedExisting = false
        var newlyPortraited: [CatalogLink] = []
        var appended: [CatalogLink] = []
        for candidate in deduped {
            let key = candidate.directoryKey
            if let index = indexByKey[key], index < list.count {
                let hadPortrait = list[index].portrait != nil
                if list[index].merge(from: candidate) {
                    changedExisting = true
                    if !hadPortrait && list[index].portrait != nil {
                        newlyPortraited.append(list[index])
                    }
                }
            } else if directoryKeys.insert(key).inserted {
                indexByKey[key] = list.count
                list.append(candidate)
                appended.append(candidate)
            }
        }
        return (changedExisting, newlyPortraited, appended)
    }

    nonisolated private static func mergeDirectoryDuplicates(_ incoming: [CatalogLink]) -> [CatalogLink] {
        var result: [CatalogLink] = []
        var indexByKey: [String: Int] = [:]
        result.reserveCapacity(incoming.count)
        for item in incoming {
            let key = item.directoryKey
            if let existingIndex = indexByKey[key] {
                _ = result[existingIndex].merge(from: item)
            } else {
                indexByKey[key] = result.count
                result.append(item)
            }
        }
        return result
    }

    nonisolated private static func mergeDuplicates(_ incoming: [Film]) -> [Film] {
        var result: [Film] = []
        var indexByKey: [String: Int] = [:]
        result.reserveCapacity(incoming.count)
        for film in incoming {
            let key = film.libraryKey
            if let existingIndex = indexByKey[key] {
                _ = result[existingIndex].merge(from: film)
            } else {
                indexByKey[key] = result.count
                result.append(film)
            }
        }
        return result
    }

    nonisolated private static func sanitizeNavigationGroups(_ groups: [NavigationGroup], matchingHost: String? = nil) -> [NavigationGroup] {
        func permits(_ url: URL) -> Bool {
            guard Site.allows(url) else { return false }
            if let matchingHost { return Site.matchesHost(url, domain: matchingHost) }
            return true
        }
        var seen: Set<String> = []
        return groups.compactMap { group in
            let name = group.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { return nil }
            let children = group.children.filter { permits($0.url) }
            let directURL = group.url.flatMap { permits($0) ? $0 : nil }
            guard !children.isEmpty || directURL != nil else { return nil }
            return NavigationGroup(name: name, url: children.isEmpty ? directURL : nil, children: children)
        }
    }

    /// 单请求 SSR 读取影片详情片源（供观看记录等入口发起离线缓存前弹出清晰度选择，不创建 WebView）。
    static func fetchSSRMedia(for filmURL: URL) async -> FilmSSRMedia? {
        guard SiteFetcher.shared.isAvailable else { return nil }
        let targetURL = Site.rewritingToActiveHost(filmURL)
        guard let fetched = await SiteFetcher.shared.fetchAndExtract(url: targetURL, mode: CatalogPage.detail.rawValue),
              let decoded = await Self.decode(fetched.raw),
              decoded.listing.ipBanned != true,
              decoded.listing.gate != true else {
            return nil
        }
        return decoded.listing.detail?.media
    }

    nonisolated private static func decode(_ raw: String) async -> DecodedListing? {
        await Task.detached(priority: .userInitiated) {
            guard let listing = try? JSONDecoder().decode(Listing.self, from: Data(raw.utf8)) else { return nil }
            let films = listing.films.filter { Site.allows($0.url) }
            let directory = (listing.directory ?? []).filter { Site.allows($0.url) }
            let feeds = (listing.feeds ?? []).filter { Site.allows($0.url) }
            let navigationGroups = Self.sanitizeNavigationGroups(listing.navigationGroups ?? [])
            return DecodedListing(listing: listing, films: films, directory: directory, feeds: feeds, navigationGroups: navigationGroups)
        }.value
    }
}
