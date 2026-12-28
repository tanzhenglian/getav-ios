import Combine
import Foundation
import os

enum SearchScript: String, CaseIterable {
    case traditional, simplified, simplifiedThenTraditional

    var title: String {
        switch self {
        case .traditional: return "使用繁体"
        case .simplified: return "使用简体"
        case .simplifiedThenTraditional: return "简体无结果时再搜繁体"
        }
    }

    func terms(for keyword: String) -> (first: String, fallback: String?) {
        func convert(_ identifier: String) -> String {
            keyword.applyingTransform(StringTransform(rawValue: identifier), reverse: false) ?? keyword
        }
        switch self {
        case .traditional: return (convert("Hans-Hant"), nil)
        case .simplified: return (convert("Hant-Hans"), nil)
        case .simplifiedThenTraditional:
            let simplified = convert("Hant-Hans"), traditional = convert("Hans-Hant")
            return (simplified, traditional == simplified ? nil : traditional)
        }
    }

    func collectionURLs(for url: URL) -> (first: URL, fallback: URL?) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return (url, nil) }
        func variants(for keyword: String, replacing: (String) -> URL?) -> (URL, URL?) {
            let words = terms(for: keyword)
            let first = words.first == keyword ? url : replacing(words.first) ?? url
            return (first, words.fallback.flatMap { $0 == keyword ? url : replacing($0) })
        }

        let path = parts.percentEncodedPath.components(separatedBy: "/")
        guard let index = path.lastIndex(where: { !$0.isEmpty }) else { return (url, nil) }
        if path[index].lowercased() == "search", let items = parts.queryItems,
           let field = items.firstIndex(where: { ["q", "keyword"].contains($0.name) && $0.value?.isEmpty == false }),
           let keyword = items[field].value {
            return variants(for: keyword) { term in
                var query = items
                query[field].value = term
                var updated = parts
                updated.queryItems = query
                return updated.url
            }
        }
        let collections = [
            "genre", "genres", "tag", "tags", "category", "categories",
            "label", "labels", "studio", "studios", "series", "codes",
            "director", "directors", "search"
        ]
        guard index > 0, collections.contains(path[index - 1].lowercased()),
              let keyword = path[index].removingPercentEncoding else { return (url, nil) }
        return variants(for: keyword) { term in
            let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%;"))
            guard let encoded = term.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
            var segments = path
            segments[index] = encoded
            var updated = parts
            updated.percentEncodedPath = segments.joined(separator: "/")
            return updated.url
        }
    }
}

struct WatchEntry: Codable, Identifiable, Equatable, Sendable {
    var film: Film
    let seconds: Double
    let duration: Double
    let date: Date
    var id: String { film.libraryKey }
    var resumeTime: Double { duration > 0 && duration - seconds <= 5 ? 0 : seconds }
}

@MainActor
final class FilmLibrary: ObservableObject {
    @Published private(set) var favorites: [Film]
    @Published private(set) var history: [WatchEntry]
    @Published private(set) var searchHistory: [String] {
        didSet { UserDefaults.standard.set(searchHistory, forKey: "getav.library.searchHistory") }
    }
    @Published var remembersHistory: Bool {
        didSet { UserDefaults.standard.set(remembersHistory, forKey: "getav.library.remembersHistory") }
    }
    @Published var searchScript: SearchScript {
        didSet { UserDefaults.standard.set(searchScript.rawValue, forKey: "getav.library.searchScript") }
    }

    init() {
        let defaults = UserDefaults.standard
        favorites = defaults.data(forKey: "getav.library.favorites").flatMap { try? JSONDecoder().decode([Film].self, from: $0) } ?? []
        history = defaults.data(forKey: "getav.library.history").flatMap { try? JSONDecoder().decode([WatchEntry].self, from: $0) } ?? []
        searchHistory = defaults.stringArray(forKey: "getav.library.searchHistory") ?? []
        remembersHistory = defaults.object(forKey: "getav.library.remembersHistory") as? Bool ?? true
        searchScript = defaults.string(forKey: "getav.library.searchScript").flatMap(SearchScript.init(rawValue:)) ?? .simplifiedThenTraditional
    }

    func contains(_ film: Film) -> Bool { favorites.contains { $0.libraryKey == film.libraryKey } }

    func toggle(_ film: Film) {
        if contains(film) { favorites.removeAll { $0.libraryKey == film.libraryKey } }
        else { favorites.insert(film, at: 0) }
        persist(favorites, key: "getav.library.favorites")
    }

    func resumeTime(for film: Film) -> Double {
        guard remembersHistory else { return 0 }
        return history.first { $0.id == film.libraryKey }?.resumeTime ?? 0
    }

    func record(_ film: Film, seconds: Double, duration: Double) {
        guard remembersHistory, seconds.isFinite, seconds >= 0 else { return }
        history.removeAll { $0.id == film.libraryKey }
        history.insert(WatchEntry(film: film, seconds: seconds, duration: duration, date: Date()), at: 0)
        history = Array(history.prefix(100))
        persist(history, key: "getav.library.history")
    }

    func clearHistory() {
        history = []
        persist(history, key: "getav.library.history")
    }

    func recordSearch(_ keyword: String) {
        let others = searchHistory.filter { $0.caseInsensitiveCompare(keyword) != .orderedSame }
        searchHistory = [keyword] + others.prefix(29)
    }

    func removeSearch(_ keyword: String) { searchHistory.removeAll { $0 == keyword } }

    func clearSearchHistory() { searchHistory = [] }

    func updateMetadata(from films: [Film]) {
        guard !films.isEmpty, !favorites.isEmpty || !history.isEmpty else { return }
        let incoming = Dictionary(films.map { ($0.libraryKey, $0) }, uniquingKeysWith: { first, _ in first })
        func updated(_ film: Film) -> Film {
            guard let current = incoming[film.libraryKey] else { return film }
            var result = film
            if current.title != current.code { result.title = current.title }
            if result.cover == nil, let cover = current.cover { result.cover = cover }
            result.badges = current.badges
            result.duration = current.duration
            return result
        }
        let saved = favorites.map(updated)
        if saved != favorites {
            favorites = saved
            persist(saved, key: "getav.library.favorites")
        }
        let watched = history.map { entry in
            var entry = entry
            entry.film = updated(entry.film)
            return entry
        }
        if watched != history {
            history = watched
            persist(watched, key: "getav.library.history")
        }
    }

    private let persistQueue = DispatchQueue(label: "getav.library.persist", qos: .utility)
    private let persistVersions = OSAllocatedUnfairLock(initialState: [String: UInt64]())

    private func persist<T: Encodable & Sendable>(_ value: T, key: String) {
        let version = persistVersions.withLock { versions -> UInt64 in
            let next = (versions[key] ?? 0) &+ 1
            versions[key] = next
            return next
        }
        let versions = persistVersions
        persistQueue.async {
            guard versions.withLock({ $0[key] == version }),
                  let data = try? JSONEncoder().encode(value),
                  versions.withLock({ $0[key] == version }) else { return }
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

enum PlayerPreferences {
    static let rates: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]
    static func rateLabel(_ rate: Double) -> String {
        rate.formatted(.number.precision(.fractionLength(1...2))) + "×"
    }

    static func clock(_ seconds: Double) -> String {
        let n = Int(min(max(0, seconds.isFinite ? seconds : 0), 35999999))
        return String(format: "%02d:%02d:%02d", n / 3600, n / 60 % 60, n % 60)
    }
}
