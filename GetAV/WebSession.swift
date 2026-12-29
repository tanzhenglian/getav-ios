import os
import SwiftUI
import WebKit

enum PerfLog {
    static let logger = Logger(subsystem: "io.github.tanzhenglian.getav.ios", category: "Perf")

    static func elapsedMs(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let components = duration.components
        return Int(components.seconds * 1000) + Int(components.attoseconds / 1_000_000_000_000_000)
    }
}

struct OfficialDomain: Codable, Hashable, Identifiable, Sendable {
    let host: String
    let label: String

    var id: String { host }

    init(host: String, label: String = "") {
        self.host = host
        self.label = label
    }
}

struct RawOfficialDomainEntry: Decodable, Sendable {
    let url: String?
    let host: String?
    let label: String?
}

enum DomainSelectionMode: String, Codable, Sendable {
    case auto = "AUTO"
    case manual = "MANUAL"

    static func fromStored(_ raw: String?) -> DomainSelectionMode {
        guard let raw else { return .auto }
        return raw.uppercased() == "MANUAL" ? .manual : .auto
    }
}

enum DomainAddResult: Equatable, Sendable {
    case added(String)
    case duplicate(String)
    case invalid
}

enum DomainRemoveResult: Equatable, Sendable {
    case removed
    case blockedActiveManual
    case notFound
}

enum Site {
    static let bootstrapHost = "getav.live"
    static let defaultDomains = [bootstrapHost]
    static let defaultHost = bootstrapHost
    static let directoryPageURL = URL(string: "https://getav.info/zh/")!
    static let directoryPageHost = "getav.info"

    fileprivate struct Storage: Sendable {
        var activeHost: String
        var selectionMode: DomainSelectionMode
        var officialDomains: [OfficialDomain]
        var customDomains: [String]
        var generation: UInt64

        var allKnownHosts: [String] {
            var hosts: [String] = []
            func appendUnique(_ h: String) {
                if !hosts.contains(h) { hosts.append(h) }
            }
            appendUnique(activeHost)
            for item in officialDomains { appendUnique(item.host) }
            for custom in customDomains { appendUnique(custom) }
            return hosts
        }
    }

    private static let activeHostKey = "getav.site.activeHost"
    private static let selectionModeKey = "getav.site.selectionMode"
    private static let officialDomainsKey = "getav.site.officialDomains"
    private static let customDomainsKey = "getav.site.customDomains"
    private static let domainsKey = "getav.site.domains"

    private static let lock = OSAllocatedUnfairLock(initialState: loadInitialStorage())

    private static func loadInitialStorage() -> Storage {
        let defaults = UserDefaults.standard
        let decoder = JSONDecoder()
        let storedOfficial: [OfficialDomain] = defaults.data(forKey: officialDomainsKey)
            .flatMap { try? decoder.decode([OfficialDomain].self, from: $0) } ?? []
        let storedCustom: [String] = (defaults.stringArray(forKey: customDomainsKey) ?? [])
            .compactMap(normalizeHost)
        let storedMode = DomainSelectionMode.fromStored(defaults.string(forKey: selectionModeKey))
        let storedActive = defaults.string(forKey: activeHostKey).flatMap(normalizeHost)

        var official: [OfficialDomain] = []
        var seenOfficial: Set<String> = []
        for item in storedOfficial {
            guard let host = normalizeHost(item.host),
                  canonicalDomainRoot(host) != directoryPageHost,
                  seenOfficial.insert(host).inserted else { continue }
            official.append(OfficialDomain(host: host, label: String(item.label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))))
        }

        var custom: [String] = []
        for host in storedCustom where !custom.contains(host) {
            custom.append(host)
        }

        let active = storedActive ?? official.first?.host ?? custom.first ?? bootstrapHost
        return Storage(
            activeHost: active,
            selectionMode: storedMode,
            officialDomains: official,
            customDomains: custom,
            generation: 0
        )
    }

    private static func persistToDefaults(_ storage: Storage) {
        let defaults = UserDefaults.standard
        defaults.set(storage.activeHost, forKey: activeHostKey)
        defaults.set(storage.selectionMode.rawValue, forKey: selectionModeKey)
        defaults.set(storage.customDomains, forKey: customDomainsKey)
        defaults.set(storage.allKnownHosts, forKey: domainsKey)
        if let data = try? JSONEncoder().encode(storage.officialDomains) {
            defaults.set(data, forKey: officialDomainsKey)
        }
    }

    static var domains: [String] {
        lock.withLock(\.allKnownHosts)
    }

    static var activeHost: String {
        lock.withLock(\.activeHost)
    }

    static var selectionMode: DomainSelectionMode {
        lock.withLock(\.selectionMode)
    }

    static var selectionGeneration: UInt64 {
        lock.withLock(\.generation)
    }

    static var officialDomains: [OfficialDomain] {
        lock.withLock(\.officialDomains)
    }

    static var customDomains: [String] {
        lock.withLock(\.customDomains)
    }

    static var allowedHosts: [String] {
        lock.withLock(\.allKnownHosts)
    }

    static var home: URL {
        URL(string: "https://\(activeHost)/zh")!
    }

    static func normalizeHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let parts = URLComponents(string: candidate),
              parts.user == nil,
              parts.password == nil,
              parts.port == nil || parts.port == 443,
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let rawHost = parts.host?.lowercased(),
              !rawHost.isEmpty,
              rawHost.count <= 253 else { return nil }
        let host = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard (1...63).contains(label.count),
                  !label.hasPrefix("-"),
                  !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return nil
            }
        }
        guard let tld = labels.last, tld.count >= 2, tld.contains(where: \.isLetter) else { return nil }
        return host
    }

    static func parseOfficialDomains(_ rawEntries: [RawOfficialDomainEntry]) -> [OfficialDomain] {
        var result: [OfficialDomain] = []
        var seen: Set<String> = []
        for entry in rawEntries {
            let candidate = (entry.url?.isEmpty == false ? entry.url : entry.host) ?? ""
            guard let host = normalizeHost(candidate),
                  canonicalDomainRoot(host) != directoryPageHost,
                  seen.insert(host).inserted else { continue }
            let cleanLabel = String((entry.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
            result.append(OfficialDomain(host: host, label: cleanLabel))
        }
        return result
    }

    static func canonicalDomainRoot(_ domain: String) -> String {
        let lower = domain.lowercased()
        if lower.hasPrefix("www.") {
            let apex = String(lower.dropFirst(4))
            if apex.contains(".") { return apex }
        }
        return lower
    }

    static func matchesHost(_ url: URL, domain: String) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        let root = canonicalDomainRoot(domain)
        return host == root || host.endsWithDot(root)
    }

    /// 打开历史收藏或观看记录时，若链接仍指向旧域名，则自动替换为当前默认主站域名。
    static func rewritingToActiveHost(_ url: URL) -> URL {
        guard url.scheme?.lowercased() == "https",
              !matchesHost(url, domain: activeHost),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.host = activeHost
        return parts.url ?? url
    }

    static func allows(_ url: URL, extraAllowedHosts: [String] = []) -> Bool {
        guard url.scheme?.lowercased() == "https" else { return false }
        let hosts = allowedHosts + extraAllowedHosts
        return hosts.contains { matchesHost(url, domain: $0) }
    }

    static func isCloudflareURL(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        let path = url.path.lowercased()
        return host == "challenges.cloudflare.com" ||
            host.hasSuffix(".challenges.cloudflare.com") ||
            host == "cloudflare.com" ||
            host.hasSuffix(".cloudflare.com") ||
            path.contains("/cdn-cgi/challenge-platform/") ||
            path.contains("turnstile")
    }

    @discardableResult
    fileprivate static func selectManual(_ rawHost: String) -> Storage? {
        guard let host = normalizeHost(rawHost) else { return nil }
        let next = lock.withLock { storage -> Storage in
            let known = storage.officialDomains.contains { $0.host == host } ||
                storage.customDomains.contains(host) ||
                storage.activeHost == host
            if !known {
                storage.customDomains.append(host)
            }
            storage.activeHost = host
            storage.selectionMode = .manual
            storage.generation &+= 1
            return storage
        }
        persistToDefaults(next)
        return next
    }

    fileprivate static func enableAutoMode() -> (storage: Storage, generation: UInt64) {
        let next = lock.withLock { storage -> Storage in
            storage.generation &+= 1
            storage.selectionMode = .auto
            return storage
        }
        persistToDefaults(next)
        return (next, next.generation)
    }

    fileprivate static func updateOfficialDomains(_ rawEntries: [OfficialDomain]) -> Storage? {
        var normalized: [OfficialDomain] = []
        var seen: Set<String> = []
        for item in rawEntries {
            guard let host = normalizeHost(item.host),
                  canonicalDomainRoot(host) != directoryPageHost,
                  seen.insert(host).inserted else { continue }
            let cleanLabel = String(item.label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
            normalized.append(OfficialDomain(host: host, label: cleanLabel))
        }
        guard !normalized.isEmpty else { return nil }
        let finalOfficial = normalized
        let next = lock.withLock { storage -> Storage in
            storage.officialDomains = finalOfficial
            return storage
        }
        persistToDefaults(next)
        return next
    }

    fileprivate static func applyAutoSelectedHost(_ rawHost: String, expectedGeneration: UInt64) -> (applied: Bool, storage: Storage) {
        guard let host = normalizeHost(rawHost) else {
            return (false, lock.withLock { $0 })
        }
        let outcome = lock.withLock { storage -> (Bool, Storage) in
            guard storage.selectionMode == .auto, storage.generation == expectedGeneration else {
                return (false, storage)
            }
            if storage.activeHost == host {
                return (true, storage)
            }
            storage.activeHost = host
            return (true, storage)
        }
        if outcome.0 {
            persistToDefaults(outcome.1)
        }
        return outcome
    }

    fileprivate static func addCustomDomain(_ raw: String) -> (result: DomainAddResult, storage: Storage) {
        guard let host = normalizeHost(raw) else {
            return (.invalid, lock.withLock { $0 })
        }
        let outcome = lock.withLock { storage -> (DomainAddResult, Storage) in
            if storage.customDomains.contains(host) {
                return (.duplicate(host), storage)
            }
            storage.customDomains.append(host)
            return (.added(host), storage)
        }
        if case .added = outcome.0 {
            persistToDefaults(outcome.1)
        }
        return outcome
    }

    fileprivate static func removeCustomDomain(_ rawHost: String) -> (result: DomainRemoveResult, storage: Storage) {
        guard let host = normalizeHost(rawHost) else {
            return (.notFound, lock.withLock { $0 })
        }
        let outcome = lock.withLock { storage -> (DomainRemoveResult, Storage) in
            guard let index = storage.customDomains.firstIndex(of: host) else {
                return (.notFound, storage)
            }
            let inOfficial = storage.officialDomains.contains { $0.host == host }
            if storage.activeHost == host && storage.selectionMode == .manual && !inOfficial {
                return (.blockedActiveManual, storage)
            }
            storage.customDomains.remove(at: index)
            if storage.activeHost == host && !inOfficial {
                storage.activeHost = storage.officialDomains.first?.host
                    ?? storage.customDomains.first
                    ?? bootstrapHost
            }
            return (.removed, storage)
        }
        if outcome.0 == .removed {
            persistToDefaults(outcome.1)
        }
        return outcome
    }
}

private extension String {
    func endsWithDot(_ root: String) -> Bool {
        hasSuffix("." + root)
    }
}

/// 主站域名配置状态（支持自动测速选址、手动锁定、动态官方地址列表与自定义地址增删）。
@MainActor
final class SiteSettings: ObservableObject {
    static let shared = SiteSettings()

    @Published private(set) var activeHost: String
    @Published private(set) var selectionMode: DomainSelectionMode
    @Published private(set) var officialDomains: [OfficialDomain]
    @Published private(set) var customDomains: [String]
    @Published private(set) var domains: [String]

    private init() {
        self.activeHost = Site.activeHost
        self.selectionMode = Site.selectionMode
        self.officialDomains = Site.officialDomains
        self.customDomains = Site.customDomains
        self.domains = Site.domains
    }

    private func sync(from storage: Site.Storage) {
        if activeHost != storage.activeHost { activeHost = storage.activeHost }
        if selectionMode != storage.selectionMode { selectionMode = storage.selectionMode }
        if officialDomains != storage.officialDomains { officialDomains = storage.officialDomains }
        if customDomains != storage.customDomains { customDomains = storage.customDomains }
        let known = storage.allKnownHosts
        if domains != known { domains = known }
    }

    @discardableResult
    func selectManual(_ host: String) -> Bool {
        guard let next = Site.selectManual(host) else { return false }
        sync(from: next)
        return true
    }

    @discardableResult
    func enableAutoMode() -> UInt64 {
        let outcome = Site.enableAutoMode()
        sync(from: outcome.storage)
        return outcome.generation
    }

    @discardableResult
    func updateOfficialDomains(_ domains: [OfficialDomain]) -> [OfficialDomain] {
        guard let next = Site.updateOfficialDomains(domains) else { return officialDomains }
        sync(from: next)
        return next.officialDomains
    }

    @discardableResult
    func applyAutoSelectedHost(_ host: String, expectedGeneration: UInt64) -> Bool {
        let outcome = Site.applyAutoSelectedHost(host, expectedGeneration: expectedGeneration)
        if outcome.applied {
            sync(from: outcome.storage)
        }
        return outcome.applied
    }

    @discardableResult
    func addCustom(_ raw: String) -> DomainAddResult {
        let outcome = Site.addCustomDomain(raw)
        if case .added = outcome.result {
            sync(from: outcome.storage)
        }
        return outcome.result
    }

    @discardableResult
    func removeCustom(_ host: String) -> DomainRemoveResult {
        let outcome = Site.removeCustomDomain(host)
        if outcome.result == .removed {
            sync(from: outcome.storage)
        }
        return outcome.result
    }
}

/// 为抓取数据的隐藏 WKWebView 屏蔽非必要子资源（图片、字体、媒体、弹窗），避免与原生图片管线重复下载。
@MainActor
final class CatalogContentRules {
    enum Profile: String {
        case catalog = "getav.rules.catalog.v1"
        case detail = "getav.rules.detail.v1"

        var ruleJSON: String {
            switch self {
            case .catalog:
                return """
                [
                  {
                    "trigger": {
                      "url-filter": ".*",
                      "resource-type": ["image", "media", "font", "popup"],
                      "unless-domain": ["*challenges.cloudflare.com", "*cloudflare.com", "localhost"]
                    },
                    "action": { "type": "block" }
                  }
                ]
                """
            case .detail:
                return """
                [
                  {
                    "trigger": {
                      "url-filter": ".*",
                      "resource-type": ["image", "font", "popup"],
                      "unless-domain": ["*challenges.cloudflare.com", "*cloudflare.com", "localhost"]
                    },
                    "action": { "type": "block" }
                  }
                ]
                """
            }
        }
    }

    static let shared = CatalogContentRules()
    private var compiled: [Profile: WKContentRuleList] = [:]
    private var compiling: [Profile: Task<WKContentRuleList?, Never>] = [:]

    func warmUp() {
        Task {
            _ = await ruleList(for: .catalog)
            _ = await ruleList(for: .detail)
        }
    }

    func cachedRuleList(for profile: Profile) -> WKContentRuleList? {
        compiled[profile]
    }

    func ruleList(for profile: Profile) async -> WKContentRuleList? {
        if let list = compiled[profile] { return list }
        if let task = compiling[profile] { return await task.value }
        let task = Task<WKContentRuleList?, Never> {
            let store = WKContentRuleListStore.default()
            let existing: WKContentRuleList? = await withCheckedContinuation { continuation in
                store?.lookUpContentRuleList(forIdentifier: profile.rawValue) { list, _ in
                    continuation.resume(returning: list)
                }
            }
            if let existing { return existing }
            return await withCheckedContinuation { continuation in
                store?.compileContentRuleList(
                    forIdentifier: profile.rawValue,
                    encodedContentRuleList: profile.ruleJSON
                ) { list, _ in
                    continuation.resume(returning: list)
                }
            }
        }
        compiling[profile] = task
        let list = await task.value
        compiling[profile] = nil
        if let list { compiled[profile] = list }
        return list
    }

    func apply(_ profile: Profile, to controller: WKUserContentController) async {
        guard let list = await ruleList(for: profile) else { return }
        controller.removeAllContentRuleLists()
        controller.add(list)
    }

    func remove(from controller: WKUserContentController) {
        controller.removeAllContentRuleLists()
    }
}

/// 复用首页或当前页已通过验证的 WKWebView 同源会话，以轻量 fetch 抓取 HTML/JSON。
@MainActor
final class SiteFetcher {
    struct Result: Sendable {
        let raw: String
        let finalURL: URL
    }

    enum JSONFetchOutcome: Sendable {
        case data(Data)
        case needsWebSession(String)
        case ipBanned(String)
        case httpError(Int)
        case failed(String)
    }

    static let shared = SiteFetcher()
    private weak var anchorWebView: WKWebView?

    func register(anchor webView: WKWebView) {
        anchorWebView = webView
    }

    func registerIfNeeded(anchor webView: WKWebView) {
        if anchorWebView == nil {
            anchorWebView = webView
        }
    }

    func unregister(anchor webView: WKWebView) {
        if anchorWebView === webView { anchorWebView = nil }
    }

    func clearAnchor() {
        anchorWebView = nil
    }

    var isAvailable: Bool {
        guard let webView = anchorWebView, let current = webView.url, Site.allows(current) else { return false }
        return true
    }

    /// 仅通过已建立的同源 WKWebView 执行 JSON 请求；兼容跨镜像域名相对路径，并透出真实错误原因。
    func fetchJSON(url: URL, preferredWebView: WKWebView? = nil, timeoutSeconds: TimeInterval = 12) async -> JSONFetchOutcome {
        guard Site.allows(url) else { return .failed("不支持的请求地址") }

        var candidates: [WKWebView] = []
        if let preferredWebView {
            candidates.append(preferredWebView)
        }
        if let anchorWebView, !candidates.contains(where: { $0 === anchorWebView }) {
            candidates.append(anchorWebView)
        }

        let timeoutMs = Int(timeoutSeconds * 1000)
        var bestOutcome: JSONFetchOutcome?

        for webView in candidates {
            guard let fetchTarget = sameOriginFetchTarget(for: url, on: webView) else { continue }
            // 若页面仍处于首屏加载阶段（interactive），短暂等待加载完成以免抢跑 Cloudflare JS Cookie
            if webView.isLoading {
                for _ in 0..<10 where webView.isLoading {
                    try? await Task.sleep(for: .milliseconds(150))
                    if Task.isCancelled { return .failed("请求已取消") }
                }
            }
            let outcome = await fetchJSONViaWebView(webView: webView, target: fetchTarget, timeoutMs: timeoutMs)
            switch outcome {
            case .data, .ipBanned, .httpError:
                return outcome
            case .failed(let message):
                // 网络超时不再用次选 WebView 重复等待一轮，避免把超时拉长到两倍
                if message.contains("超时") {
                    return outcome
                }
                bestOutcome = outcome
            case .needsWebSession:
                // 不让次选 WebView 的会话缺失覆盖主 WebView 的真实网络错误
                if case .failed = bestOutcome {
                    continue
                }
                bestOutcome = outcome
            }
        }

        return bestOutcome ?? .needsWebSession("尚未建立站点会话")
    }

    private func sameOriginFetchTarget(for url: URL, on webView: WKWebView) -> String? {
        guard let originURL = webView.url,
              Site.allows(originURL),
              originURL.scheme?.lowercased() == "https",
              let originHost = originURL.host?.lowercased(),
              let targetHost = url.host?.lowercased() else {
            return nil
        }
        if originHost == targetHost && originURL.port == url.port {
            return url.absoluteString
        }
        // 只要当前 WebView 已处于任意合法的 GetAV 镜像站点，直接走同源相对路径请求 /api/stars，避免域名跳转触发跨域失败
        let path = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return path
    }

    private func fetchJSONViaWebView(webView: WKWebView, target: String, timeoutMs: Int) async -> JSONFetchOutcome {
        let script = """
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), timeoutMs);
        try {
            const response = await fetch(targetURL, {
                credentials: 'include',
                redirect: 'follow',
                cache: 'default',
                headers: { 'Accept': 'application/json' },
                signal: controller.signal
            });
            const contentType = (response.headers.get('content-type') || '').toLowerCase();
            const body = await response.text();
            return { status: response.status, contentType: contentType, body: body };
        } catch (err) {
            const name = err && err.name ? String(err.name) : '';
            const msg = err && err.message ? String(err.message) : String(err || 'fetch_failed');
            return { error: name === 'AbortError' ? 'timeout' : msg };
        } finally {
            clearTimeout(timer);
        }
        """

        do {
            let value = try await webView.callAsyncJavaScript(
                script,
                arguments: ["targetURL": target, "timeoutMs": max(4000, timeoutMs)],
                in: nil,
                contentWorld: .defaultClient
            )
            guard let dict = value as? [String: Any] else {
                return .failed("站点接口返回空结果")
            }
            if let errorMsg = dict["error"] as? String {
                if errorMsg == "timeout" {
                    return .failed("请求超时，请检查网络后重试")
                }
                return .failed("网络请求失败（\(errorMsg)）")
            }
            let status = (dict["status"] as? NSNumber)?.intValue ?? 0
            let contentType = (dict["contentType"] as? String ?? "").lowercased()
            let body = dict["body"] as? String ?? ""
            return Self.classifyJSONResponse(status: status, contentType: contentType, data: Data(body.utf8))
        } catch {
            if webView.url == nil {
                return .needsWebSession("页面会话已重置")
            }
            return .failed("请求异常：\(error.localizedDescription)")
        }
    }

    nonisolated static func containsIPBanSignal(_ text: String) -> Bool {
        text.contains("IP_BANNED") ||
            text.contains("访问已被临时封禁") ||
            text.contains("訪問已被臨時封禁") ||
            text.contains("directory_scrape_burst")
    }

    nonisolated static func classifyJSONResponse(status: Int, contentType: String, data: Data) -> JSONFetchOutcome {
        let preview = String(decoding: data.prefix(16_384), as: UTF8.self)
        if status == 429 || containsIPBanSignal(preview) {
            return .ipBanned("当前 IP 已被站点临时限制，请切换网络或代理节点后重试")
        }
        if (200..<300).contains(status) {
            if contentType.contains("json") {
                return .data(data)
            }
            let prefix = preview.trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.hasPrefix("{") || prefix.hasPrefix("[") {
                return .data(data)
            }
            if contentType.contains("html") || prefix.lowercased().hasPrefix("<!doctype") || prefix.lowercased().hasPrefix("<html") {
                return .needsWebSession("返回 HTML 验证页")
            }
            return .failed("接口返回非 JSON 数据")
        }
        if status == 403 || status == 503 {
            return .needsWebSession("HTTP \(status)")
        }
        if contentType.contains("html") {
            return .needsWebSession("HTTP \(status) HTML")
        }
        return .httpError(status)
    }

    func fetchAndExtract(url: URL, mode: String) async -> Result? {
        guard let webView = anchorWebView,
              Site.allows(url),
              let fetchTarget = sameOriginFetchTarget(for: url, on: webView) else { return nil }

        let script = """
        if (typeof window.__missavExtract !== 'function') return null;
        const controller = new AbortController();
        const timer = setTimeout(() => controller.abort(), 10000);
        try {
            const response = await fetch(targetURL, {
                credentials: 'include',
                redirect: 'follow',
                cache: 'no-cache',
                signal: controller.signal
            });
            const finalURL = response.url || new URL(targetURL, location.origin).href;
            const body = await response.text();
            if (response.status === 429 || /IP_BANNED|访问已被临时封禁|訪問已被臨時封禁|directory_scrape_burst/i.test(body.slice(0, 16384))) {
                return { raw: JSON.stringify({ films: [], ipBanned: true }), url: finalURL };
            }
            if (!response.ok) return null;
            const contentType = (response.headers.get('content-type') || '').toLowerCase();
            if (!contentType.includes('html')) return null;
            if (!body || body.length < 128) return null;
            const doc = new DOMParser().parseFromString(body, 'text/html');
            const raw = window.__missavExtract(mode, doc, finalURL, allowedHosts);
            return { raw: raw, url: finalURL };
        } catch {
            return null;
        } finally {
            clearTimeout(timer);
        }
        """

        do {
            let value = try await webView.callAsyncJavaScript(
                script,
                arguments: ["targetURL": fetchTarget, "mode": mode, "allowedHosts": Site.allowedHosts],
                in: nil,
                contentWorld: .defaultClient
            )
            guard let dict = value as? [String: String],
                  let raw = dict["raw"],
                  let finalString = dict["url"],
                  let finalURL = URL(string: finalString),
                  Site.allows(finalURL) else { return nil }
            return Result(raw: raw, finalURL: finalURL)
        } catch {
            return nil
        }
    }
}

/// 弱引用桥接 WKScriptMessageHandler，避免 WKUserContentController 强持有 Session 导致内存泄漏。
@MainActor
final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(userContentController, didReceive: message)
    }
}

struct SiteView: UIViewRepresentable {
    let webView: WKWebView
    /// 可选视口裁切区域：保持 WKWebView 内部完整移动端/平板视口不变，仅在外层容器裁切并平移露出目标验证控件。
    var cropRect: CGRect? = nil

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.clipsToBounds = true
        attach(webView, to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        container.clipsToBounds = true
        attach(webView, to: container)
    }

    static func dismantleUIView(_ container: UIView, coordinator: ()) {
        for subview in container.subviews where subview is WKWebView {
            subview.removeFromSuperview()
        }
    }

    private func attach(_ webView: WKWebView, to container: UIView) {
        if webView.superview !== container {
            webView.removeFromSuperview()
            webView.translatesAutoresizingMaskIntoConstraints = true
            container.addSubview(webView)
        }
        if let cropRect {
            webView.autoresizingMask = []
            webView.scrollView.isScrollEnabled = false
            webView.scrollView.contentOffset = .zero
            let baseWidth = webView.bounds.width > 200 ? webView.bounds.width : 390
            let baseHeight = webView.bounds.height > 300 ? webView.bounds.height : 780
            let viewportWidth = max(baseWidth, cropRect.maxX + 20)
            let viewportHeight = max(baseHeight, cropRect.maxY + 20)
            let targetFrame = CGRect(x: -cropRect.minX, y: -cropRect.minY, width: viewportWidth, height: viewportHeight)
            if webView.frame != targetFrame {
                webView.frame = targetFrame
            }
        } else {
            webView.scrollView.isScrollEnabled = true
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if webView.frame != container.bounds {
                webView.frame = container.bounds
            }
        }
    }
}

@MainActor
class WebSession: NSObject, WKNavigationDelegate {
    private var storage: WKWebView?
    private let autoplay: Bool
    private let extraAllowedHosts: [String]
    var entry: URL
    let ownsWebView: Bool
    var onExternalMainFrameURL: ((URL) -> Bool)?
    private(set) var hasCommittedDocument = false
    private var navigation: WKNavigation?
    private let superseded = NSHashTable<WKNavigation>.weakObjects()

    var hasWebView: Bool { storage != nil }

    var webView: WKWebView {
        if let existing = storage { return existing }
        let created = makeWebView()
        storage = created
        configureWebView(created)
        return created
    }

    init(entry: URL, autoplay: Bool = false, lazy: Bool = false, extraAllowedHosts: [String] = []) {
        self.entry = entry
        self.autoplay = autoplay
        self.extraAllowedHosts = extraAllowedHosts
        self.ownsWebView = true
        super.init()
        if !lazy {
            _ = self.webView
        }
    }

    init(reusing existingWebView: WKWebView, entry: URL, extraAllowedHosts: [String] = []) {
        self.entry = entry
        self.autoplay = true
        self.extraAllowedHosts = extraAllowedHosts
        self.ownsWebView = false
        self.storage = existingWebView
        self.hasCommittedDocument = existingWebView.url != nil
        super.init()
        existingWebView.navigationDelegate = self
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        if autoplay { configuration.mediaTypesRequiringUserActionForPlayback = [] }
        let created = WKWebView(frame: .zero, configuration: configuration)
        created.navigationDelegate = self
        created.underPageBackgroundColor = .black
        return created
    }

    func configureWebView(_ webView: WKWebView) {}

    func attachNavigationDelegate() {
        storage?.navigationDelegate = self
    }

    func load(_ request: URLRequest) {
        if let navigation { superseded.add(navigation) }
        hasCommittedDocument = false
        navigation = webView.load(request)
    }

    /// 彻底卸载隐藏页面到 about:blank，立即终止网页端 hls.js / 广告拉流，避免与原生播放器抢带宽。
    func unloadToBlank() {
        guard ownsWebView, let webView = storage else { return }
        webView.stopLoading()
        if let navigation { superseded.add(navigation) }
        hasCommittedDocument = false
        if let blankNav = webView.loadHTMLString("", baseURL: nil) {
            superseded.add(blankNav)
        }
        navigation = nil
    }

    func open() { load(URLRequest(url: entry)) }
    func began() {}
    func committed() {}
    func loaded() {}
    func failed(_ description: String) {}

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        guard let navigation, !superseded.contains(navigation) else { return }
        if let previous = self.navigation, previous !== navigation { superseded.add(previous) }
        self.navigation = navigation
        hasCommittedDocument = false
        began()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        guard let navigation, navigation === self.navigation else { return }
        hasCommittedDocument = true
        committed()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation, navigation === self.navigation else { return }
        self.navigation = nil
        loaded()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { report(error, for: navigation) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { report(error, for: navigation) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        navigation = nil
        hasCommittedDocument = false
        failed("网页进程已退出，请重新载入。")
    }

    private func report(_ error: Error, for request: WKNavigation?) {
        guard let request, request === navigation else { return }
        navigation = nil
        let problem = error as NSError
        if (problem.domain == "WebKitErrorDomain" && problem.code == 102) ||
            (problem.domain == NSURLErrorDomain && problem.code == NSURLErrorCancelled) {
            interrupted()
        } else {
            navigationFailed(problem)
        }
    }

    func interrupted() {}
    func navigationFailed(_ error: NSError) { failed(error.localizedDescription) }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false else { return decisionHandler(.allow) }
        guard let url = action.request.url else { return decisionHandler(.cancel) }
        if url.absoluteString == "about:blank" {
            return decisionHandler(.allow)
        }
        if Site.isCloudflareURL(url) {
            return decisionHandler(.allow)
        }
        if !Site.allows(url, extraAllowedHosts: extraAllowedHosts) {
            if let handler = onExternalMainFrameURL, handler(url) {
                return decisionHandler(.cancel)
            }
            return decisionHandler(.cancel)
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            load(action.request)
        } else {
            decisionHandler(.allow)
        }
    }

    func evaluate(_ script: String) async throws -> Any? {
        try await webView.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }
}
