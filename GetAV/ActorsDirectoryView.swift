import Combine
import Foundation
import os
import SwiftUI
import UIKit
import WebKit

enum ActorGender: String, CaseIterable, Codable, Identifiable, Sendable {
    case female = "2"
    case male = "1"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .female: "女优"
        case .male: "男优"
        }
    }
}

enum ActorSortMode: String, CaseIterable, Identifiable, Sendable {
    case popular
    case movies
    case latest
    case alphabet

    var id: String { rawValue }

    var title: String {
        switch self {
        case .popular: "最热"
        case .movies: "作品最多"
        case .latest: "最新"
        case .alphabet: "A-Z"
        }
    }

    var apiSortValue: String {
        switch self {
        case .popular: "popular"
        case .movies: "movies"
        case .latest: "latest"
        case .alphabet: "popular"
        }
    }
}

enum ActorActiveFilter: String, CaseIterable, Codable, Identifiable, Sendable {
    case all = ""
    case threeMonths = "3m"
    case oneYear = "1y"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .threeMonths: "近3个月"
        case .oneYear: "近1年"
        }
    }
}

enum ActorAgeFilter: String, CaseIterable, Codable, Identifiable, Sendable {
    case all = ""
    case range18To24 = "18-24"
    case range25To29 = "25-29"
    case range30To34 = "30-34"
    case range35Plus = "35+"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .range18To24: "18-24岁"
        case .range25To29: "25-29岁"
        case .range30To34: "30-34岁"
        case .range35Plus: "35岁以上"
        }
    }

    var shortTitle: String {
        switch self {
        case .all: "全部"
        case .range18To24: "18-24"
        case .range25To29: "25-29"
        case .range30To34: "30-34"
        case .range35Plus: "35+"
        }
    }
}

enum ActorHeightFilter: String, CaseIterable, Codable, Identifiable, Sendable {
    case all = ""
    case short = "short"
    case medium = "medium"
    case tall = "tall"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .short: "<155cm"
        case .medium: "155-164cm"
        case .tall: "≥165cm"
        }
    }

    var shortTitle: String {
        switch self {
        case .all: "全部"
        case .short: "<155"
        case .medium: "155-164"
        case .tall: "≥165"
        }
    }
}

enum ActorBustFilter: String, CaseIterable, Codable, Identifiable, Sendable {
    case all = ""
    case small = "small"
    case medium = "medium"
    case large = "large"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .small: "<84cm"
        case .medium: "84-91cm"
        case .large: "≥92cm"
        }
    }

    var shortTitle: String {
        switch self {
        case .all: "全部"
        case .small: "<84"
        case .medium: "84-91"
        case .large: "≥92"
        }
    }
}

struct ActorFilterState: Equatable, Codable, Sendable {
    enum TagKind: String, Hashable, Sendable {
        case gender, active, age, height, bust
    }

    struct ActiveTag: Identifiable, Hashable, Sendable {
        let kind: TagKind
        let title: String
        var id: TagKind { kind }
    }

    var gender: ActorGender = .female
    var active: ActorActiveFilter = .all
    var age: ActorAgeFilter = .all
    var height: ActorHeightFilter = .all
    var bust: ActorBustFilter = .all

    var effectiveBust: ActorBustFilter {
        gender == .male ? .all : bust
    }

    var isDefault: Bool {
        gender == .female && active == .all && age == .all && height == .all && effectiveBust == .all
    }

    var activeCount: Int {
        activeTags.count
    }

    var activeTags: [ActiveTag] {
        var tags: [ActiveTag] = []
        if gender == .male {
            tags.append(ActiveTag(kind: .gender, title: gender.title))
        }
        if active != .all {
            tags.append(ActiveTag(kind: .active, title: active.title))
        }
        if age != .all {
            tags.append(ActiveTag(kind: .age, title: age.title))
        }
        if height != .all {
            tags.append(ActiveTag(kind: .height, title: height.title))
        }
        if effectiveBust != .all {
            tags.append(ActiveTag(kind: .bust, title: "胸围 " + effectiveBust.title))
        }
        return tags
    }

    mutating func clear(_ kind: TagKind) {
        switch kind {
        case .gender: gender = .female
        case .active: active = .all
        case .age: age = .all
        case .height: height = .all
        case .bust: bust = .all
        }
    }

    mutating func reset() {
        self = ActorFilterState()
    }

    var cacheKey: String {
        "\(gender.rawValue)|\(active.rawValue)|\(age.rawValue)|\(height.rawValue)|\(effectiveBust.rawValue)"
    }
}

/// 演员姓氏字母索引、排序与多形态搜索（中文、简繁互通、拼音全拼与首字母），线程安全可在后台计算。
enum ActorDirectoryIndex {
    struct Entry: Sendable {
        let letter: String
        let sortKey: String
        let compactPinyin: String
        let pinyinInitials: String
        let simplified: String
        let traditional: String
    }

    struct Section: Identifiable, Sendable {
        let letter: String
        let actors: [CatalogLink]
        var id: String { letter }
    }

    static let letters: [String] = [
        "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
        "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z", "#"
    ]

    private static let cacheLock = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])

    static func sectionAnchor(for letter: String) -> String {
        "actor-section-\(letter)"
    }

    static func isPureASCIIQuery(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let nonSpace = trimmed.filter { !$0.isWhitespace }
        guard !nonSpace.isEmpty else { return false }
        return nonSpace.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }

    static func entry(for name: String) -> Entry {
        if let cached = cacheLock.withLock({ $0[name] }) {
            return cached
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let mandarin = trimmed.applyingTransform(.mandarinToLatin, reverse: false) ?? trimmed
        let latin = mandarin.applyingTransform(.toLatin, reverse: false) ?? mandarin
        let stripped = (latin.applyingTransform(.stripDiacritics, reverse: false) ?? latin)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        let letter: String
        if let first = stripped.first, first >= "A", first <= "Z" {
            letter = String(first)
        } else {
            letter = "#"
        }
        let tokens = stripped
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        let compactPinyin = tokens.joined()
        let pinyinInitials = String(tokens.compactMap(\.first))
        let simplified = trimmed.applyingTransform(StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? trimmed
        let traditional = trimmed.applyingTransform(StringTransform(rawValue: "Hans-Hant"), reverse: false) ?? trimmed
        let computed = Entry(
            letter: letter,
            sortKey: stripped,
            compactPinyin: compactPinyin,
            pinyinInitials: pinyinInitials,
            simplified: simplified,
            traditional: traditional
        )
        cacheLock.withLock { storage in
            if storage.count >= 12000 {
                storage.removeAll(keepingCapacity: true)
            }
            storage[name] = computed
        }
        return computed
    }

    private struct PreparedQuery {
        let raw: String
        let simplified: String
        let traditional: String
        let ascii: String?

        init?(_ query: String) {
            let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !keyword.isEmpty else { return nil }
            self.raw = keyword
            self.simplified = keyword.applyingTransform(StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? keyword
            self.traditional = keyword.applyingTransform(StringTransform(rawValue: "Hans-Hant"), reverse: false) ?? keyword
            let compactNonSpaceCount = keyword.filter { !$0.isWhitespace }.count
            let asciiChars = String(keyword.uppercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
            self.ascii = (!asciiChars.isEmpty && asciiChars.count == compactNonSpaceCount) ? asciiChars : nil
        }
    }

    private static func matches(_ actor: CatalogLink, prepared: PreparedQuery) -> Bool {
        if actor.name.localizedCaseInsensitiveContains(prepared.raw) { return true }
        let info = entry(for: actor.name)
        if info.simplified.localizedCaseInsensitiveContains(prepared.simplified) ||
            info.traditional.localizedCaseInsensitiveContains(prepared.traditional) {
            return true
        }
        if let ascii = prepared.ascii {
            if ascii.count == 1 {
                return info.letter == ascii
            }
            if info.compactPinyin.contains(ascii) || info.pinyinInitials.contains(ascii) {
                return true
            }
        }
        return false
    }

    static func filter(_ actors: [CatalogLink], query: String) -> [CatalogLink] {
        guard let prepared = PreparedQuery(query) else { return actors }
        return actors.filter { matches($0, prepared: prepared) }
    }

    static func groupedSections(from actors: [CatalogLink]) -> [Section] {
        var buckets: [String: [CatalogLink]] = [:]
        for actor in actors {
            let letter = entry(for: actor.name).letter
            buckets[letter, default: []].append(actor)
        }
        return letters.compactMap { letter in
            guard let group = buckets[letter], !group.isEmpty else { return nil }
            let ordered = group.sorted { lhs, rhs in
                let l = entry(for: lhs.name)
                let r = entry(for: rhs.name)
                let keyOrder = l.sortKey.localizedCaseInsensitiveCompare(r.sortKey)
                if keyOrder != .orderedSame { return keyOrder == .orderedAscending }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return Section(letter: letter, actors: ordered)
        }
    }
}

/// 演员目录多视图持久化磁盘缓存（仅存 id、姓名与头像路径；支持按排序+筛选分键保存与增量合并）。
enum ActorDirectoryCache {
    struct Item: Codable, Equatable, Sendable {
        let id: String
        let name: String
        let avatar: String?
    }

    struct Entry: Codable, Sendable {
        let key: String
        let total: Int
        let totalPages: Int
        let loadedPages: Int
        let loadedPageNumbers: [Int]?
        let isComplete: Bool
        let lastCheckedAt: Date
        let savedAt: Date
        let items: [Item]

        var needsIncrementalCheck: Bool {
            Date().timeIntervalSince(lastCheckedAt) >= ActorDirectoryCache.incrementalCheckInterval
        }

        var resolvedLoadedPageSet: Set<Int> {
            if let explicit = loadedPageNumbers, !explicit.isEmpty {
                return Set(explicit)
            }
            if isComplete && totalPages > 0 {
                return Set(1...totalPages)
            }
            if loadedPages > 0 {
                return Set(1...loadedPages)
            }
            return []
        }

        func materializedActors(host: String) -> [CatalogLink] {
            items.compactMap { item in
                StarsAPIClient.catalogLink(id: item.id, name: item.name, avatarRaw: item.avatar, host: host)
            }
        }
    }

    private struct StoreFile: Codable, Sendable {
        var entries: [String: Entry]
    }

    struct MergeResult: Sendable {
        let items: [Item]
        let insertedCount: Int
        let updatedCount: Int
    }

    static let incrementalCheckInterval: TimeInterval = 12 * 60 * 60
    private static let maxEntries = 12
    private static var file: URL { URL.cachesDirectory.appending(path: "GetAVActorCache.json") }
    private static var legacyFile: URL { URL.cachesDirectory.appending(path: "GetAVActorIndex.json") }
    private static let ioQueue = DispatchQueue(label: "getav.actors.directory.cache", qos: .utility)
    private static let writeVersion = OSAllocatedUnfairLock(initialState: UInt64(0))
    private nonisolated(unsafe) static var cachedStore: StoreFile?

    private static func loadStoreOnQueue() -> StoreFile {
        if let cachedStore {
            return cachedStore
        }
        let decoded = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode(StoreFile.self, from: $0) }
            ?? StoreFile(entries: [:])
        cachedStore = decoded
        return decoded
    }

    /// 增量合并演员列表：保留所有本地已有演员，插入新演员并更新发生变化的姓名/头像。
    /// 当 `reorderIncomingFirst == true` 时，按服务端最新第 1 页顺序置顶，并把其余本地已有演员接在后面。
    static func merge(
        existing: [Item],
        incoming: [Item],
        prependNew: Bool,
        reorderIncomingFirst: Bool = false
    ) -> MergeResult {
        guard !incoming.isEmpty else {
            return MergeResult(items: existing, insertedCount: 0, updatedCount: 0)
        }
        guard !existing.isEmpty else {
            var seen = Set<String>()
            let unique = incoming.filter { seen.insert($0.id).inserted }
            return MergeResult(items: unique, insertedCount: unique.count, updatedCount: 0)
        }

        if reorderIncomingFirst {
            var existingByID: [String: Item] = [:]
            existingByID.reserveCapacity(existing.count)
            for old in existing where existingByID[old.id] == nil {
                existingByID[old.id] = old
            }

            var seenIncoming = Set<String>()
            seenIncoming.reserveCapacity(incoming.count)
            var head: [Item] = []
            head.reserveCapacity(incoming.count)
            var insertedCount = 0
            var updatedCount = 0

            for fresh in incoming where seenIncoming.insert(fresh.id).inserted {
                if let old = existingByID[fresh.id] {
                    let mergedName = fresh.name.isEmpty ? old.name : fresh.name
                    let mergedAvatar = (fresh.avatar?.isEmpty == false) ? fresh.avatar : old.avatar
                    let merged = Item(id: old.id, name: mergedName, avatar: mergedAvatar)
                    if merged != old {
                        updatedCount += 1
                    }
                    head.append(merged)
                } else {
                    insertedCount += 1
                    head.append(fresh)
                }
            }

            let tail = existing.filter { !seenIncoming.contains($0.id) }
            return MergeResult(items: head + tail, insertedCount: insertedCount, updatedCount: updatedCount)
        }

        var incomingByID: [String: Item] = [:]
        incomingByID.reserveCapacity(incoming.count)
        for item in incoming where incomingByID[item.id] == nil {
            incomingByID[item.id] = item
        }

        var existingIDs = Set<String>()
        existingIDs.reserveCapacity(existing.count)
        var updatedCount = 0
        var updatedExisting: [Item] = []
        updatedExisting.reserveCapacity(existing.count)

        for old in existing {
            existingIDs.insert(old.id)
            if let fresh = incomingByID[old.id] {
                let mergedName = fresh.name.isEmpty ? old.name : fresh.name
                let mergedAvatar = (fresh.avatar?.isEmpty == false) ? fresh.avatar : old.avatar
                let merged = Item(id: old.id, name: mergedName, avatar: mergedAvatar)
                if merged != old {
                    updatedCount += 1
                }
                updatedExisting.append(merged)
            } else {
                updatedExisting.append(old)
            }
        }

        var seenNew = Set<String>()
        let brandNew = incoming.filter { !existingIDs.contains($0.id) && seenNew.insert($0.id).inserted }
        let combined = prependNew ? (brandNew + updatedExisting) : (updatedExisting + brandNew)
        return MergeResult(items: combined, insertedCount: brandNew.count, updatedCount: updatedCount)
    }

    static func loadEntry(for key: String) async -> Entry? {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let store = loadStoreOnQueue()
                if let entry = store.entries[key], !entry.items.isEmpty {
                    continuation.resume(returning: entry)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    static func saveEntry(_ entry: Entry) {
        guard !entry.items.isEmpty else { return }
        let version = writeVersion.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        ioQueue.async {
            // 先更新串行队列内常驻字典，确保连续保存不同 key 时绝不丢写
            var store = loadStoreOnQueue()
            store.entries[entry.key] = entry
            if store.entries.count > maxEntries {
                let orderedKeys = store.entries.values
                    .sorted { $0.savedAt > $1.savedAt }
                    .prefix(maxEntries)
                    .map(\.key)
                let keep = Set(orderedKeys)
                store.entries = store.entries.filter { keep.contains($0.key) }
            }
            cachedStore = store
            // 若已有更新的保存任务排队，仅跳过本次冗余落盘，由队尾任务一次性将完整字典写盘
            guard writeVersion.withLock({ $0 == version }) else { return }
            guard let data = try? JSONEncoder().encode(store) else { return }
            guard writeVersion.withLock({ $0 == version }) else { return }
            try? data.write(to: file, options: .atomic)
        }
    }

    static func clear() {
        _ = writeVersion.withLock { value -> UInt64 in
            value &+= 1
            return value
        }
        ioQueue.async {
            cachedStore = StoreFile(entries: [:])
            try? FileManager.default.removeItem(at: file)
            try? FileManager.default.removeItem(at: legacyFile)
        }
    }

    static func fileSizeBytes() async -> Int64 {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let mainSize = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
                let legacySize = (try? FileManager.default.attributesOfItem(atPath: legacyFile.path)[.size] as? NSNumber)?.int64Value ?? 0
                continuation.resume(returning: mainSize + legacySize)
            }
        }
    }
}

/// GetAV `/api/stars` JSON 接口客户端。
enum StarsAPIClient {
    static let pageSize = 100
    static let assetOrigin = "https://static.worldstatic.com"

    struct ResponseEnvelope: Decodable, Sendable {
        let success: Bool?
        let data: Payload?
    }

    struct Payload: Decodable, Sendable {
        let stars: [StarRecord]
        let pagination: Pagination
    }

    struct StarRecord: Decodable, Sendable {
        let id: String
        let name: String
        let originalName: String?
        let avatar: String?
        let localAvatar: String?
    }

    struct Pagination: Decodable, Sendable {
        let page: Int
        let limit: Int
        let total: Int
        let totalPages: Int
    }

    struct PageResult: Sendable {
        let actors: [CatalogLink]
        let cacheItems: [ActorDirectoryCache.Item]
        let page: Int
        let total: Int
        let totalPages: Int
    }

    enum FetchOutcome: Sendable {
        case success(PageResult)
        case needsWebSession(String)
        case ipBanned(String)
        case failed(String)
    }

    static func buildURL(
        host: String,
        page: Int,
        limit: Int = pageSize,
        sort: String,
        filters: ActorFilterState,
        search: String? = nil
    ) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/api/stars"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "page", value: String(max(1, page))),
            URLQueryItem(name: "limit", value: String(min(max(1, limit), pageSize))),
            URLQueryItem(name: "locale", value: "zh"),
            URLQueryItem(name: "gender", value: filters.gender.rawValue),
            URLQueryItem(name: "sort", value: sort)
        ]
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            items.append(URLQueryItem(name: "search", value: search))
        }
        if filters.active != .all {
            items.append(URLQueryItem(name: "active", value: filters.active.rawValue))
        }
        if filters.age != .all {
            items.append(URLQueryItem(name: "age", value: filters.age.rawValue))
        }
        if filters.height != .all {
            items.append(URLQueryItem(name: "height", value: filters.height.rawValue))
        }
        if filters.effectiveBust != .all {
            items.append(URLQueryItem(name: "bust", value: filters.effectiveBust.rawValue))
        }
        components.queryItems = items
        return components.url
    }

    static func resolveAvatarURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("/") {
            return URL(string: assetOrigin + trimmed)
        }
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
            return url
        }
        return nil
    }

    static func catalogLink(id: String, name: String, avatarRaw: String?, host: String) -> CatalogLink? {
        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty, !cleanName.isEmpty else { return nil }
        guard let url = URL(string: "https://\(host)/zh/stars/\(cleanID)") else { return nil }
        return CatalogLink(name: cleanName, url: url, portrait: resolveAvatarURL(avatarRaw))
    }

    static func decode(data: Data, host: String) -> PageResult? {
        guard let envelope = try? JSONDecoder().decode(ResponseEnvelope.self, from: data),
              let payload = envelope.data else {
            return nil
        }
        var actors: [CatalogLink] = []
        var cacheItems: [ActorDirectoryCache.Item] = []
        actors.reserveCapacity(payload.stars.count)
        cacheItems.reserveCapacity(payload.stars.count)
        for star in payload.stars {
            let displayName = star.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (star.originalName ?? "")
                : star.name
            let rawAvatar = (star.localAvatar?.isEmpty == false ? star.localAvatar : star.avatar)
            if let link = catalogLink(id: star.id, name: displayName, avatarRaw: rawAvatar, host: host) {
                actors.append(link)
                cacheItems.append(ActorDirectoryCache.Item(id: star.id, name: link.name, avatar: rawAvatar))
            }
        }
        return PageResult(
            actors: actors,
            cacheItems: cacheItems,
            page: payload.pagination.page,
            total: payload.pagination.total,
            totalPages: payload.pagination.totalPages
        )
    }

    @MainActor
    static func fetchPage(
        page: Int,
        limit: Int = pageSize,
        sort: String,
        filters: ActorFilterState,
        search: String? = nil,
        preferredWebView: WKWebView? = nil
    ) async -> FetchOutcome {
        let host = Site.activeHost
        guard let url = buildURL(host: host, page: page, limit: limit, sort: sort, filters: filters, search: search) else {
            return .failed("无法构造演员接口地址")
        }
        let outcome = await SiteFetcher.shared.fetchJSON(url: url, preferredWebView: preferredWebView)
        switch outcome {
        case .data(let data):
            if let result = decode(data: data, host: host) {
                return .success(result)
            }
            return .failed("演员列表解析失败")
        case .ipBanned(let message):
            return .ipBanned(message)
        case .needsWebSession(let reason):
            // 已有预热 WebView 却短暂返回 403/503/HTML 时，稍等 Cloudflare JS Cookie 落稳后自动补重试一次
            if preferredWebView != nil, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(650))
                if !Task.isCancelled {
                    let retry = await SiteFetcher.shared.fetchJSON(url: url, preferredWebView: preferredWebView)
                    switch retry {
                    case .data(let data):
                        if let result = decode(data: data, host: host) {
                            return .success(result)
                        }
                        return .failed("演员列表解析失败")
                    case .ipBanned(let message):
                        return .ipBanned(message)
                    case .needsWebSession(let retryReason):
                        return .needsWebSession(retryReason)
                    case .httpError(let code):
                        return .failed("站点返回 HTTP \(code)")
                    case .failed(let message):
                        return .failed(message)
                    }
                }
            }
            return .needsWebSession(reason)
        case .httpError(let code):
            return .failed("站点返回 HTTP \(code)")
        case .failed(let message):
            return .failed(message)
        }
    }
}

/// 演员目录数据与状态管理：多视图本地持久化缓存 + 内存复用 + 12 小时静默增量插入，不再反复整页刷新。
@MainActor
final class ActorsDirectoryStore: ObservableObject {
    static let shared = ActorsDirectoryStore()

    private final class CancellationRegistry: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[String: Task<Void, Never>]>(initialState: [:])

        func replace(_ key: String, with task: Task<Void, Never>?) {
            let previous = lock.withLock { map -> Task<Void, Never>? in
                let old = map[key]
                map[key] = task
                return old
            }
            previous?.cancel()
        }

        func cancelAll() {
            let tasks = lock.withLock { map -> [Task<Void, Never>] in
                let all = Array(map.values)
                map.removeAll()
                return all
            }
            for task in tasks {
                task.cancel()
            }
        }
    }

    @Published var sortMode: ActorSortMode = .popular
    @Published var filters = ActorFilterState()

    // 常规浏览（最热 / 作品最多 / 最新）
    @Published private(set) var feedActors: [CatalogLink] = []
    @Published private(set) var feedTotal = 0
    @Published private(set) var feedTotalPages = 0
    @Published private(set) var feedPage = 0
    @Published private(set) var feedLoading = false
    @Published private(set) var feedLoadingMore = false
    @Published private(set) var feedError: String?
    @Published private(set) var feedLoadMoreError: String?

    // A-Z 独立模式（防限流单请求串行按需分批加载，严禁后台全库并发扫库）
    private static let alphabetMaxPagesPerBatch = 2
    private static let alphabetSerialDelayMs = 950

    @Published private(set) var alphabetActors: [CatalogLink] = []
    @Published private(set) var alphabetSections: [ActorDirectoryIndex.Section] = []
    @Published private(set) var alphabetTotal = 0
    @Published private(set) var alphabetTotalPages = 0
    @Published private(set) var alphabetLoadedPages = 0
    @Published private(set) var alphabetIsComplete = false
    @Published private(set) var alphabetLoading = false
    @Published private(set) var alphabetSyncing = false
    @Published private(set) var alphabetError: String?

    // 搜索独立状态（含完整分页与请求归属校验，避免旧词/旧筛选串台）
    @Published private(set) var searchServerActors: [CatalogLink] = []
    @Published private(set) var searchServerTotal: Int?
    @Published private(set) var searchPage = 0
    @Published private(set) var searchTotalPages = 0
    @Published private(set) var searchLoading = false
    @Published private(set) var searchLoadingMore = false
    @Published private(set) var searchError: String?
    @Published private(set) var searchLoadMoreError: String?

    // 后台隐藏 WebView 会话预热信号（仅用于静默建立同源 Cookie/会话，不直接弹验证框）
    @Published private(set) var sessionWarmupNonce: UInt64 = 0
    @Published private(set) var warmingUpSession = false
    @Published private(set) var incrementalNotice: String?

    private enum PendingSessionSlot: Hashable {
        case feed
        case alphabet
        case search
    }

    private enum PendingSessionAction {
        case initialFeed
        case loadMoreFeed
        case incrementalFeed
        case initialAlphabet
        case resumeAlphabet
        case incrementalAlphabet
        case initialSearch(query: String, script: SearchScript)
        case loadMoreSearch

        var slot: PendingSessionSlot {
            switch self {
            case .initialFeed, .loadMoreFeed, .incrementalFeed: .feed
            case .initialAlphabet, .resumeAlphabet, .incrementalAlphabet: .alphabet
            case .initialSearch, .loadMoreSearch: .search
            }
        }
    }

    private weak var sessionWebView: WKWebView?
    private var pendingSessionActions: [PendingSessionSlot: PendingSessionAction] = [:]
    private let tasks = CancellationRegistry()
    private var feedGeneration: UInt64 = 0
    private var alphabetGeneration: UInt64 = 0
    private var searchGeneration: UInt64 = 0
    private var activeFeedTask: Task<Void, Never>?
    private var activeAlphabetTask: Task<Void, Never>?

    private var loadedFeedKey: String?
    private var loadedFeedHost: String?
    private var feedItems: [ActorDirectoryCache.Item] = []
    private var feedLastCheckedAt: Date?

    private var loadedAlphabetKey: String?
    private var loadedAlphabetHost: String?
    private var alphabetItems: [ActorDirectoryCache.Item] = []
    private var alphabetLastCheckedAt: Date?
    private var alphabetLoadedPageSet: Set<Int> = []
    private var alphabetPageMap: [Int: StarsAPIClient.PageResult] = [:]

    private var searchServerQuery = ""
    private var searchServerFilterKey = ""
    private var searchActiveTerm = ""

    deinit {
        tasks.cancelAll()
    }

    var hasMoreFeedPages: Bool {
        feedPage > 0 && feedPage < feedTotalPages
    }

    var hasMoreSearchPages: Bool {
        searchPage > 0 && searchPage < searchTotalPages && !searchActiveTerm.isEmpty
    }

    var localSearchPool: [CatalogLink] {
        if alphabetActors.count > feedActors.count {
            return alphabetActors
        }
        return feedActors
    }

    private func feedCacheKey(sort: ActorSortMode, filters: ActorFilterState) -> String {
        "\(sort.rawValue)|\(filters.cacheKey)"
    }

    private func alphabetCacheKey(filters: ActorFilterState) -> String {
        "alphabet|\(filters.cacheKey)"
    }

    func mergedSearchResults(for query: String) -> [CatalogLink] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let localHits = ActorDirectoryIndex.filter(localSearchPool, query: trimmed)
        let includeServer = (searchServerQuery == trimmed && searchServerFilterKey == filters.cacheKey)
        var seen = Set<URL>()
        var combined: [CatalogLink] = []
        combined.reserveCapacity((includeServer ? searchServerActors.count : 0) + localHits.count)
        if includeServer {
            for actor in searchServerActors where seen.insert(actor.url).inserted {
                combined.append(actor)
            }
        }
        for actor in localHits where seen.insert(actor.url).inserted {
            combined.append(actor)
        }
        return combined
    }

    func ensureInitialLoad() {
        if sortMode == .alphabet {
            ensureAlphabetLoaded(forceNetwork: false)
        } else {
            ensureFeedLoaded(forceNetwork: false)
        }
    }

    func selectSort(_ mode: ActorSortMode) {
        guard sortMode != mode else { return }
        sortMode = mode
        if mode == .alphabet {
            pendingSessionActions[.feed] = nil
            ensureAlphabetLoaded(forceNetwork: false)
        } else {
            pendingSessionActions[.alphabet] = nil
            pauseAlphabetBackgroundSync()
            ensureFeedLoaded(forceNetwork: false)
        }
    }

    func applyFilters(_ next: ActorFilterState) {
        var sanitized = next
        if sanitized.gender == .male {
            sanitized.bust = .all
        }
        guard sanitized != filters else { return }
        filters = sanitized
        resetFeedState()
        resetAlphabetState()
        resetSearchState()
        if sortMode == .alphabet {
            ensureAlphabetLoaded(forceNetwork: false)
        } else {
            ensureFeedLoaded(forceNetwork: false)
        }
    }

    func attachSessionWebView(_ webView: WKWebView, forceReload: Bool = true) {
        sessionWebView = webView
        SiteFetcher.shared.registerIfNeeded(anchor: webView)
        warmingUpSession = false
        let actions = pendingSessionActions
        pendingSessionActions.removeAll()

        if actions.isEmpty {
            if sortMode == .alphabet {
                if forceReload && alphabetActors.isEmpty {
                    ensureAlphabetLoaded(forceNetwork: true, retriedAfterWarmup: true)
                }
            } else if forceReload && feedActors.isEmpty {
                ensureFeedLoaded(forceNetwork: true, retriedAfterWarmup: true)
            }
            return
        }

        for slot in [PendingSessionSlot.feed, .alphabet, .search] {
            guard let action = actions[slot] else { continue }
            switch action {
            case .loadMoreFeed:
                guard sortMode != .alphabet else { continue }
                feedLoadMoreError = nil
                loadMoreFeed(retriedAfterWarmup: true)
            case .incrementalFeed:
                guard sortMode != .alphabet else { continue }
                let task = Task { [weak self] in
                    guard let self else { return }
                    await self.performIncrementalFeedCheck(silent: false, retriedAfterWarmup: true)
                }
                tasks.replace("feedIncremental", with: task)
            case .resumeAlphabet:
                guard sortMode == .alphabet else { continue }
                ensureAlphabetLoaded(forceNetwork: true, retriedAfterWarmup: true, loadMoreBatch: true)
            case .initialAlphabet:
                guard sortMode == .alphabet else { continue }
                ensureAlphabetLoaded(forceNetwork: true, retriedAfterWarmup: true, loadMoreBatch: false)
            case .incrementalAlphabet:
                guard sortMode == .alphabet else { continue }
                let task = Task { [weak self] in
                    guard let self else { return }
                    await self.performIncrementalAlphabetCheck(silent: false, retriedAfterWarmup: true)
                }
                tasks.replace("alphabetIncremental", with: task)
            case .initialSearch(let query, let script):
                if searchServerQuery == query {
                    updateSearch(query: query, script: script, retriedAfterWarmup: true)
                }
            case .loadMoreSearch:
                searchLoadMoreError = nil
                loadMoreSearch(retriedAfterWarmup: true)
            case .initialFeed:
                guard sortMode != .alphabet else { continue }
                ensureFeedLoaded(forceNetwork: true, retriedAfterWarmup: true)
            }
        }
    }

    func detachSessionWebView() {
        sessionWebView = nil
    }

    func cancelPendingSessionWarmup() {
        guard warmingUpSession || !pendingSessionActions.isEmpty else { return }
        let cancelled = pendingSessionActions
        warmingUpSession = false
        pendingSessionActions.removeAll()
        if cancelled[.search] != nil {
            searchLoading = false
            searchLoadingMore = false
        }
        if cancelled[.feed] != nil {
            feedLoading = false
            feedLoadingMore = false
        }
        if cancelled[.alphabet] != nil {
            alphabetLoading = false
            alphabetSyncing = false
        }
    }

    /// 切换域名时保留全部本地演员与头像缓存，仅把详情链接映射到新域名。
    func handleDomainSwitch() {
        let host = Site.activeHost
        sessionWebView = nil
        if !feedItems.isEmpty {
            loadedFeedHost = host
            feedActors = materialize(feedItems, host: host)
        }
        if !alphabetItems.isEmpty {
            loadedAlphabetHost = host
            let items = alphabetItems
            Task { [weak self] in
                let built = await Task.detached(priority: .userInitiated) { () -> ([CatalogLink], [ActorDirectoryIndex.Section]) in
                    let actors = items.compactMap { StarsAPIClient.catalogLink(id: $0.id, name: $0.name, avatarRaw: $0.avatar, host: host) }
                    let sections = ActorDirectoryIndex.groupedSections(from: actors)
                    return (actors, sections)
                }.value
                guard let self, self.loadedAlphabetHost == host else { return }
                self.alphabetActors = built.0
                self.alphabetSections = built.1
            }
        }
        resetSearchState()
    }

    func clearMemoryCache() {
        resetFeedState()
        resetAlphabetState()
        resetSearchState()
        incrementalNotice = nil
    }

    func failSessionWarmup(message: String) {
        let failedActions = pendingSessionActions
        warmingUpSession = false
        pendingSessionActions.removeAll()
        if sortMode == .alphabet || failedActions[.alphabet] != nil {
            alphabetLoading = false
            alphabetSyncing = false
            if alphabetActors.isEmpty { alphabetError = message }
        }
        if sortMode != .alphabet || failedActions[.feed] != nil {
            feedLoading = false
            feedLoadingMore = false
            if feedActors.isEmpty {
                feedError = message
            } else if case .loadMoreFeed = failedActions[.feed] {
                feedLoadMoreError = message
            }
        }
        if searchLoading || failedActions[.search] != nil {
            searchLoading = false
            searchLoadingMore = false
            if case .loadMoreSearch = failedActions[.search] {
                searchLoadMoreError = message
            } else {
                searchError = message
            }
        }
    }

    func reloadAfterVerificationOrDomainSwitch(force: Bool = true) {
        warmingUpSession = false
        pendingSessionActions.removeAll()
        if force {
            resetFeedState()
            resetAlphabetState()
            resetSearchState()
        }
        if sortMode == .alphabet {
            ensureAlphabetLoaded(forceNetwork: force)
        } else {
            ensureFeedLoaded(forceNetwork: force)
        }
    }

    private func requestSessionWarmup(for action: PendingSessionAction? = nil) {
        if let action {
            pendingSessionActions[action.slot] = action
        }
        // 已有预热进行中时合并等待同一轮会话就绪，避免后到的并发请求打断正在加载的预热 WebView
        guard !warmingUpSession else { return }
        warmingUpSession = true
        sessionWarmupNonce &+= 1
    }

    private func showNotice(_ text: String) {
        incrementalNotice = text
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(2200))
            guard let self, !Task.isCancelled else { return }
            if self.incrementalNotice == text {
                self.incrementalNotice = nil
            }
        }
        tasks.replace("notice", with: task)
    }

    /// 手动下拉刷新：不清空现有本地演员，仅拉取最新第 1 页进行增量插入与信息更新。
    func refreshCurrentMode() async {
        if sortMode == .alphabet {
            if alphabetActors.isEmpty {
                ensureAlphabetLoaded(forceNetwork: true)
                await activeAlphabetTask?.value
            } else {
                await performIncrementalAlphabetCheck(silent: false)
            }
        } else {
            if feedActors.isEmpty {
                ensureFeedLoaded(forceNetwork: true)
                await activeFeedTask?.value
            } else {
                await performIncrementalFeedCheck(silent: false)
            }
        }
    }

    func preloadMoreFeedIfNeeded(currentIndex: Int) {
        guard sortMode != .alphabet, hasMoreFeedPages, !feedLoading, !feedLoadingMore, feedLoadMoreError == nil else {
            return
        }
        if currentIndex >= max(0, feedActors.count - 24) {
            loadMoreFeed()
        }
    }

    func loadMoreFeed(retriedAfterWarmup: Bool = false) {
        guard sortMode != .alphabet, hasMoreFeedPages, !feedLoading, !feedLoadingMore else { return }
        feedLoadMoreError = nil
        feedLoadingMore = true
        let nextPage = feedPage + 1
        let sort = sortMode
        let activeFilters = filters
        let cacheKey = feedCacheKey(sort: sort, filters: activeFilters)
        let generation = feedGeneration

        let preferred = sessionWebView
        let task = Task { [weak self] in
            let outcome = await StarsAPIClient.fetchPage(page: nextPage, sort: sort.apiSortValue, filters: activeFilters, preferredWebView: preferred)
            guard let self, !Task.isCancelled, self.feedGeneration == generation else { return }
            self.feedLoadingMore = false
            switch outcome {
            case .success(let result):
                let merged = ActorDirectoryCache.merge(existing: self.feedItems, incoming: result.cacheItems, prependNew: false)
                let host = Site.activeHost
                self.feedItems = merged.items
                self.loadedFeedHost = host
                self.feedActors = self.materialize(merged.items, host: host)
                self.feedPage = result.page
                self.feedTotal = max(result.total, merged.items.count)
                self.feedTotalPages = result.totalPages
                self.persistFeedCache(key: cacheKey)
            case .ipBanned(let message):
                self.cancelPendingSessionWarmup()
                self.feedLoadMoreError = message
            case .needsWebSession(let reason):
                if !retriedAfterWarmup {
                    self.requestSessionWarmup(for: .loadMoreFeed)
                    self.feedLoadMoreError = "正在重新建立站点会话，请稍候重试"
                } else {
                    self.feedLoadMoreError = "站点拒绝接口访问（\(reason)），请稍后重试"
                }
            case .failed(let message):
                self.feedLoadMoreError = message
            }
        }
        tasks.replace("feedMore", with: task)
    }

    func loadMoreAlphabetBatch() {
        guard !alphabetIsComplete, !alphabetSyncing, !alphabetLoading else { return }
        ensureAlphabetLoaded(forceNetwork: true, loadMoreBatch: true)
    }

    func pauseAlphabetBackgroundSync() {
        guard alphabetSyncing else { return }
        alphabetGeneration &+= 1
        tasks.replace("alphabet", with: nil)
        activeAlphabetTask = nil
        alphabetSyncing = false
    }

    func updateSearch(query: String, script: SearchScript, retriedAfterWarmup: Bool = false) {
        tasks.replace("search", with: nil)
        tasks.replace("searchMore", with: nil)
        searchLoadingMore = false
        searchLoadMoreError = nil
        searchGeneration &+= 1
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)

        // 关键词或筛选条件变化时立即清空旧服务端结果，彻底杜绝串台
        if trimmed != searchServerQuery || filters.cacheKey != searchServerFilterKey {
            searchServerActors = []
            searchServerTotal = nil
            searchPage = 0
            searchTotalPages = 0
            searchActiveTerm = ""
        }

        guard !trimmed.isEmpty else {
            resetSearchState()
            return
        }

        searchServerQuery = trimmed
        searchServerFilterKey = filters.cacheKey
        searchError = nil

        // 1-2 位纯拉丁字母时 GetAV 服务端仅按汉字/原名检索，直接使用本地多形态拼音与首字母匹配
        if ActorDirectoryIndex.isPureASCIIQuery(trimmed) && trimmed.count <= 2 {
            searchLoading = false
            return
        }

        let generation = searchGeneration
        let activeFilters = filters
        let filterKey = activeFilters.cacheKey
        searchLoading = true

        let preferred = sessionWebView
        let task = Task { [weak self] in
            if !retriedAfterWarmup {
                try? await Task.sleep(for: .milliseconds(280))
            }
            guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }
            let terms = script.terms(for: trimmed)
            let primaryOutcome = await StarsAPIClient.fetchPage(
                page: 1,
                limit: StarsAPIClient.pageSize,
                sort: "popular",
                filters: activeFilters,
                search: terms.first,
                preferredWebView: preferred
            )
            guard !Task.isCancelled, self.searchGeneration == generation else { return }

            switch primaryOutcome {
            case .success(let primary):
                if primary.actors.isEmpty, let fallback = terms.fallback {
                    let fallbackOutcome = await StarsAPIClient.fetchPage(
                        page: 1,
                        limit: StarsAPIClient.pageSize,
                        sort: "popular",
                        filters: activeFilters,
                        search: fallback,
                        preferredWebView: preferred
                    )
                    guard !Task.isCancelled, self.searchGeneration == generation else { return }
                    if case .success(let secondary) = fallbackOutcome {
                        self.searchServerQuery = trimmed
                        self.searchServerFilterKey = filterKey
                        self.searchActiveTerm = fallback
                        self.searchServerActors = secondary.actors
                        self.searchServerTotal = secondary.total
                        self.searchPage = secondary.page
                        self.searchTotalPages = secondary.totalPages
                        self.searchLoading = false
                        return
                    }
                }
                self.searchServerQuery = trimmed
                self.searchServerFilterKey = filterKey
                self.searchActiveTerm = terms.first
                self.searchServerActors = primary.actors
                self.searchServerTotal = primary.total
                self.searchPage = primary.page
                self.searchTotalPages = primary.totalPages
                self.searchLoading = false
            case .ipBanned(let message):
                self.cancelPendingSessionWarmup()
                self.searchLoading = false
                self.searchError = message
            case .needsWebSession(let reason):
                if !retriedAfterWarmup {
                    self.requestSessionWarmup(for: .initialSearch(query: trimmed, script: script))
                } else {
                    self.searchLoading = false
                    self.searchError = "站点拒绝接口访问（\(reason)），请稍后重试"
                }
            case .failed(let message):
                self.searchLoading = false
                self.searchError = message
            }
        }
        tasks.replace("search", with: task)
    }

    func preloadMoreSearchIfNeeded(currentIndex: Int, totalCount: Int) {
        guard hasMoreSearchPages, !searchLoading, !searchLoadingMore, searchLoadMoreError == nil else {
            return
        }
        if currentIndex >= max(0, totalCount - 24) {
            loadMoreSearch()
        }
    }

    func loadMoreSearch(retriedAfterWarmup: Bool = false) {
        guard hasMoreSearchPages, !searchLoading, !searchLoadingMore else { return }
        searchLoadMoreError = nil
        searchLoadingMore = true
        let nextPage = searchPage + 1
        let activeTerm = searchActiveTerm
        let activeFilters = filters
        let generation = searchGeneration

        let preferred = sessionWebView
        let task = Task { [weak self] in
            let outcome = await StarsAPIClient.fetchPage(
                page: nextPage,
                limit: StarsAPIClient.pageSize,
                sort: "popular",
                filters: activeFilters,
                search: activeTerm,
                preferredWebView: preferred
            )
            guard let self, !Task.isCancelled, self.searchGeneration == generation else { return }
            self.searchLoadingMore = false
            switch outcome {
            case .success(let result):
                var seen = Set(self.searchServerActors.map(\.url))
                let fresh = result.actors.filter { seen.insert($0.url).inserted }
                self.searchServerActors.append(contentsOf: fresh)
                self.searchPage = result.page
                self.searchServerTotal = result.total
                self.searchTotalPages = result.totalPages
            case .ipBanned(let message):
                self.cancelPendingSessionWarmup()
                self.searchLoadMoreError = message
            case .needsWebSession(let reason):
                if !retriedAfterWarmup {
                    self.requestSessionWarmup(for: .loadMoreSearch)
                    self.searchLoadMoreError = "正在重新建立站点会话，请稍候重试"
                } else {
                    self.searchLoadMoreError = "站点拒绝接口访问（\(reason)），请稍后重试"
                }
            case .failed(let message):
                self.searchLoadMoreError = message
            }
        }
        tasks.replace("searchMore", with: task)
    }

    func cancelBackgroundTasks() {
        feedGeneration &+= 1
        alphabetGeneration &+= 1
        searchGeneration &+= 1
        tasks.cancelAll()
        activeFeedTask = nil
        activeAlphabetTask = nil
        feedLoading = false
        feedLoadingMore = false
        alphabetLoading = false
        alphabetSyncing = false
        searchLoading = false
        searchLoadingMore = false
    }

    // MARK: - Private

    private func resetFeedState() {
        tasks.replace("feed", with: nil)
        tasks.replace("feedMore", with: nil)
        tasks.replace("feedIncremental", with: nil)
        activeFeedTask = nil
        feedGeneration &+= 1
        loadedFeedKey = nil
        loadedFeedHost = nil
        feedItems = []
        feedLastCheckedAt = nil
        feedActors = []
        feedPage = 0
        feedTotal = 0
        feedTotalPages = 0
        feedLoading = false
        feedLoadingMore = false
        feedError = nil
        feedLoadMoreError = nil
    }

    private func resetAlphabetState() {
        tasks.replace("alphabet", with: nil)
        tasks.replace("alphabetIncremental", with: nil)
        activeAlphabetTask = nil
        alphabetGeneration &+= 1
        loadedAlphabetKey = nil
        loadedAlphabetHost = nil
        alphabetItems = []
        alphabetLastCheckedAt = nil
        alphabetLoadedPageSet = []
        alphabetPageMap = [:]
        alphabetActors = []
        alphabetSections = []
        alphabetTotal = 0
        alphabetTotalPages = 0
        alphabetLoadedPages = 0
        alphabetIsComplete = false
        alphabetLoading = false
        alphabetSyncing = false
        alphabetError = nil
    }

    private func resetSearchState() {
        tasks.replace("search", with: nil)
        tasks.replace("searchMore", with: nil)
        searchGeneration &+= 1
        searchServerQuery = ""
        searchServerFilterKey = ""
        searchActiveTerm = ""
        searchServerActors = []
        searchServerTotal = nil
        searchPage = 0
        searchTotalPages = 0
        searchLoading = false
        searchLoadingMore = false
        searchError = nil
        searchLoadMoreError = nil
    }

    private func materialize(_ items: [ActorDirectoryCache.Item], host: String) -> [CatalogLink] {
        items.compactMap { StarsAPIClient.catalogLink(id: $0.id, name: $0.name, avatarRaw: $0.avatar, host: host) }
    }

    private func persistFeedCache(key: String) {
        guard !feedItems.isEmpty else { return }
        let now = Date()
        let entry = ActorDirectoryCache.Entry(
            key: key,
            total: max(feedTotal, feedItems.count),
            totalPages: max(1, feedTotalPages),
            loadedPages: max(1, feedPage),
            loadedPageNumbers: nil,
            isComplete: feedTotalPages > 0 && feedPage >= feedTotalPages,
            lastCheckedAt: feedLastCheckedAt ?? now,
            savedAt: now,
            items: feedItems
        )
        ActorDirectoryCache.saveEntry(entry)
    }

    private func persistAlphabetCache(key: String) {
        guard !alphabetItems.isEmpty else { return }
        let now = Date()
        let sortedPages = alphabetLoadedPageSet.sorted()
        let entry = ActorDirectoryCache.Entry(
            key: key,
            total: max(alphabetTotal, alphabetItems.count),
            totalPages: max(1, alphabetTotalPages),
            loadedPages: max(sortedPages.count, alphabetLoadedPages),
            loadedPageNumbers: sortedPages.isEmpty ? nil : sortedPages,
            isComplete: alphabetIsComplete,
            lastCheckedAt: alphabetLastCheckedAt ?? now,
            savedAt: now,
            items: alphabetItems
        )
        ActorDirectoryCache.saveEntry(entry)
    }

    private func scheduleSilentIncrementalFeedCheckIfNeeded() {
        guard let last = feedLastCheckedAt else { return }
        guard Date().timeIntervalSince(last) >= ActorDirectoryCache.incrementalCheckInterval else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performIncrementalFeedCheck(silent: true)
        }
        tasks.replace("feedIncremental", with: task)
    }

    private func scheduleSilentIncrementalAlphabetCheckIfNeeded() {
        guard let last = alphabetLastCheckedAt else { return }
        guard Date().timeIntervalSince(last) >= ActorDirectoryCache.incrementalCheckInterval else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performIncrementalAlphabetCheck(silent: true)
        }
        tasks.replace("alphabetIncremental", with: task)
    }

    private func performIncrementalFeedCheck(silent: Bool, retriedAfterWarmup: Bool = false) async {
        let sort = sortMode
        guard sort != .alphabet else { return }
        let activeFilters = filters
        let cacheKey = feedCacheKey(sort: sort, filters: activeFilters)
        let generation = feedGeneration
        let preferred = sessionWebView

        let outcome = await StarsAPIClient.fetchPage(page: 1, sort: sort.apiSortValue, filters: activeFilters, preferredWebView: preferred)
        guard !Task.isCancelled, feedGeneration == generation else { return }

        switch outcome {
        case .success(let result):
            let merged = ActorDirectoryCache.merge(
                existing: feedItems,
                incoming: result.cacheItems,
                prependNew: true,
                reorderIncomingFirst: true
            )
            let host = Site.activeHost
            feedLastCheckedAt = Date()
            feedTotal = max(result.total, merged.items.count)
            feedTotalPages = max(feedTotalPages, result.totalPages)
            if merged.insertedCount > 0 || merged.updatedCount > 0 || merged.items != feedItems {
                feedItems = merged.items
                loadedFeedHost = host
                feedActors = materialize(merged.items, host: host)
                HomeCovers.shared.prefetchPortraits(feedActors, limit: 24, scope: "actors.feed")
            }
            persistFeedCache(key: cacheKey)
            if !silent {
                showNotice(merged.insertedCount > 0 ? "已更新 · 新增 \(merged.insertedCount) 位演员" : "已是最新")
            }
        case .ipBanned(let message):
            self.cancelPendingSessionWarmup()
            if !silent {
                showNotice(message)
            }
        case .needsWebSession(let reason):
            if !silent {
                if !retriedAfterWarmup {
                    requestSessionWarmup(for: .incrementalFeed)
                    showNotice("正在同步站点会话，请稍候…")
                } else {
                    showNotice("站点拒绝接口访问（\(reason)），请稍后重试")
                }
            }
        case .failed(let message):
            if !silent {
                showNotice(message)
            }
        }
    }

    private func performIncrementalAlphabetCheck(silent: Bool, retriedAfterWarmup: Bool = false) async {
        let activeFilters = filters
        let cacheKey = alphabetCacheKey(filters: activeFilters)
        let generation = alphabetGeneration
        let preferred = sessionWebView

        // 增量检查按最新排序拉第 1 页，把新入库演员直接合并进本地 A-Z 目录，不丢弃已有索引
        let outcome = await StarsAPIClient.fetchPage(page: 1, sort: "latest", filters: activeFilters, preferredWebView: preferred)
        guard !Task.isCancelled, alphabetGeneration == generation else { return }

        switch outcome {
        case .success(let result):
            let merged = ActorDirectoryCache.merge(existing: alphabetItems, incoming: result.cacheItems, prependNew: true)
            let host = Site.activeHost
            alphabetLastCheckedAt = Date()
            alphabetTotal = max(result.total, merged.items.count)
            alphabetTotalPages = max(alphabetTotalPages, result.totalPages)
            if merged.insertedCount > 0 || merged.updatedCount > 0 {
                let itemsCopy = merged.items
                let built = await Task.detached(priority: .userInitiated) { () -> ([CatalogLink], [ActorDirectoryIndex.Section]) in
                    let actors = itemsCopy.compactMap { StarsAPIClient.catalogLink(id: $0.id, name: $0.name, avatarRaw: $0.avatar, host: host) }
                    let sections = ActorDirectoryIndex.groupedSections(from: actors)
                    return (actors, sections)
                }.value
                guard !Task.isCancelled, alphabetGeneration == generation else { return }
                alphabetItems = merged.items
                loadedAlphabetHost = host
                alphabetActors = built.0
                alphabetSections = built.1
            }
            persistAlphabetCache(key: cacheKey)
            if !silent {
                showNotice(merged.insertedCount > 0 ? "已更新 · 新增 \(merged.insertedCount) 位演员" : "已是最新")
            }
        case .ipBanned(let message):
            self.cancelPendingSessionWarmup()
            if !silent {
                showNotice(message)
            }
        case .needsWebSession(let reason):
            if !silent {
                if !retriedAfterWarmup {
                    requestSessionWarmup(for: .incrementalAlphabet)
                    showNotice("正在同步站点会话，请稍候…")
                } else {
                    showNotice("站点拒绝接口访问（\(reason)），请稍后重试")
                }
            }
        case .failed(let message):
            if !silent {
                showNotice(message)
            }
        }
    }

    private func ensureFeedLoaded(forceNetwork: Bool, retriedAfterWarmup: Bool = false) {
        let sort = sortMode
        guard sort != .alphabet else { return }
        let activeFilters = filters
        let cacheKey = feedCacheKey(sort: sort, filters: activeFilters)
        let host = Site.activeHost

        // 1. 优先秒读内存缓存（来回切换 Tab / 重进页面零刷新）
        if !forceNetwork, loadedFeedKey == cacheKey, !feedActors.isEmpty {
            if loadedFeedHost != host {
                loadedFeedHost = host
                feedActors = materialize(feedItems, host: host)
            }
            HomeCovers.shared.prefetchPortraits(feedActors, limit: 24, scope: "actors.feed")
            scheduleSilentIncrementalFeedCheckIfNeeded()
            return
        }

        // 切换排序或筛选键时先清空旧键内存列表，防止短暂展示错页或误写入新键缓存
        if loadedFeedKey != cacheKey {
            resetFeedState()
        } else {
            tasks.replace("feed", with: nil)
            tasks.replace("feedMore", with: nil)
            feedGeneration &+= 1
        }
        let generation = feedGeneration

        feedLoading = feedActors.isEmpty
        feedLoadingMore = false
        feedError = nil
        feedLoadMoreError = nil

        let preferred = sessionWebView
        let task = Task { [weak self] in
            guard let self else { return }

            // 2. 次优秒读本地磁盘缓存（冷启动免转圈、免拉起隐藏 WebView）
            if !forceNetwork, let cached = await ActorDirectoryCache.loadEntry(for: cacheKey) {
                guard !Task.isCancelled, self.feedGeneration == generation else { return }
                let restored = cached.materializedActors(host: host)
                if !restored.isEmpty {
                    self.loadedFeedKey = cacheKey
                    self.loadedFeedHost = host
                    self.feedItems = cached.items
                    self.feedActors = restored
                    self.feedPage = cached.loadedPages
                    self.feedTotal = cached.total
                    self.feedTotalPages = cached.totalPages
                    self.feedLastCheckedAt = cached.lastCheckedAt
                    self.feedLoading = false
                    HomeCovers.shared.prefetchPortraits(restored, limit: 24, scope: "actors.feed")
                    if cached.needsIncrementalCheck {
                        self.scheduleSilentIncrementalFeedCheckIfNeeded()
                    }
                    return
                }
            }

            // 3. 首次冷拉网络并落盘
            let outcome = await StarsAPIClient.fetchPage(page: 1, sort: sort.apiSortValue, filters: activeFilters, preferredWebView: preferred)
            guard !Task.isCancelled, self.feedGeneration == generation else { return }
            switch outcome {
            case .success(let result):
                let now = Date()
                self.feedLoading = false
                self.loadedFeedKey = cacheKey
                self.loadedFeedHost = host
                self.feedItems = result.cacheItems
                self.feedActors = result.actors
                self.feedPage = result.page
                self.feedTotal = result.total
                self.feedTotalPages = result.totalPages
                self.feedLastCheckedAt = now
                self.persistFeedCache(key: cacheKey)
                HomeCovers.shared.prefetchPortraits(result.actors, limit: 24, scope: "actors.feed")
            case .ipBanned(let message):
                self.cancelPendingSessionWarmup()
                self.feedLoading = false
                self.feedError = message
            case .needsWebSession(let reason):
                if !retriedAfterWarmup {
                    // 静默通过隐藏 WKWebView 建立或刷新同源会话，保持加载态，绝不误弹验证框
                    self.requestSessionWarmup(for: .initialFeed)
                } else {
                    self.feedLoading = false
                    self.feedError = "站点拒绝接口访问（\(reason)），请重新载入或点击站点验证"
                }
            case .failed(let message):
                self.feedLoading = false
                self.feedError = message
            }
        }
        activeFeedTask = task
        tasks.replace("feed", with: task)
    }

    private func ensureAlphabetLoaded(
        forceNetwork: Bool,
        retriedAfterWarmup: Bool = false,
        loadMoreBatch: Bool = false
    ) {
        let activeFilters = filters
        let cacheKey = alphabetCacheKey(filters: activeFilters)
        let host = Site.activeHost

        // 1. 优先秒读内存缓存
        if !forceNetwork, !loadMoreBatch, loadedAlphabetKey == cacheKey, !alphabetActors.isEmpty {
            if loadedAlphabetHost != host {
                handleDomainSwitch()
            }
            scheduleSilentIncrementalAlphabetCheckIfNeeded()
            return
        }

        // 切换筛选键时先清空旧键 A-Z 状态，避免旧数据串台
        if loadedAlphabetKey != cacheKey {
            resetAlphabetState()
        } else {
            tasks.replace("alphabet", with: nil)
            alphabetGeneration &+= 1
        }
        let generation = alphabetGeneration
        let existingMap = alphabetPageMap
        var knownLoadedPages = alphabetLoadedPageSet.union(existingMap.keys)
        let knownTotal = alphabetTotal
        let knownTotalPages = alphabetTotalPages

        // 同筛选条件下，若刚看过「最热」列表，直接复用已加载数据建 A-Z 索引，零额外请求
        let popularFeedKey = feedCacheKey(sort: .popular, filters: activeFilters)
        let reusableFeedItems: [ActorDirectoryCache.Item] = (!forceNetwork && !loadMoreBatch && loadedFeedKey == popularFeedKey && !feedItems.isEmpty) ? feedItems : []
        let reusableFeedPage = feedPage
        let reusableFeedTotal = feedTotal
        let reusableFeedTotalPages = feedTotalPages

        alphabetLoading = alphabetActors.isEmpty
        alphabetSyncing = !alphabetActors.isEmpty && loadMoreBatch
        alphabetError = nil

        let task = Task { [weak self] in
            guard let self else { return }

            // 2. 优先秒读本地磁盘缓存（完整与部分进度都直接恢复，不再反复重拉）
            if !forceNetwork, !loadMoreBatch, existingMap.isEmpty, let cached = await ActorDirectoryCache.loadEntry(for: cacheKey) {
                guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
                let built = await Task.detached(priority: .userInitiated) { () -> ([CatalogLink], [ActorDirectoryIndex.Section]) in
                    let actors = cached.materializedActors(host: host)
                    let sections = ActorDirectoryIndex.groupedSections(from: actors)
                    return (actors, sections)
                }.value
                guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
                if !built.0.isEmpty {
                    let restoredPageSet = cached.resolvedLoadedPageSet
                    self.loadedAlphabetKey = cacheKey
                    self.loadedAlphabetHost = host
                    self.alphabetItems = cached.items
                    self.alphabetActors = built.0
                    self.alphabetSections = built.1
                    self.alphabetTotal = cached.total
                    self.alphabetTotalPages = cached.totalPages
                    self.alphabetLoadedPages = max(restoredPageSet.count, cached.loadedPages)
                    self.alphabetLoadedPageSet = restoredPageSet
                    self.alphabetIsComplete = cached.isComplete
                    self.alphabetLastCheckedAt = cached.lastCheckedAt
                    self.alphabetLoading = false
                    HomeCovers.shared.prefetchPortraits(built.0, limit: 24, scope: "actors.az")
                    if cached.needsIncrementalCheck {
                        self.scheduleSilentIncrementalAlphabetCheckIfNeeded()
                    }
                    return
                }
            }

            // 3. 无 A-Z 磁盘缓存但已有同筛选「最热」内存列表时直接复用，避免切 Tab 立即请求第 1 页
            if !reusableFeedItems.isEmpty {
                let itemsCopy = reusableFeedItems
                let built = await Task.detached(priority: .userInitiated) { () -> ([CatalogLink], [ActorDirectoryIndex.Section]) in
                    let actors = itemsCopy.compactMap { StarsAPIClient.catalogLink(id: $0.id, name: $0.name, avatarRaw: $0.avatar, host: host) }
                    let sections = ActorDirectoryIndex.groupedSections(from: actors)
                    return (actors, sections)
                }.value
                guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
                if !built.0.isEmpty {
                    let loadedSet = Set(1...max(1, reusableFeedPage))
                    let totalPages = max(1, reusableFeedTotalPages)
                    self.loadedAlphabetKey = cacheKey
                    self.loadedAlphabetHost = host
                    self.alphabetItems = itemsCopy
                    self.alphabetActors = built.0
                    self.alphabetSections = built.1
                    self.alphabetTotal = max(reusableFeedTotal, itemsCopy.count)
                    self.alphabetTotalPages = totalPages
                    self.alphabetLoadedPages = loadedSet.count
                    self.alphabetLoadedPageSet = loadedSet
                    self.alphabetIsComplete = (1...totalPages).allSatisfy { loadedSet.contains($0) }
                    self.alphabetLastCheckedAt = Date()
                    self.alphabetLoading = false
                    self.alphabetSyncing = false
                    self.persistAlphabetCache(key: cacheKey)
                    HomeCovers.shared.prefetchPortraits(built.0, limit: 24, scope: "actors.az")
                    return
                }
            }

            // 4. 严格单请求串行按需分批加载：每次最多拉取 2 页，页间固定间隔 950ms，杜绝触发 directory_scrape_burst
            let preferred = self.sessionWebView
            var pageMap = existingMap
            var totalCount = knownTotal
            var totalPages = knownTotalPages
            var fetchedCount = 0

            if totalPages <= 0 || !knownLoadedPages.contains(1) || self.alphabetItems.isEmpty {
                let firstOutcome = await StarsAPIClient.fetchPage(page: 1, sort: "popular", filters: activeFilters, preferredWebView: preferred)
                guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
                switch firstOutcome {
                case .success(let page):
                    pageMap[1] = page
                    knownLoadedPages.insert(1)
                    totalCount = max(page.total, self.alphabetItems.count)
                    totalPages = max(1, page.totalPages)
                    fetchedCount += 1
                case .ipBanned(let message):
                    self.cancelPendingSessionWarmup()
                    self.alphabetLoading = false
                    self.alphabetSyncing = false
                    if self.alphabetActors.isEmpty {
                        self.alphabetError = message
                    } else {
                        self.showNotice(message)
                    }
                    return
                case .needsWebSession(let reason):
                    self.alphabetSyncing = false
                    if !retriedAfterWarmup {
                        self.requestSessionWarmup(for: self.alphabetItems.isEmpty ? .initialAlphabet : .resumeAlphabet)
                    } else {
                        self.alphabetLoading = false
                        self.alphabetError = "站点拒绝接口访问（\(reason)），请重新载入或点击站点验证"
                    }
                    return
                case .failed(let message):
                    self.alphabetLoading = false
                    self.alphabetSyncing = false
                    if self.alphabetActors.isEmpty {
                        self.alphabetError = message
                    } else {
                        self.showNotice(message)
                    }
                    return
                }
            }

            let remainingBudget = max(0, Self.alphabetMaxPagesPerBatch - fetchedCount)
            if remainingBudget > 0 && totalPages > 1 {
                let missingPages = (1...totalPages).filter { !knownLoadedPages.contains($0) }.prefix(remainingBudget)
                for pageNo in missingPages {
                    if fetchedCount > 0 {
                        try? await Task.sleep(for: .milliseconds(Self.alphabetSerialDelayMs))
                    }
                    guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
                    let outcome = await StarsAPIClient.fetchPage(page: pageNo, sort: "popular", filters: activeFilters, preferredWebView: preferred)
                    guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
                    switch outcome {
                    case .success(let page):
                        pageMap[pageNo] = page
                        knownLoadedPages.insert(pageNo)
                        totalCount = max(totalCount, page.total)
                        totalPages = max(totalPages, page.totalPages)
                        fetchedCount += 1
                    case .ipBanned(let message):
                        self.cancelPendingSessionWarmup()
                        self.showNotice(message)
                        break
                    case .needsWebSession(let reason):
                        if fetchedCount == 0 && !retriedAfterWarmup {
                            self.alphabetSyncing = false
                            self.requestSessionWarmup(for: .resumeAlphabet)
                            return
                        }
                        if fetchedCount == 0 {
                            self.showNotice("站点拒绝接口访问（\(reason)），请稍后重试")
                        }
                        break
                    case .failed(let message):
                        if fetchedCount == 0 {
                            self.showNotice(message)
                        }
                        break
                    }
                    if case .success = outcome {
                        continue
                    } else {
                        break
                    }
                }
            }

            guard !Task.isCancelled, self.alphabetGeneration == generation else { return }
            guard fetchedCount > 0 else {
                self.alphabetLoading = false
                self.alphabetSyncing = false
                return
            }

            let allPagesLoaded = (1...totalPages).allSatisfy { knownLoadedPages.contains($0) }
            let existingItems = self.alphabetItems
            let pageMapSnapshot = pageMap
            let finalTotalPages = totalPages
            let built = await Task.detached(priority: .userInitiated) { () -> ([ActorDirectoryCache.Item], [CatalogLink], [ActorDirectoryIndex.Section]) in
                let flattened = Self.flattenOrderedPages(pageMapSnapshot, upTo: finalTotalPages)
                let merged = ActorDirectoryCache.merge(existing: existingItems, incoming: flattened.cacheItems, prependNew: false)
                let actors = merged.items.compactMap { StarsAPIClient.catalogLink(id: $0.id, name: $0.name, avatarRaw: $0.avatar, host: host) }
                let sections = ActorDirectoryIndex.groupedSections(from: actors)
                return (merged.items, actors, sections)
            }.value
            guard !Task.isCancelled, self.alphabetGeneration == generation else { return }

            self.alphabetPageMap = pageMap
            self.loadedAlphabetKey = cacheKey
            self.loadedAlphabetHost = host
            self.alphabetItems = built.0
            self.alphabetActors = built.1
            self.alphabetSections = built.2
            self.alphabetTotal = max(totalCount, built.0.count)
            self.alphabetTotalPages = totalPages
            self.alphabetLoadedPages = knownLoadedPages.count
            self.alphabetLoadedPageSet = knownLoadedPages
            self.alphabetIsComplete = allPagesLoaded
            self.alphabetLastCheckedAt = Date()
            self.alphabetLoading = false
            self.alphabetSyncing = false
            self.persistAlphabetCache(key: cacheKey)
            HomeCovers.shared.prefetchPortraits(built.1, limit: 24, scope: "actors.az")
        }
        activeAlphabetTask = task
        tasks.replace("alphabet", with: task)
    }

    nonisolated private static func flattenOrderedPages(
        _ map: [Int: StarsAPIClient.PageResult],
        upTo maxPage: Int
    ) -> (actors: [CatalogLink], cacheItems: [ActorDirectoryCache.Item]) {
        var actors: [CatalogLink] = []
        var cacheItems: [ActorDirectoryCache.Item] = []
        var seen = Set<URL>()
        for pageNo in 1...maxPage {
            guard let page = map[pageNo] else { continue }
            for (actor, item) in zip(page.actors, page.cacheItems) where seen.insert(actor.url).inserted {
                actors.append(actor)
                cacheItems.append(item)
            }
        }
        return (actors, cacheItems)
    }
}

/// 融合版演员目录页：保留原圆形头像网格，融合顶部可收起搜索框、单行排序 Tab、半屏筛选面板与独立 A-Z 快速索引。
struct ActorsDirectoryView: View {
    let link: CatalogLink

    @ObservedObject private var store = ActorsDirectoryStore.shared
    @StateObject private var sessionCatalog: Catalog
    @ObservedObject private var siteSettings = SiteSettings.shared
    @EnvironmentObject private var library: FilmLibrary
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var searchText = ""
    @FocusState private var searchFocused: Bool
    @State private var searchBarCollapsed = false
    @State private var lastScrollOffset: CGFloat = 0
    @State private var scrollAnchorOffset: CGFloat = 0
    @State private var scrollDirection = 0
    @State private var lastSearchBarToggleAt: ContinuousClock.Instant?

    @State private var showingFilters = false
    @State private var showingVerification = false
    @State private var activeIndexLetter: String?
    @Namespace private var sortTabNamespace

    init(link: CatalogLink) {
        self.link = link
        _sessionCatalog = StateObject(
            wrappedValue: Catalog(url: Site.rewritingToActiveHost(link.url), page: .actors, preferDirectWebView: true)
        )
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearching: Bool {
        !trimmedSearch.isEmpty
    }

    private var isCurrentBrowseEmptyOrLoading: Bool {
        if store.sortMode == .alphabet {
            return store.alphabetSections.isEmpty || store.alphabetLoading
        }
        return store.feedActors.isEmpty || store.feedLoading
    }

    private var showsSearchBar: Bool {
        !searchBarCollapsed || searchFocused || isSearching || isCurrentBrowseEmptyOrLoading
    }

    private var standardColumnMinimum: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 104 : 78
    }

    private func alphabetGridLayout(for totalWidth: CGFloat) -> (minColumn: CGFloat, spacing: CGFloat, leading: CGFloat, trailing: CGFloat, avatarMax: CGFloat) {
        if dynamicTypeSize.isAccessibilitySize {
            return (100, 10, 14, 30, 78)
        }
        // 在 390pt~430pt iPhone 上微调间距与头像尺寸，让普通模式与 A-Z 模式保持一致 4 列密度，避免切 Tab 突然少一列
        if totalWidth >= 390 && totalWidth < 430 {
            return (70, 10, 14, 30, 70)
        }
        return (76, 12, 16, 32, 76)
    }

    private func siteSearchLink(for keyword: String) -> CatalogLink {
        let terms = library.searchScript.terms(for: keyword)
        var components = URLComponents()
        components.scheme = "https"
        components.host = Site.activeHost
        components.path = "/zh/search"
        components.queryItems = [URLQueryItem(name: "q", value: terms.first)]
        let url = components.url ?? Site.home
        return CatalogLink(name: "搜索：\(keyword)", url: url)
    }

    var body: some View {
        ZStack {
            // 仅在需要建立同源会话时挂载隐藏 WKWebView（与 CatalogSurface 保持一致），未检测到真实门禁绝不弹窗
            if sessionCatalog.hasActiveWebView && !showingVerification {
                SiteView(webView: sessionCatalog.webView)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            VStack(spacing: 0) {
                topHeader
                Divider().overlay(.white.opacity(0.08))

                ZStack {
                    // 常规浏览与 A-Z 保持挂载，输入并清空搜索时自动回到原有滚动位置
                    mainBrowseArea
                        .opacity(isSearching ? 0 : 1)
                        .allowsHitTesting(!isSearching)

                    if isSearching {
                        searchResultsArea
                            .background(ink)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(ink.ignoresSafeArea())

            if showingVerification {
                CenteredVerificationOverlay(catalog: sessionCatalog) {
                    showingVerification = false
                }
                .transition(.opacity)
                .zIndex(50)
            }

            if let notice = store.incrementalNotice {
                VStack {
                    Spacer()
                    Text(notice)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.black.opacity(0.82), in: .capsule)
                        .padding(.bottom, 22)
                }
                .allowsHitTesting(false)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(40)
            }
        }
        .animation(.snappy(duration: 0.22), value: store.incrementalNotice)
        .navigationTitle(link.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .sheet(isPresented: $showingFilters) {
            ActorFilterSheet(initialFilters: store.filters) { updated in
                store.applyFilters(updated)
                if isSearching {
                    store.updateSearch(query: trimmedSearch, script: library.searchScript)
                }
            }
        }
        .onAppear {
            store.ensureInitialLoad()
            if isSearching && store.searchServerActors.isEmpty && !store.searchLoading && store.searchError == nil {
                store.updateSearch(query: trimmedSearch, script: library.searchScript)
            }
        }
        .onDisappear {
            activeIndexLetter = nil
            store.pauseAlphabetBackgroundSync()
            store.cancelPendingSessionWarmup()
            sessionCatalog.deactivate()
        }
        .onChange(of: store.sortMode) { _, _ in
            resetSearchBarScrollState()
        }
        .onChange(of: store.filters) { _, _ in
            resetSearchBarScrollState()
        }
        .onChange(of: trimmedSearch) { _, next in
            if !next.isEmpty {
                activeIndexLetter = nil
                searchBarCollapsed = false
            }
            store.updateSearch(query: next, script: library.searchScript)
        }
        .onChange(of: siteSettings.activeHost) { _, _ in
            store.handleDomainSwitch()
            if isSearching {
                store.updateSearch(query: trimmedSearch, script: library.searchScript)
            }
        }
        .onChange(of: store.sessionWarmupNonce) { _, nonce in
            guard nonce > 0 else { return }
            startSilentSessionWarmup()
        }
        .onChange(of: showingVerification, initial: true) { _, presented in
            sessionCatalog.isVerificationPresented = presented
        }
        .onChange(of: sessionCatalog.verificationSheetNonce) { _, _ in
            if sessionCatalog.needsSiteVerification {
                showingVerification = true
            }
        }
        .onChange(of: sessionCatalog.needsSiteVerification, initial: true) { _, needs in
            if needs {
                showingVerification = true
            } else if showingVerification {
                Task { @MainActor in
                    if !sessionCatalog.needsSiteVerification {
                        showingVerification = false
                    }
                }
            }
        }
        .onChange(of: sessionCatalog.state) { _, state in
            switch state {
            case .ready:
                if sessionCatalog.hasWebView, sessionCatalog.webView.url != nil {
                    showingVerification = false
                    let readyWebView = sessionCatalog.webView
                    sessionCatalog.deactivate()
                    store.attachSessionWebView(readyWebView, forceReload: true)
                }
            case .error(let message):
                sessionCatalog.deactivate()
                if store.warmingUpSession {
                    store.failSessionWarmup(message: message)
                }
            default:
                break
            }
        }
    }

    // MARK: - Top Header

    private var topHeader: some View {
        VStack(spacing: 8) {
            if showsSearchBar {
                searchBar
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            sortAndFilterBar
            if !store.filters.activeTags.isEmpty {
                activeFilterChipsBar
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .background(ink)
        .animation(.snappy(duration: 0.22), value: showsSearchBar)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("搜索演员名字或拼音", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .font(.subheadline)
                .onSubmit {
                    searchFocused = false
                    store.updateSearch(query: trimmedSearch, script: library.searchScript)
                }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    searchFocused = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: 34, height: 34)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.white.opacity(0.08), in: .rect(cornerRadius: 11))
        .frame(minHeight: 44)
        .contentShape(.rect)
        .onTapGesture {
            searchFocused = true
        }
    }

    private var sortAndFilterBar: some View {
        HStack(spacing: 0) {
            HStack(spacing: 16) {
                ForEach(ActorSortMode.allCases) { mode in
                    let selected = store.sortMode == mode
                    Button {
                        withAnimation(.snappy(duration: 0.2)) {
                            store.selectSort(mode)
                        }
                    } label: {
                        VStack(spacing: 5) {
                            Text(mode.title)
                                .font(.subheadline.weight(selected ? .semibold : .regular))
                                .foregroundStyle(selected ? rose : .secondary)
                                .lineLimit(1)
                            ZStack {
                                Color.clear.frame(height: 2)
                                if selected {
                                    Capsule()
                                        .fill(rose)
                                        .frame(height: 2)
                                        .matchedGeometryEffect(id: "actorSortUnderline", in: sortTabNamespace)
                                }
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 8)

            Button {
                searchFocused = false
                showingFilters = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.caption.weight(.semibold))
                    Text("筛选")
                        .font(.subheadline.weight(store.filters.activeCount > 0 ? .semibold : .regular))
                    if store.filters.activeCount > 0 {
                        Text("\(store.filters.activeCount)")
                            .font(.caption2.bold().monospacedDigit())
                            .foregroundStyle(.black)
                            .frame(minWidth: 16, minHeight: 16)
                            .padding(.horizontal, 3)
                            .background(rose, in: .capsule)
                    }
                }
                .foregroundStyle(store.filters.activeCount > 0 ? rose : .primary)
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.filters.activeCount > 0 ? "筛选，已选 \(store.filters.activeCount) 项" : "筛选")
        }
    }

    private var activeFilterChipsBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.filters.activeTags) { tag in
                        Button {
                            var updated = store.filters
                            updated.clear(tag.kind)
                            store.applyFilters(updated)
                            if isSearching {
                                store.updateSearch(query: trimmedSearch, script: library.searchScript)
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(tag.title)
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .font(.caption.weight(.medium))
                            .foregroundStyle(rose)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(rose.opacity(0.15), in: .capsule)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Button("清空") {
                var cleared = store.filters
                cleared.reset()
                store.applyFilters(cleared)
                if isSearching {
                    store.updateSearch(query: trimmedSearch, script: library.searchScript)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(minHeight: 28)
        }
    }

    // MARK: - Main Browse Area

    @ViewBuilder
    private var mainBrowseArea: some View {
        if store.sortMode == .alphabet {
            alphabetModeView
        } else {
            standardFeedView
        }
    }

    @ViewBuilder
    private var standardFeedView: some View {
        if store.feedLoading && store.feedActors.isEmpty {
            ProgressView("正在读取演员目录")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.feedError, store.feedActors.isEmpty {
            actorErrorState(message: error)
        } else if store.feedActors.isEmpty {
            ContentUnavailableView {
                Label("没有符合条件的演员", systemImage: "person.2")
            } description: {
                Text("可以调整或清空当前筛选条件。")
            } actions: {
                if !store.filters.isDefault {
                    Button("重置筛选") {
                        store.applyFilters(ActorFilterState())
                    }
                    .buttonStyle(.glass)
                }
            }
        } else {
            ScrollView {
                VStack(spacing: 18) {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: standardColumnMinimum, maximum: 108), spacing: 12, alignment: .top)],
                        spacing: 14
                    ) {
                        ForEach(store.feedActors.enumerated(), id: \.element.id) { index, actor in
                            NavigationLink(value: LibraryRoute.collection(actor)) {
                                ActorCard(actor: actor)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(actor.name)
                            .id(actor.id)
                            .onAppear {
                                store.preloadMoreFeedIfNeeded(currentIndex: index)
                            }
                        }
                    }

                    feedContinuationFooter
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .frame(maxWidth: 820)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .refreshable {
                await store.refreshCurrentMode()
            }
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y
            } action: { _, offset in
                updateSearchBarCollapse(for: offset)
            }
        }
    }

    @ViewBuilder
    private var feedContinuationFooter: some View {
        if store.feedLoadingMore {
            ProgressView("正在载入更多")
                .frame(minHeight: 44)
        } else if let message = store.feedLoadMoreError {
            VStack(spacing: 6) {
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Button("重试") { store.loadMoreFeed() }
                    .buttonStyle(.glass)
            }
            .padding(.vertical, 8)
        } else if store.hasMoreFeedPages {
            Color.clear
                .frame(height: 36)
                .onScrollVisibilityChange(threshold: 0.05) { visible in
                    if visible { store.loadMoreFeed() }
                }
        } else if !store.feedActors.isEmpty {
            Text("已显示全部 \(store.feedActors.count) 位")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 8)
        }
    }

    // MARK: - A-Z Independent Mode

    @ViewBuilder
    private var alphabetModeView: some View {
        if store.alphabetLoading && store.alphabetSections.isEmpty {
            ProgressView("正在建立姓氏 A–Z 索引")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = store.alphabetError, store.alphabetSections.isEmpty {
            actorErrorState(message: error)
        } else if store.alphabetSections.isEmpty {
            ContentUnavailableView {
                Label("没有符合条件的演员", systemImage: "person.2")
            } description: {
                Text("可以调整或清空当前筛选条件。")
            } actions: {
                if !store.filters.isDefault {
                    Button("重置筛选") {
                        store.applyFilters(ActorFilterState())
                    }
                    .buttonStyle(.glass)
                }
            }
        } else {
            GeometryReader { geo in
                let layout = alphabetGridLayout(for: geo.size.width)
                let availableLetters = Set(store.alphabetSections.map(\.letter))
                ZStack {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                alphabetIndexBanner

                                LazyVGrid(
                                    columns: [GridItem(.adaptive(minimum: layout.minColumn, maximum: 104), spacing: layout.spacing, alignment: .top)],
                                    spacing: 14
                                ) {
                                    ForEach(store.alphabetSections) { section in
                                        Section {
                                            ForEach(section.actors) { actor in
                                                NavigationLink(value: LibraryRoute.collection(actor)) {
                                                    ActorCard(actor: actor, avatarMaxWidth: layout.avatarMax)
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel(actor.name)
                                                .id(actor.id)
                                            }
                                        } header: {
                                            HStack(spacing: 8) {
                                                Text(section.letter)
                                                    .font(.subheadline.bold())
                                                    .foregroundStyle(rose)
                                                Rectangle()
                                                    .fill(.white.opacity(0.08))
                                                    .frame(height: 0.5)
                                                Text("\(section.actors.count)位")
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(.secondary)
                                            }
                                            .padding(.top, 4)
                                            .id(ActorDirectoryIndex.sectionAnchor(for: section.letter))
                                        }
                                    }
                                }
                            }
                            .padding(.top, 10)
                            .padding(.bottom, 18)
                            .padding(.leading, layout.leading)
                            .padding(.trailing, layout.trailing)
                            .frame(maxWidth: 820)
                            .frame(maxWidth: .infinity)
                        }
                        .scrollIndicators(.hidden)
                        .scrollDismissesKeyboard(.interactively)
                        .refreshable {
                            await store.refreshCurrentMode()
                        }
                        .onScrollGeometryChange(for: CGFloat.self) { scrollGeo in
                            scrollGeo.contentOffset.y
                        } action: { _, offset in
                            updateSearchBarCollapse(for: offset)
                        }
                        .overlay(alignment: .trailing) {
                            AlphabetIndexBar(
                                availableLetters: availableLetters,
                                activeLetter: $activeIndexLetter
                            ) { letter, isDragging in
                                let anchor = ActorDirectoryIndex.sectionAnchor(for: letter)
                                if isDragging {
                                    proxy.scrollTo(anchor, anchor: .top)
                                } else {
                                    withAnimation(.snappy(duration: 0.2)) {
                                        proxy.scrollTo(anchor, anchor: .top)
                                    }
                                }
                            }
                        }
                    }

                    if let letter = activeIndexLetter {
                        Text(letter)
                            .font(.system(size: 38, weight: .bold, design: .rounded))
                            .foregroundStyle(rose)
                            .frame(width: 72, height: 72)
                            .glassEffect(.regular, in: .rect(cornerRadius: 18))
                            .shadow(color: .black.opacity(0.35), radius: 14, y: 4)
                            .allowsHitTesting(false)
                            .transition(.scale(scale: 0.85).combined(with: .opacity))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var alphabetIndexBanner: some View {
        if store.alphabetSyncing {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text("正在按需加载目录（防限流串行）…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(.white.opacity(0.05), in: .rect(cornerRadius: 8))
        } else if store.alphabetTotal > 0 && !store.alphabetIsComplete {
            Button {
                store.loadMoreAlphabetBatch()
            } label: {
                HStack(spacing: 6) {
                    Text("已加载 \(store.alphabetActors.count)/\(store.alphabetTotal) 位 · 防限流按需分批")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text("加载更多")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(rose)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.white.opacity(0.05), in: .rect(cornerRadius: 8))
            }
            .buttonStyle(.plain)
        } else if store.alphabetTotal > 0 {
            Text("共 \(store.alphabetActors.count) 位 · 按姓氏 A–Z 排序")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Search Results Overlay

    private var searchResultsArea: some View {
        let results = store.mergedSearchResults(for: trimmedSearch)
        let pureASCII = ActorDirectoryIndex.isPureASCIIQuery(trimmedSearch)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    if store.searchLoading {
                        ProgressView().controlSize(.mini)
                    }
                    if let serverTotal = store.searchServerTotal, serverTotal > results.count {
                        Text("找到 \(serverTotal) 位相关演员（已显示 \(results.count) 位）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if !results.isEmpty {
                        Text("已找到 \(results.count) 位演员")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if store.searchLoading {
                        Text("正在全库搜索「\(trimmedSearch)」…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                if pureASCII {
                    Text("拼音与首字母仅匹配已加载的 \(store.localSearchPool.count) 位，输入中文可检索全库演员。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let searchError = store.searchError, !results.isEmpty {
                    Text(searchError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.12), in: .rect(cornerRadius: 8))
                }

                if results.isEmpty && !store.searchLoading {
                    ContentUnavailableView {
                        Label("未找到「\(trimmedSearch)」", systemImage: "magnifyingglass")
                    } description: {
                        Text(store.searchError ?? "试试更换关键词、简繁体或清空部分筛选条件。")
                    } actions: {
                        VStack(spacing: 10) {
                            NavigationLink(value: LibraryRoute.collection(siteSearchLink(for: trimmedSearch))) {
                                Text("全站搜索「\(trimmedSearch)」影片")
                            }
                            .buttonStyle(.glassProminent)
                            if !store.filters.isDefault {
                                Button("清空筛选重试") {
                                    store.applyFilters(ActorFilterState())
                                    store.updateSearch(query: trimmedSearch, script: library.searchScript)
                                }
                                .buttonStyle(.glass)
                            }
                        }
                    }
                    .padding(.top, 28)
                } else if !results.isEmpty {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: standardColumnMinimum, maximum: 108), spacing: 12, alignment: .top)],
                        spacing: 14
                    ) {
                        ForEach(results.enumerated(), id: \.element.id) { index, actor in
                            NavigationLink(value: LibraryRoute.collection(actor)) {
                                ActorCard(actor: actor)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(actor.name)
                            .onAppear {
                                store.preloadMoreSearchIfNeeded(currentIndex: index, totalCount: results.count)
                            }
                        }
                    }

                    searchContinuationFooter

                    NavigationLink(value: LibraryRoute.collection(siteSearchLink(for: trimmedSearch))) {
                        Label("全站搜索「\(trimmedSearch)」相关影片", systemImage: "magnifyingglass")
                            .font(.footnote.weight(.medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(.glass)
                    .padding(.top, 6)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    @ViewBuilder
    private var searchContinuationFooter: some View {
        if store.searchLoadingMore {
            ProgressView("正在载入更多结果")
                .frame(maxWidth: .infinity, minHeight: 44)
        } else if let message = store.searchLoadMoreError {
            VStack(spacing: 6) {
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Button("重试") { store.loadMoreSearch() }
                    .buttonStyle(.glass)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        } else if store.hasMoreSearchPages {
            Color.clear
                .frame(height: 32)
                .onScrollVisibilityChange(threshold: 0.05) { visible in
                    if visible { store.loadMoreSearch() }
                }
        }
    }

    // MARK: - Helpers

    private func actorErrorState(message: String) -> some View {
        let needsVerificationButton = (message.contains("拒绝接口访问") || message.contains("站点验证")) &&
            !message.contains("临时限制")
        return LoadError(
            message: message,
            retry: {
                store.detachSessionWebView()
                store.reloadAfterVerificationOrDomainSwitch(force: true)
            },
            verifySite: needsVerificationButton ? {
                sessionCatalog.activate()
                sessionCatalog.openSiteVerification()
                showingVerification = true
            } : nil
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func startSilentSessionWarmup() {
        // 静默通过独立 WKWebView 加载/刷新 /zh/stars 建立同源会话；不清空首页全局 SiteFetcher 锚点
        store.detachSessionWebView()
        let isFreshLoading = !sessionCatalog.hasWebView && sessionCatalog.state == .loading
        sessionCatalog.activate()
        if !isFreshLoading {
            sessionCatalog.refresh()
        }
    }

    private func resetSearchBarScrollState() {
        if searchBarCollapsed {
            searchBarCollapsed = false
            lastSearchBarToggleAt = .now
        }
        lastScrollOffset = 0
        scrollAnchorOffset = 0
        scrollDirection = 0
    }

    private func updateSearchBarCollapse(for offset: CGFloat) {
        guard !searchFocused, !isSearching else {
            if searchBarCollapsed {
                searchBarCollapsed = false
                lastSearchBarToggleAt = .now
            }
            lastScrollOffset = offset
            scrollAnchorOffset = offset
            scrollDirection = 0
            return
        }
        if let lastToggle = lastSearchBarToggleAt, lastToggle.duration(to: .now) < .milliseconds(320) {
            lastScrollOffset = offset
            scrollAnchorOffset = offset
            scrollDirection = 0
            return
        }

        if offset <= 12 {
            if searchBarCollapsed {
                searchBarCollapsed = false
                lastSearchBarToggleAt = .now
            }
            lastScrollOffset = offset
            scrollAnchorOffset = offset
            scrollDirection = 0
            return
        }

        let step = offset - lastScrollOffset
        if abs(step) < 0.5 { return }
        let direction = step > 0 ? 1 : -1
        if direction != scrollDirection {
            scrollDirection = direction
            scrollAnchorOffset = lastScrollOffset
        }

        let accumulated = offset - scrollAnchorOffset
        if direction > 0 && offset > 64 && accumulated >= 36 {
            if !searchBarCollapsed {
                searchBarCollapsed = true
                lastSearchBarToggleAt = .now
                scrollAnchorOffset = offset
            }
        } else if direction < 0 && accumulated <= -28 {
            if searchBarCollapsed {
                searchBarCollapsed = false
                lastSearchBarToggleAt = .now
                scrollAnchorOffset = offset
            }
        }
        lastScrollOffset = offset
    }
}

/// 底部半屏筛选面板：完整承载 GetAV 网页 `/zh/stars` 的性别、活跃度、年龄、身高与胸围筛选。
private struct ActorFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ActorFilterState
    let onApply: (ActorFilterState) -> Void

    init(initialFilters: ActorFilterState, onApply: @escaping (ActorFilterState) -> Void) {
        _draft = State(initialValue: initialFilters)
        self.onApply = onApply
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    filterGroup(title: "性别") {
                        optionGrid(ActorGender.allCases, selected: draft.gender, label: \.title) { picked in
                            draft.gender = picked
                            if picked == .male {
                                draft.bust = .all
                            }
                        }
                    }

                    filterGroup(title: "活跃度") {
                        optionGrid(ActorActiveFilter.allCases, selected: draft.active, label: \.title) { picked in
                            draft.active = picked
                        }
                    }

                    filterGroup(title: "年龄") {
                        optionGrid(ActorAgeFilter.allCases, selected: draft.age, label: \.shortTitle) { picked in
                            draft.age = picked
                        }
                    }

                    filterGroup(title: "身高（cm）") {
                        optionGrid(ActorHeightFilter.allCases, selected: draft.height, label: \.shortTitle) { picked in
                            draft.height = picked
                        }
                    }

                    if draft.gender == .female {
                        filterGroup(title: "胸围（cm）") {
                            optionGrid(ActorBustFilter.allCases, selected: draft.bust, label: \.shortTitle) { picked in
                                draft.bust = picked
                            }
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 20)
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    onApply(draft)
                    dismiss()
                } label: {
                    Text("查看结果")
                        .font(.headline)
                        .foregroundStyle(.black)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(rose, in: .capsule)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
            }
            .navigationTitle("筛选")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("重置") {
                        draft.reset()
                    }
                    .disabled(draft.isDefault)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        onApply(draft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .tint(rose)
    }

    private func filterGroup<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func optionGrid<Option: Identifiable & Equatable>(
        _ options: [Option],
        selected: Option,
        label: KeyPath<Option, String>,
        onSelect: @escaping (Option) -> Void
    ) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 132), spacing: 8)], spacing: 8) {
            ForEach(options) { option in
                let isSelected = option == selected
                Button {
                    onSelect(option)
                } label: {
                    Text(option[keyPath: label])
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? rose : .primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background(
                            isSelected ? rose.opacity(0.18) : Color.white.opacity(0.08),
                            in: .rect(cornerRadius: 10)
                        )
                        .overlay {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 10)
                                    .strokeBorder(rose.opacity(0.6), lineWidth: 1)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// 右侧 A-Z 姓氏快速定位条，支持轻点与连续滑动定位并提供触感反馈。
struct AlphabetIndexBar: View {
    let availableLetters: Set<String>
    @Binding var activeLetter: String?
    let onSelect: (String, Bool) -> Void
    @State private var lastEmitted: String?
    @State private var feedback = UISelectionFeedbackGenerator()

    private let letters = ActorDirectoryIndex.letters

    var body: some View {
        GeometryReader { geo in
            let verticalInset: CGFloat = 6
            let contentHeight = geo.size.height - verticalInset * 2
            let rowHeight = contentHeight / CGFloat(letters.count)
            ZStack(alignment: .trailing) {
                VStack(spacing: 0) {
                    ForEach(letters, id: \.self) { letter in
                        let available = availableLetters.contains(letter)
                        let highlighted = activeLetter == letter
                        Text(letter)
                            .font(.system(size: 10, weight: highlighted ? .bold : .semibold, design: .rounded))
                            .foregroundStyle(
                                highlighted ? rose : (available ? Color.primary.opacity(0.88) : Color.secondary.opacity(0.28))
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: 22)
                .padding(.vertical, verticalInset)
                .background(.ultraThinMaterial.opacity(0.65), in: .capsule)
                .padding(.trailing, 3)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
            .contentShape(.rect)
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard rowHeight > 0 else { return }
                        let rawIndex = Int(floor((value.location.y - verticalInset) / rowHeight))
                        let index = min(max(rawIndex, 0), letters.count - 1)
                        let letter = letters[index]
                        guard availableLetters.contains(letter) else { return }
                        let isDragging = lastEmitted != nil
                        if letter != lastEmitted {
                            lastEmitted = letter
                            activeLetter = letter
                            feedback.selectionChanged()
                            onSelect(letter, isDragging)
                        }
                    }
                    .onEnded { _ in
                        lastEmitted = nil
                        withAnimation(.easeOut(duration: 0.2)) {
                            activeLetter = nil
                        }
                    }
            )
            .onAppear {
                feedback.prepare()
            }
            .onDisappear {
                lastEmitted = nil
                activeLetter = nil
            }
        }
        .frame(width: 30)
        .frame(maxHeight: 496)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("姓氏字母索引")
    }
}
