import Darwin
import Foundation
import Network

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

    func request(_ resource: URL, method: String, range: String?, allowGzip: Bool = false) -> URLRequest {
        var request = URLRequest(url: resource)
        request.httpMethod = method
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if !allowGzip {
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }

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

/// AVPlayer reads HTTP resources from a loopback / private-LAN listener when the CDN needs
/// the page's request context or when AirPlay casts to a receiver on the same LAN.
final class MediaSessionRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private final class Transfer {
        let peer: NWConnection
        let remote: URL
        let isHead: Bool
        let host: String
        let cacheable: Bool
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
        var response: HTTPURLResponse?
        var data = Data()
        var waiters: [NWConnection] = []
        var aborted = false

        init(remote: URL) {
            self.remote = remote
        }
    }

    private static let maxCacheBytes = 32 * 1024 * 1024
    private static let maxCachedSegmentBytes = 12 * 1024 * 1024
    private static let maxWaiterSegmentBytes = 24 * 1024 * 1024
    private static let prefetchAheadCount = 3

    private let source: FilmSource
    private let queue = DispatchQueue(label: "getav.media-session")
    private let token = UUID().uuidString
    private var syntheticMasterRoute: String { "/\(token)/master.m3u8" }
    private var listener: NWListener?
    private var session: URLSession?
    private var starting: CheckedContinuation<URL, Error>?
    private var preferLANStart = false
    private var routes: [String: URL] = [:]
    private var names: [URL: String] = [:]
    private var playlists: Set<URL>
    private var peers: [ObjectIdentifier: NWConnection] = [:]
    private var transfers: [Int: Transfer] = [:]
    private var peerTasks: [ObjectIdentifier: URLSessionTask] = [:]
    private var segmentLists: [URL: [URL]] = [:]
    private var segmentIndex: [URL: (playlist: URL, index: Int)] = [:]
    private var cachedSegments: [URL: CachedSegment] = [:]
    private var cacheOrder: [URL] = []
    private var cacheBytes = 0
    private var prefetchByURL: [URL: (task: URLSessionDataTask, transfer: PrefetchTransfer)] = [:]
    private var prefetchByTaskID: [Int: PrefetchTransfer] = [:]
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

    init(source: FilmSource) {
        self.source = source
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
                    self.starting = reply
                    self.preferLANStart = preferLAN
                    let config = URLSessionConfiguration.ephemeral
                    config.urlCache = nil
                    config.httpMaximumConnectionsPerHost = 12
                    config.timeoutIntervalForRequest = 30
                    for cookie in self.webCookies { config.httpCookieStorage?.setCookie(cookie) }
                    let callbacks = OperationQueue()
                    callbacks.maxConcurrentOperationCount = 1
                    callbacks.underlyingQueue = self.queue
                    self.session = URLSession(configuration: config, delegate: self, delegateQueue: callbacks)
                    listener.stateUpdateHandler = { [weak self] state in self?.listenerChanged(state) }
                    listener.newConnectionHandler = { [weak self] peer in self?.accept(peer) }
                    listener.start(queue: self.queue)
                } catch { reply.resume(throwing: error) }
            }
        }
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
            let previous = self.webCookies
            self.webCookies = fresh
            guard let jar = self.session?.configuration.httpCookieStorage else { return }
            func sameKey(_ a: HTTPCookie, _ b: HTTPCookie) -> Bool {
                a.domain == b.domain && a.path == b.path && a.name == b.name
            }
            for old in previous where !fresh.contains(where: { sameKey($0, old) }) {
                if let stored = jar.cookies?.first(where: { sameKey($0, old) }), stored.value == old.value {
                    jar.deleteCookie(stored)
                }
            }
            for cookie in fresh {
                let old = previous.first { sameKey($0, cookie) }
                if old?.value != cookie.value || old?.expiresDate != cookie.expiresDate { jar.setCookie(cookie) }
            }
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
            self.starting?.resume(throwing: CancellationError())
            self.starting = nil
            self.listener?.cancel()
            for entry in self.prefetchByURL.values {
                entry.task.cancel()
            }
            self.prefetchByURL.removeAll()
            self.prefetchByTaskID.removeAll()
            self.cachedSegments.removeAll()
            self.cacheOrder.removeAll()
            self.cacheBytes = 0
            self.segmentLists.removeAll()
            self.segmentIndex.removeAll()
            self.session?.invalidateAndCancel()
            self.session = nil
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
                self?.peerTasks.removeValue(forKey: id)?.cancel()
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

        guard let remote = routes[rawTarget] ?? routes[pathTarget], let session else { return fail(peer, 404) }
        let isManifest = playlists.contains(remote) || remote.pathExtension.lowercased() == "m3u8"
        let range = isManifest ? nil : fields["range"]

        if !isManifest && method == "GET" && range == nil {
            if let cached = readCachedSegment(for: remote) {
                var responseFields = ["Content-Length": String(cached.data.count)]
                if let contentType = cached.contentType, !contentType.isEmpty {
                    responseFields["Content-Type"] = contentType
                }
                sendHeaders(peer, code: cached.statusCode, fields: responseFields)
                peer.send(content: cached.data, completion: .idempotent)
                finish(peer)
                schedulePrefetch(after: remote)
                return
            }
            if let inFlight = prefetchByURL[remote], !inFlight.transfer.aborted {
                inFlight.transfer.waiters.append(peer)
                schedulePrefetch(after: remote)
                return
            }
        }

        let request = source.request(remote, method: method, range: range, allowGzip: isManifest)
        let task = session.dataTask(with: request)
        let cacheable = !isManifest && method == "GET" && range == nil
        transfers[task.taskIdentifier] = Transfer(peer, remote: remote, isHead: method == "HEAD", host: requestHost, cacheable: cacheable)
        peerTasks[ObjectIdentifier(peer)] = task
        task.resume()

        if !isManifest && method == "GET" {
            schedulePrefetch(after: remote)
        }
    }

    private func detachPeerFromPrefetches(_ peer: NWConnection) {
        let targetID = ObjectIdentifier(peer)
        for entry in prefetchByURL.values {
            entry.transfer.waiters.removeAll { ObjectIdentifier($0) == targetID }
        }
    }

    private func readCachedSegment(for url: URL) -> CachedSegment? {
        guard let hit = cachedSegments[url] else { return nil }
        if let idx = cacheOrder.firstIndex(of: url) {
            cacheOrder.remove(at: idx)
            cacheOrder.append(url)
        }
        return hit
    }

    private func storeCachedSegment(_ segment: CachedSegment, for url: URL) {
        guard segment.data.count <= Self.maxCachedSegmentBytes else { return }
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

    private func schedulePrefetch(after current: URL) {
        guard let session,
              let location = segmentIndex[current],
              let list = segmentLists[location.playlist] else { return }
        let start = location.index + 1
        guard start < list.count else { return }
        let end = min(list.count, start + Self.prefetchAheadCount)
        let targetURLs = Array(list[start..<end])
        let keepSet = Set(targetURLs)

        // 拖拽跳进度后立即取消远离当前窗口且无等待者的旧预取，避免浪费带宽
        let staleURLs = prefetchByURL.compactMap { url, entry -> URL? in
            (!keepSet.contains(url) && entry.transfer.waiters.isEmpty) ? url : nil
        }
        for url in staleURLs {
            if let entry = prefetchByURL.removeValue(forKey: url) {
                entry.transfer.aborted = true
                entry.task.cancel()
            }
        }

        for nextURL in targetURLs {
            guard cachedSegments[nextURL] == nil,
                  prefetchByURL[nextURL] == nil,
                  source.permits(nextURL) else { continue }
            let req = source.request(nextURL, method: "GET", range: nil, allowGzip: false)
            let task = session.dataTask(with: req)
            let transfer = PrefetchTransfer(remote: nextURL)
            prefetchByURL[nextURL] = (task, transfer)
            prefetchByTaskID[task.taskIdentifier] = transfer
            task.resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let url = request.url, source.permits(url) else { return completionHandler(nil) }
        completionHandler(source.request(url, method: task.originalRequest?.httpMethod ?? "GET",
                                         range: task.originalRequest?.value(forHTTPHeaderField: "Range")))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        if let prefetch = prefetchByTaskID[dataTask.taskIdentifier] {
            guard let http = response as? HTTPURLResponse else {
                prefetch.aborted = true
                return completionHandler(.cancel)
            }
            prefetch.response = http
            guard (200..<300).contains(http.statusCode) else {
                prefetch.aborted = true
                if !prefetch.waiters.isEmpty || http.statusCode == 401 || http.statusCode == 403 {
                    lastFailure = (Date(), Failure(reason: "媒体资源请求返回 HTTP \(http.statusCode)", httpStatus: http.statusCode))
                }
                let code = (400..<600).contains(http.statusCode) ? http.statusCode : 502
                let waiters = prefetch.waiters
                prefetch.waiters.removeAll()
                for peer in waiters { fail(peer, code) }
                return completionHandler(.cancel)
            }
            return completionHandler(.allow)
        }

        guard let transfer = transfers[dataTask.taskIdentifier], let http = response as? HTTPURLResponse else {
            return completionHandler(.cancel)
        }
        transfer.response = http
        guard (200..<300).contains(http.statusCode) else {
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

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if let prefetch = prefetchByTaskID[dataTask.taskIdentifier] {
            let cap = prefetch.waiters.isEmpty ? Self.maxCachedSegmentBytes : Self.maxWaiterSegmentBytes
            if prefetch.data.count + data.count > cap {
                prefetch.aborted = true
                dataTask.cancel()
                return
            }
            prefetch.data.append(data)
            return
        }

        guard let transfer = transfers[dataTask.taskIdentifier], !transfer.isHead else { return }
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

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let prefetch = prefetchByTaskID.removeValue(forKey: task.taskIdentifier) {
            if let existing = prefetchByURL[prefetch.remote], existing.task === task {
                prefetchByURL.removeValue(forKey: prefetch.remote)
            }
            let waiters = prefetch.waiters
            prefetch.waiters.removeAll()
            if error == nil, !prefetch.aborted, let response = prefetch.response, (200..<300).contains(response.statusCode) {
                let contentType = response.value(forHTTPHeaderField: "Content-Type")
                let segment = CachedSegment(statusCode: response.statusCode, contentType: contentType, data: prefetch.data)
                storeCachedSegment(segment, for: prefetch.remote)
                var fields = ["Content-Length": String(segment.data.count)]
                if let contentType, !contentType.isEmpty { fields["Content-Type"] = contentType }
                for peer in waiters {
                    sendHeaders(peer, code: segment.statusCode, fields: fields)
                    peer.send(content: segment.data, completion: .idempotent)
                    finish(peer)
                }
            } else if !waiters.isEmpty {
                if let e = error as NSError?, !(e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled) {
                    lastFailure = (Date(), Failure(reason: "\(e.domain) \(e.code)"))
                }
                for peer in waiters { fail(peer, 502) }
            }
            return
        }

        guard let t = transfers.removeValue(forKey: task.taskIdentifier) else { return }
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
    }

    private func rewrite(_ text: String, base: URL, host: String) throws -> Data {
        var discoveredSegments: [URL] = []
        func address(_ value: String, playlist: Bool, recordSegment: Bool = false) throws -> String {
            guard !value.contains("{$"), let url = URL(string: value, relativeTo: base)?.absoluteURL else { throw URLError(.badURL) }
            if ["skd", "data"].contains(url.scheme) { return value }
            if playlist {
                playlists.insert(url)
            } else if recordSegment {
                discoveredSegments.append(url)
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
            if line.hasPrefix("#EXT-X-STREAM-INF:") { nextIsVariant = true }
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
            segmentLists[base] = discoveredSegments
            for (idx, segURL) in discoveredSegments.enumerated() {
                segmentIndex[segURL] = (playlist: base, index: idx)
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
