import Foundation
import WebKit

enum DomainProbeStatus: Sendable, Equatable {
    case available
    case unreachable
    case verificationRequired
    case rateLimited
    case invalidPage
}

struct DomainProbeResult: Sendable, Equatable {
    let host: String
    let status: DomainProbeStatus
    let latencyMs: Int?
}

enum DirectoryFetchResult: Sendable, Equatable {
    case success([OfficialDomain])
    case verificationRequired
    case failed
}

/// 负责并发检测 GetAV 动态官方域名的真实首页可访问性与延迟，并解析 getav.info 官方发布页。
enum DomainProbe {
    private static let probeTimeoutSeconds: TimeInterval = 8
    private static let defaultUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.timeoutIntervalForRequest = probeTimeoutSeconds
        config.timeoutIntervalForResource = probeTimeoutSeconds + 2
        return URLSession(configuration: config)
    }()

    private static let challengeMarkers = [
        "challenges.cloudflare.com",
        "/cdn-cgi/challenge-platform/",
        "id=\"challenge-stage\"",
        "id=\"challenge-running\"",
        "cf-turnstile",
        "just a moment",
        "verify you are human",
        "正在进行安全验证",
        "验证您是真人"
    ]

    private static let siteContentMarkers = [
        "/zh/videos/",
        "/videos/",
        "worldstatic.com",
        "getav",
        "/zh/stars",
        "/zh/genres",
        "/zh/latest"
    ]

    static func classifyHttpResponse(
        statusCode: Int,
        cfMitigatedHeader: String?,
        bodySample: String,
        elapsedMs: Int
    ) -> (DomainProbeStatus, Int?) {
        let banSample = String(bodySample.prefix(16_384))
        if statusCode == 429 || SiteFetcher.containsIPBanSignal(banSample) {
            return (.rateLimited, nil)
        }
        let lowerBody = bodySample.lowercased()
        let isCfHeader = cfMitigatedHeader?.localizedCaseInsensitiveContains("challenge") == true
        let hasChallengeMarker = challengeMarkers.contains { lowerBody.contains($0) }
        let hasSiteMarker = siteContentMarkers.contains { lowerBody.contains($0) }

        if isCfHeader || (hasChallengeMarker && !hasSiteMarker) {
            return (.verificationRequired, nil)
        }
        if (200..<300).contains(statusCode) {
            if hasSiteMarker {
                return (.available, max(1, elapsedMs))
            } else {
                return (.invalidPage, nil)
            }
        }
        return (.unreachable, nil)
    }

    /// 仅从 available 结果中选出延迟最低的域名；同延迟时保留官方发布顺序。
    static func selectFastestAvailable(
        officialOrder: [String],
        results: [String: DomainProbeResult]
    ) -> String? {
        var bestHost: String?
        var bestLatency = Int.max
        for host in officialOrder {
            guard let probe = results[host],
                  probe.status == .available,
                  let latency = probe.latencyMs else { continue }
            if latency < bestLatency {
                bestLatency = latency
                bestHost = host
            }
        }
        return bestHost
    }

    /// 仅解析发布页 HTML 中 `aria-label="Official domains"`（或对应官方域名容器）内部的 `<a>` 链接。
    static func parseOfficialDomainsFromHTML(_ html: String) -> [OfficialDomain] {
        guard !html.isEmpty else { return [] }
        let nsHTML = html as NSString
        let fullRange = NSRange(location: 0, length: nsHTML.length)
        guard let containerRegex = try? NSRegularExpression(
            pattern: #"<([a-zA-Z][a-zA-Z0-9]*)\b[^>]*aria-label\s*=\s*["']\s*(?:official\s+domains|官方域名|官方地址)\s*["'][^>]*>"#,
            options: [.caseInsensitive]
        ),
        let startMatch = containerRegex.firstMatch(in: html, range: fullRange) else {
            return []
        }

        let tagName = nsHTML.substring(with: startMatch.range(at: 1))
        let contentStart = startMatch.range.location + startMatch.range.length
        var contentEnd = nsHTML.length

        if let tagTokenRegex = try? NSRegularExpression(
            pattern: #"<(/?)\#(NSRegularExpression.escapedPattern(for: tagName))\b[^>]*>"#,
            options: [.caseInsensitive]
        ) {
            var depth = 1
            let searchRange = NSRange(location: contentStart, length: nsHTML.length - contentStart)
            for match in tagTokenRegex.matches(in: html, range: searchRange) {
                let rawTag = nsHTML.substring(with: match.range)
                let isClosing = nsHTML.substring(with: match.range(at: 1)) == "/"
                let isSelfClosing = !isClosing && rawTag.hasSuffix("/>")
                if isClosing {
                    depth -= 1
                    if depth == 0 {
                        contentEnd = match.range.location
                        break
                    }
                } else if !isSelfClosing {
                    depth += 1
                }
            }
        }

        guard contentEnd > contentStart else { return [] }
        let regionHTML = nsHTML.substring(with: NSRange(location: contentStart, length: contentEnd - contentStart))
        guard let anchorRegex = try? NSRegularExpression(
            pattern: #"<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return [] }

        let nsRegion = regionHTML as NSString
        let regionRange = NSRange(location: 0, length: nsRegion.length)
        var rawEntries: [RawOfficialDomainEntry] = []
        for match in anchorRegex.matches(in: regionHTML, range: regionRange) {
            let href = nsRegion.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawInner = nsRegion.substring(with: match.range(at: 2))
            let innerText = rawInner
                .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let label: String
            if innerText.contains("主站") || innerText.localizedCaseInsensitiveContains("primary") {
                label = "主站"
            } else if innerText.contains("备用") || innerText.contains("備用") || innerText.localizedCaseInsensitiveContains("backup") {
                label = "备用"
            } else {
                label = ""
            }
            rawEntries.append(RawOfficialDomainEntry(url: href, host: nil, label: label))
        }
        return Site.parseOfficialDomains(rawEntries)
    }

    static func classifyDirectoryResponse(
        statusCode: Int,
        cfMitigatedHeader: String?,
        bodySample: String
    ) -> DirectoryFetchResult {
        let isCfHeader = cfMitigatedHeader?.localizedCaseInsensitiveContains("challenge") == true
        let parsed = (200..<300).contains(statusCode) ? parseOfficialDomainsFromHTML(bodySample) : []
        if !parsed.isEmpty {
            return .success(parsed)
        }
        let lowerBody = bodySample.lowercased()
        let hasChallengeMarker = challengeMarkers.contains { lowerBody.contains($0) }
        if isCfHeader || hasChallengeMarker {
            return .verificationRequired
        }
        return .failed
    }

    private static func cookieHeader(for url: URL) async -> String? {
        let webCookies = await MainActor.run {
            WKWebsiteDataStore.default().httpCookieStore
        }.allCookies()
        guard let host = url.host?.lowercased() else { return nil }
        let urlPath = url.path.isEmpty ? "/" : url.path
        let now = Date()
        let matching = webCookies.filter { cookie in
            if let exp = cookie.expiresDate, exp <= now { return false }
            if cookie.isSecure && url.scheme?.lowercased() != "https" { return false }
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            let hostOK = host == domain || (cookie.domain.hasPrefix(".") && host.hasSuffix("." + domain))
            let prefix = cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/"
            let pathOK = urlPath == cookie.path || urlPath.hasPrefix(prefix)
            return hostOK && pathOK
        }
        guard !matching.isEmpty else { return nil }
        return HTTPCookie.requestHeaderFields(with: matching)["Cookie"]
    }

    static func probeHost(_ host: String) async -> DomainProbeResult {
        guard let normalized = Site.normalizeHost(host),
              let url = URL(string: "https://\(normalized)/zh") else {
            return DomainProbeResult(host: host, status: .unreachable, latencyMs: nil)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: probeTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let cookie = await cookieHeader(for: url) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        let started = ContinuousClock.now
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return DomainProbeResult(host: normalized, status: .unreachable, latencyMs: nil)
            }
            let elapsed = PerfLog.elapsedMs(since: started)
            let sampleData = data.prefix(64 * 1024)
            let sample = String(decoding: sampleData, as: UTF8.self)
            let (status, latency) = classifyHttpResponse(
                statusCode: http.statusCode,
                cfMitigatedHeader: http.value(forHTTPHeaderField: "cf-mitigated"),
                bodySample: sample,
                elapsedMs: elapsed
            )
            return DomainProbeResult(host: normalized, status: status, latencyMs: latency)
        } catch {
            return DomainProbeResult(host: normalized, status: .unreachable, latencyMs: nil)
        }
    }

    static func fetchOfficialDomainsDetailed() async -> DirectoryFetchResult {
        let url = Site.directoryPageURL
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: probeTimeoutSeconds)
        request.httpMethod = "GET"
        request.setValue(defaultUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let cookie = await cookieHeader(for: url) {
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .failed }
            let sampleData = data.prefix(128 * 1024)
            let sample = String(decoding: sampleData, as: UTF8.self)
            return classifyDirectoryResponse(
                statusCode: http.statusCode,
                cfMitigatedHeader: http.value(forHTTPHeaderField: "cf-mitigated"),
                bodySample: sample
            )
        } catch {
            return .failed
        }
    }

    static func fetchOfficialDomainsFromDirectory() async -> [OfficialDomain] {
        if case .success(let domains) = await fetchOfficialDomainsDetailed() {
            return domains
        }
        return []
    }
}

/// 全局应用级动态官方域名测速协调器：取消竞态、手动锁定、自动选出最快官方地址。
@MainActor
final class DomainAutoSelector: ObservableObject {
    static let shared = DomainAutoSelector()

    @Published private(set) var probeResults: [String: DomainProbeResult] = [:]
    @Published private(set) var isProbing = false
    @Published private(set) var notice: String?

    private var activeTask: Task<Void, Never>?
    private var probeToken: UInt64 = 0

    private init() {}

    @discardableResult
    func selectManual(_ host: String) -> Bool {
        cancelProbing()
        notice = nil
        return SiteSettings.shared.selectManual(host)
    }

    func cancelProbing() {
        probeToken &+= 1
        activeTask?.cancel()
        activeTask = nil
        isProbing = false
    }

    func enableAutoAndProbe(canApplyNow: @escaping @MainActor () -> Bool = { true }) {
        let gen = SiteSettings.shared.enableAutoMode()
        notice = nil
        let hosts = probeTargetHosts()
        guard !hosts.isEmpty else { return }
        launchProbe(hosts: hosts, generation: gen, allowAutoSwitch: true, canApplyNow: canApplyNow)
    }

    func onOfficialDomainsUpdated(
        _ domains: [OfficialDomain],
        canApplyNow: @escaping @MainActor () -> Bool = { true }
    ) {
        let updated = SiteSettings.shared.updateOfficialDomains(domains)
        guard !updated.isEmpty else { return }
        let isAuto = Site.selectionMode == .auto
        let gen = Site.selectionGeneration
        launchProbe(
            hosts: updated.map(\.host),
            generation: gen,
            allowAutoSwitch: isAuto,
            canApplyNow: canApplyNow
        )
    }

    func reprobeNow(canApplyNow: @escaping @MainActor () -> Bool = { true }) {
        let hosts = probeTargetHosts()
        guard !hosts.isEmpty else {
            notice = "请先从官方发布页刷新地址。"
            return
        }
        let isAuto = Site.selectionMode == .auto
        let gen = Site.selectionGeneration
        launchProbe(hosts: hosts, generation: gen, allowAutoSwitch: isAuto, canApplyNow: canApplyNow)
    }

    func probeAtStartupIfAuto(canApplyNow: @escaping @MainActor () -> Bool) {
        guard Site.selectionMode == .auto else { return }
        let gen = Site.selectionGeneration
        let cachedOfficial = Site.officialDomains.map(\.host)
        if !cachedOfficial.isEmpty {
            launchProbe(hosts: cachedOfficial, generation: gen, allowAutoSwitch: true, canApplyNow: canApplyNow)
            return
        }
        probeToken &+= 1
        let token = probeToken
        let previousTask = activeTask
        previousTask?.cancel()
        probeResults.removeAll()
        isProbing = true
        notice = nil
        activeTask = Task { [weak self] in
            defer {
                if let self, self.probeToken == token {
                    self.isProbing = false
                }
            }
            _ = await previousTask?.value
            guard let self, !Task.isCancelled, self.probeToken == token else { return }
            let fetched = await DomainProbe.fetchOfficialDomainsFromDirectory()
            guard !Task.isCancelled, self.probeToken == token, !fetched.isEmpty else { return }
            let updated = SiteSettings.shared.updateOfficialDomains(fetched)
            guard !updated.isEmpty, Site.selectionMode == .auto, Site.selectionGeneration == gen else { return }
            await self.runProbeAndMaybeApply(
                hosts: updated.map(\.host),
                generation: gen,
                token: token,
                allowAutoSwitch: true,
                canApplyNow: canApplyNow
            )
        }
    }

    private func probeTargetHosts() -> [String] {
        let official = Site.officialDomains.map(\.host)
        return official.isEmpty ? Site.domains : official
    }

    private func launchProbe(
        hosts: [String],
        generation: UInt64,
        allowAutoSwitch: Bool,
        canApplyNow: @escaping @MainActor () -> Bool
    ) {
        probeToken &+= 1
        let token = probeToken
        let previousTask = activeTask
        previousTask?.cancel()
        probeResults.removeAll()
        isProbing = true
        notice = nil
        activeTask = Task { [weak self] in
            defer {
                if let self, self.probeToken == token {
                    self.isProbing = false
                }
            }
            // 等待前一轮测速彻底结束后再开始新一轮，确保并发峰值严格为 1
            _ = await previousTask?.value
            guard let self, !Task.isCancelled, self.probeToken == token else { return }
            await self.runProbeAndMaybeApply(
                hosts: hosts,
                generation: generation,
                token: token,
                allowAutoSwitch: allowAutoSwitch,
                canApplyNow: canApplyNow
            )
        }
    }

    private func runProbeAndMaybeApply(
        hosts: [String],
        generation: UInt64,
        token: UInt64,
        allowAutoSwitch: Bool,
        canApplyNow: @escaping @MainActor () -> Bool
    ) async {
        var resultsMap: [String: DomainProbeResult] = [:]
        var hitRateLimit = false

        // 严格串行逐个测速，遇到 429 / IP 封禁立刻停测且禁止自动切换域名刷新首页
        for host in hosts {
            guard !Task.isCancelled, probeToken == token else { return }
            let res = await DomainProbe.probeHost(host)
            guard !Task.isCancelled, probeToken == token else { return }
            resultsMap[res.host] = res
            probeResults[res.host] = res
            if res.status == .rateLimited {
                hitRateLimit = true
                break
            }
        }
        guard !Task.isCancelled, probeToken == token else { return }

        if hitRateLimit {
            notice = "当前 IP 访问受限，已停止继续测速，请切换网络或代理节点后重试。"
            return
        }

        if let best = DomainProbe.selectFastestAvailable(officialOrder: hosts, results: resultsMap) {
            if allowAutoSwitch && canApplyNow() {
                SiteSettings.shared.applyAutoSelectedHost(best, expectedGeneration: generation)
            }
        } else {
            let anyNeedVerify = resultsMap.values.contains { $0.status == .verificationRequired }
            notice = anyNeedVerify
                ? "部分官方地址需要人机验证，可手动选择后完成验证，或添加自定义地址。"
                : "当前网络下暂未检测到可直接访问的官方地址，请重试或添加自定义地址。"
        }
    }
}
