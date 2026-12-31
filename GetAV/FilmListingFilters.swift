import SwiftUI

enum FilmCensorshipFilter: String, CaseIterable, Identifiable, Sendable {
    case all = ""
    case censored = "censored"
    case uncensored = "uncensored"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .censored: "有码"
        case .uncensored: "无码"
        }
    }
}

enum FilmSubtitleMode: String, CaseIterable, Identifiable, Sendable {
    case refined = "refined"
    case all = "all"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .refined: "精校字幕"
        case .all: "全部字幕"
        }
    }
}

enum FilmDurationFilter: String, CaseIterable, Identifiable, Sendable {
    case all = ""
    case short = "short"
    case medium = "medium"
    case long = "long"
    case veryLong = "veryLong"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .short: "60 分钟以内"
        case .medium: "60–120 分钟"
        case .long: "120–240 分钟"
        case .veryLong: "240 分钟以上"
        }
    }

    var shortTitle: String {
        switch self {
        case .all: "全部"
        case .short: "<60分钟"
        case .medium: "60–120分钟"
        case .long: "120–240分钟"
        case .veryLong: "≥240分钟"
        }
    }
}

enum FilmSubtitleChannelType: String, CaseIterable, Identifiable, Sendable {
    case refined = "refined"
    case all = ""
    case machine = "machine"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .refined: "精校字幕"
        case .all: "全部字幕"
        case .machine: "机器字幕"
        }
    }
}

enum FilmCensoredSource: String, CaseIterable, Identifiable, Sendable {
    case all = ""
    case aiUncensored = "uc"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部有码"
        case .aiUncensored: "AI 去码"
        }
    }
}

enum FilmUncensoredSource: String, CaseIterable, Identifiable, Sendable {
    case all = ""
    case fc2 = "fc2"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部无码"
        case .fc2: "FC2"
        }
    }
}

struct FilmSortOption: Equatable, Identifiable, Sendable {
    let value: String
    let title: String

    var id: String { value }
}

/// 根据影片列表页 URL 路径推导上下文能力：与 GetAV 网页端保持一致的排序项、子分区与可用筛选项。
enum ListingFilterContext: Equatable, Sendable {
    case latest
    case hot
    case censored
    case uncensored
    case subtitle
    case fourK
    case search
    case starDetail
    case scoped

    private static let siteLocales: Set<String> = [
        "cn", "zh", "zh-cn", "zh-tw", "en", "ja", "ko", "ms", "th", "de", "fr", "vi", "id", "fil", "pt"
    ]

    static func resolve(from url: URL) -> ListingFilterContext? {
        var segments = url.pathComponents
            .filter { $0 != "/" }
            .map { $0.lowercased() }
        if segments.count > 1, let first = segments.first, siteLocales.contains(first) {
            segments.removeFirst()
        } else if segments.count == 1, let first = segments.first, siteLocales.contains(first) {
            return nil
        }
        guard let head = segments.first else { return nil }
        if segments.count == 1 {
            switch head {
            case "latest": return .latest
            case "hot": return .hot
            case "censored": return .censored
            case "uncensored": return .uncensored
            case "subtitle": return .subtitle
            case "4k": return .fourK
            case "search": return .search
            default: return .scoped
            }
        }
        if head == "search" {
            return .search
        }
        if head == "stars" {
            return .starDetail
        }
        return .scoped
    }

    var supportsCensorship: Bool {
        self != .censored && self != .uncensored
    }

    var supportsAIUncensored: Bool {
        self != .censored && self != .uncensored
    }

    var supportsSubtitles: Bool {
        self != .subtitle
    }

    var supports4K: Bool {
        self != .fourK
    }

    var sortQueryParameterName: String {
        switch self {
        case .starDetail: "sortBy"
        default: "sort"
        }
    }

    var defaultSortValue: String {
        switch self {
        case .latest: "releaseDate"
        case .hot: "daily"
        case .search: ""
        case .starDetail: "date"
        case .censored, .uncensored, .subtitle, .fourK, .scoped: "latest"
        }
    }

    var sortOptions: [FilmSortOption] {
        switch self {
        case .latest:
            [
                FilmSortOption(value: "uploadDate", title: "最近上传"),
                FilmSortOption(value: "releaseDate", title: "发行日期"),
                FilmSortOption(value: "contentUpdatedAt", title: "最近更新"),
                FilmSortOption(value: "popular", title: "最热"),
                FilmSortOption(value: "favorites", title: "最多收藏"),
                FilmSortOption(value: "rating", title: "最高评分")
            ]
        case .hot:
            [
                FilmSortOption(value: "daily", title: "今日热门"),
                FilmSortOption(value: "weekly", title: "本周热门"),
                FilmSortOption(value: "monthly", title: "本月热门"),
                FilmSortOption(value: "total", title: "总榜热门")
            ]
        case .search:
            [
                FilmSortOption(value: "", title: "相关度"),
                FilmSortOption(value: "latest", title: "最新"),
                FilmSortOption(value: "popular", title: "最热"),
                FilmSortOption(value: "favorites", title: "最多收藏"),
                FilmSortOption(value: "rating", title: "最高评分"),
                FilmSortOption(value: "releaseDate", title: "发行日期"),
                FilmSortOption(value: "duration", title: "时长")
            ]
        case .starDetail:
            [
                FilmSortOption(value: "date", title: "发行日期"),
                FilmSortOption(value: "latest", title: "最新"),
                FilmSortOption(value: "popular", title: "最热"),
                FilmSortOption(value: "favorites", title: "最多收藏"),
                FilmSortOption(value: "rating", title: "最高评分"),
                FilmSortOption(value: "duration", title: "时长")
            ]
        case .censored, .uncensored, .subtitle, .fourK, .scoped:
            [
                FilmSortOption(value: "latest", title: "最新"),
                FilmSortOption(value: "popular", title: "最热"),
                FilmSortOption(value: "favorites", title: "最多收藏"),
                FilmSortOption(value: "rating", title: "最高评分"),
                FilmSortOption(value: "releaseDate", title: "发行日期"),
                FilmSortOption(value: "duration", title: "时长")
            ]
        }
    }
}

/// 影片列表页筛选与排序状态，与 GetAV 网页 URL 查询参数双向同步。
struct FilmListingFilterState: Equatable, Sendable {
    enum TagKind: String, Hashable, Sendable {
        case censorship, solo, aiUncensored, subtitles, is4K, duration, year
    }

    struct ActiveTag: Identifiable, Hashable, Sendable {
        let kind: TagKind
        let title: String
        var id: TagKind { kind }
    }

    var sort = ""
    var censorship: FilmCensorshipFilter = .all
    var solo = false
    var aiUncensored = false
    var subtitles = false
    var subtitleMode: FilmSubtitleMode = .refined
    var is4K = false
    var duration: FilmDurationFilter = .all
    var year = ""

    var subtitleType: FilmSubtitleChannelType = .all
    var censoredSource: FilmCensoredSource = .all
    var uncensoredSource: FilmUncensoredSource = .all

    static let availableYears: [String] = {
        let currentYear = Calendar(identifier: .gregorian).component(.year, from: Date())
        let top = max(2026, currentYear)
        return (2019...top).reversed().map(String.init)
    }()

    private static func isTruthy(_ raw: String?) -> Bool {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return value == "1" || value == "true" || value == "yes"
    }

    static func parse(from url: URL, context: ListingFilterContext) -> FilmListingFilterState {
        var state = FilmListingFilterState()
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(for name: String) -> String? {
            items.last { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let validSortValues = Set(context.sortOptions.map(\.value))
        let rawSort: String? = switch context {
        case .starDetail:
            [value(for: "sortBy"), value(for: "sort")].compactMap { $0 }.first { !$0.isEmpty }
        default:
            value(for: "sort")
        }
        if let rawSort, !rawSort.isEmpty, validSortValues.contains(rawSort) {
            state.sort = rawSort
        } else {
            state.sort = context.defaultSortValue
        }

        if context.supportsCensorship, let raw = value(for: "censorship")?.lowercased(),
           let parsed = FilmCensorshipFilter(rawValue: raw) {
            state.censorship = parsed
        }
        state.solo = isTruthy(value(for: "solo"))
        if context.supportsAIUncensored {
            state.aiUncensored = isTruthy(value(for: "uc"))
        }
        if context.supportsSubtitles {
            let subFlag = isTruthy(value(for: "sub"))
            let subModeRaw = value(for: "subMode")?.lowercased()
            if subFlag || subModeRaw == "refined" || subModeRaw == "all" {
                state.subtitles = true
                state.subtitleMode = subModeRaw == "all" ? .all : .refined
            }
        }
        if context.supports4K {
            state.is4K = isTruthy(value(for: "4k")) || isTruthy(value(for: "is4k"))
        }
        if let rawDuration = value(for: "duration"), let parsed = FilmDurationFilter(rawValue: rawDuration) {
            state.duration = parsed
        }
        if let rawYear = value(for: "year"), !rawYear.isEmpty {
            let maxAllowedYear = max(2026, Calendar(identifier: .gregorian).component(.year, from: Date())) + 1
            if ["month", "threeMonths", "rollingYear", "older"].contains(rawYear) {
                state.year = rawYear
            } else if rawYear.count == 4, let numeric = Int(rawYear), (1990...maxAllowedYear).contains(numeric) {
                state.year = rawYear
            }
        }

        switch context {
        case .subtitle:
            if let rawType = value(for: "type")?.lowercased(),
               let parsed = FilmSubtitleChannelType(rawValue: rawType) {
                state.subtitleType = parsed
            }
        case .censored:
            if value(for: "source")?.lowercased() == FilmCensoredSource.aiUncensored.rawValue {
                state.censoredSource = .aiUncensored
            }
        case .uncensored:
            if value(for: "source")?.lowercased() == FilmUncensoredSource.fc2.rawValue {
                state.uncensoredSource = .fc2
            }
        default:
            break
        }

        return state
    }

    static func yearDisplayTitle(_ raw: String) -> String {
        switch raw {
        case "month": "近 1 个月"
        case "threeMonths": "近 3 个月"
        case "rollingYear": "近 1 年"
        case "older": "更早"
        default: "\(raw)年"
        }
    }

    func activeTags(for context: ListingFilterContext) -> [ActiveTag] {
        var tags: [ActiveTag] = []
        if context.supportsCensorship && censorship != .all {
            tags.append(ActiveTag(kind: .censorship, title: censorship.title))
        }
        if solo {
            tags.append(ActiveTag(kind: .solo, title: "单人作品"))
        }
        if context.supportsAIUncensored && aiUncensored {
            tags.append(ActiveTag(kind: .aiUncensored, title: "AI 去码"))
        }
        if context.supportsSubtitles && subtitles {
            let label = subtitleMode == .all ? "全部字幕" : "中文字幕"
            tags.append(ActiveTag(kind: .subtitles, title: label))
        }
        if context.supports4K && is4K {
            tags.append(ActiveTag(kind: .is4K, title: "4K"))
        }
        if duration != .all {
            tags.append(ActiveTag(kind: .duration, title: duration.shortTitle))
        }
        if !year.isEmpty {
            tags.append(ActiveTag(kind: .year, title: Self.yearDisplayTitle(year)))
        }
        return tags
    }

    func activeFilterCount(for context: ListingFilterContext) -> Int {
        activeTags(for: context).count
    }

    mutating func clear(_ kind: TagKind) {
        switch kind {
        case .censorship: censorship = .all
        case .solo: solo = false
        case .aiUncensored: aiUncensored = false
        case .subtitles:
            subtitles = false
            subtitleMode = .refined
        case .is4K: is4K = false
        case .duration: duration = .all
        case .year: year = ""
        }
    }

    mutating func resetFilters() {
        censorship = .all
        solo = false
        aiUncensored = false
        subtitles = false
        subtitleMode = .refined
        is4K = false
        duration = .all
        year = ""
    }

    func applying(to baseURL: URL, context: ListingFilterContext) -> URL {
        guard var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        var managedKeys: Set<String> = [
            "page", "sort", "censorship", "solo", "uc", "sub", "subMode", "4k", "is4k", "duration", "year"
        ]
        if context == .subtitle { managedKeys.insert("type") }
        if context == .censored || context == .uncensored { managedKeys.insert("source") }
        if context == .starDetail { managedKeys.insert("sortBy") }

        var items = (parts.queryItems ?? []).filter { !managedKeys.contains($0.name) }

        switch context {
        case .subtitle:
            if subtitleType != .all {
                items.append(URLQueryItem(name: "type", value: subtitleType.rawValue))
            }
        case .censored:
            if censoredSource != .all {
                items.append(URLQueryItem(name: "source", value: censoredSource.rawValue))
            }
        case .uncensored:
            if uncensoredSource != .all {
                items.append(URLQueryItem(name: "source", value: uncensoredSource.rawValue))
            }
        default:
            break
        }

        if !sort.isEmpty {
            items.append(URLQueryItem(name: context.sortQueryParameterName, value: sort))
        }
        if context.supportsCensorship && censorship != .all {
            items.append(URLQueryItem(name: "censorship", value: censorship.rawValue))
        }
        if solo {
            items.append(URLQueryItem(name: "solo", value: "1"))
        }
        if context.supportsAIUncensored && aiUncensored {
            items.append(URLQueryItem(name: "uc", value: "1"))
        }
        if context.supportsSubtitles && subtitles {
            items.append(URLQueryItem(name: "sub", value: "1"))
            if subtitleMode == .all {
                items.append(URLQueryItem(name: "subMode", value: "all"))
            }
        }
        if context.supports4K && is4K {
            items.append(URLQueryItem(name: "4k", value: "1"))
        }
        if duration != .all {
            items.append(URLQueryItem(name: "duration", value: duration.rawValue))
        }
        if !year.isEmpty {
            items.append(URLQueryItem(name: "year", value: year))
        }

        parts.queryItems = items.isEmpty ? nil : items
        parts.fragment = nil
        return parts.url ?? baseURL
    }
}

/// 影片列表页顶部排序 + 筛选工具栏，与演员页视觉规范保持一致。
struct FilmListingFilterBar: View {
    let context: ListingFilterContext
    let state: FilmListingFilterState
    let onSelectSort: (String) -> Void
    let onUpdateState: (FilmListingFilterState) -> Void
    let onOpenFilterSheet: () -> Void

    @Namespace private var sortTabNamespace

    private var activeTags: [FilmListingFilterState.ActiveTag] {
        state.activeTags(for: context)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 16) {
                        ForEach(context.sortOptions) { option in
                            let selected = state.sort == option.value
                            Button {
                                withAnimation(.snappy(duration: 0.2)) {
                                    onSelectSort(option.value)
                                }
                            } label: {
                                VStack(spacing: 5) {
                                    Text(option.title)
                                        .font(.subheadline.weight(selected ? .semibold : .regular))
                                        .foregroundStyle(selected ? rose : .secondary)
                                        .lineLimit(1)
                                    ZStack {
                                        Color.clear.frame(height: 2)
                                        if selected {
                                            Capsule()
                                                .fill(rose)
                                                .frame(height: 2)
                                                .matchedGeometryEffect(id: "filmListingSortUnderline", in: sortTabNamespace)
                                        }
                                    }
                                }
                                .frame(minHeight: 44)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.trailing, 8)
                }

                Divider()
                    .frame(height: 18)
                    .overlay(.white.opacity(0.12))
                    .padding(.horizontal, 4)

                Button(action: onOpenFilterSheet) {
                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.caption.weight(.semibold))
                        Text("筛选")
                            .font(.subheadline.weight(!activeTags.isEmpty ? .semibold : .regular))
                        if !activeTags.isEmpty {
                            Text("\(activeTags.count)")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(.black)
                                .frame(minWidth: 16, minHeight: 16)
                                .padding(.horizontal, 3)
                                .background(rose, in: .capsule)
                        }
                    }
                    .foregroundStyle(!activeTags.isEmpty ? rose : .primary)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(activeTags.isEmpty ? "筛选" : "筛选，已选 \(activeTags.count) 项")
            }

            channelSubModeBar

            if !activeTags.isEmpty {
                activeFilterChipsBar
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .background(ink)
    }

    @ViewBuilder
    private var channelSubModeBar: some View {
        switch context {
        case .subtitle:
            subModePills(
                options: FilmSubtitleChannelType.allCases,
                selected: state.subtitleType,
                label: \.title
            ) { picked in
                var updated = state
                updated.subtitleType = picked
                onUpdateState(updated)
            }
        case .censored:
            subModePills(
                options: FilmCensoredSource.allCases,
                selected: state.censoredSource,
                label: \.title
            ) { picked in
                var updated = state
                updated.censoredSource = picked
                onUpdateState(updated)
            }
        case .uncensored:
            subModePills(
                options: FilmUncensoredSource.allCases,
                selected: state.uncensoredSource,
                label: \.title
            ) { picked in
                var updated = state
                updated.uncensoredSource = picked
                onUpdateState(updated)
            }
        default:
            EmptyView()
        }
    }

    private func subModePills<Option: Identifiable & Equatable>(
        options: [Option],
        selected: Option,
        label: KeyPath<Option, String>,
        onSelect: @escaping (Option) -> Void
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(options) { option in
                    let isSelected = option == selected
                    Button {
                        onSelect(option)
                    } label: {
                        Text(option[keyPath: label])
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? .black : .primary)
                            .padding(.horizontal, 12)
                            .frame(height: 30)
                            .background(
                                isSelected ? rose : Color.white.opacity(0.08),
                                in: .capsule
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var activeFilterChipsBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(activeTags) { tag in
                        Button {
                            var updated = state
                            updated.clear(tag.kind)
                            onUpdateState(updated)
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
                var cleared = state
                cleared.resetFilters()
                onUpdateState(cleared)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(minHeight: 28)
        }
    }
}

/// 底部半屏筛选面板：完整映射 GetAV 网页影片列表的分类、标签、字幕精度、时长与发行年份。
struct FilmListingFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    let context: ListingFilterContext
    @State private var draft: FilmListingFilterState
    let onApply: (FilmListingFilterState) -> Void

    init(
        context: ListingFilterContext,
        initialState: FilmListingFilterState,
        onApply: @escaping (FilmListingFilterState) -> Void
    ) {
        self.context = context
        _draft = State(initialValue: initialState)
        self.onApply = onApply
    }

    private var hasActiveFilters: Bool {
        draft.activeFilterCount(for: context) > 0
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if context.supportsCensorship {
                        filterGroup(title: "分类") {
                            optionGrid(FilmCensorshipFilter.allCases, selected: draft.censorship, label: \.title) { picked in
                                draft.censorship = picked
                            }
                        }
                    }

                    filterGroup(title: "特征标签（可多选）") {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 94, maximum: 150), spacing: 8)], spacing: 8) {
                            toggleChip(title: "单人作品", isSelected: draft.solo) {
                                draft.solo.toggle()
                            }
                            if context.supportsAIUncensored {
                                toggleChip(title: "AI 去码", isSelected: draft.aiUncensored) {
                                    draft.aiUncensored.toggle()
                                }
                            }
                            if context.supportsSubtitles {
                                toggleChip(title: "中文字幕", isSelected: draft.subtitles) {
                                    draft.subtitles.toggle()
                                    if !draft.subtitles {
                                        draft.subtitleMode = .refined
                                    }
                                }
                            }
                            if context.supports4K {
                                toggleChip(title: "4K 超清", isSelected: draft.is4K) {
                                    draft.is4K.toggle()
                                }
                            }
                        }
                    }

                    if context.supportsSubtitles && draft.subtitles {
                        filterGroup(title: "字幕精度") {
                            optionGrid(FilmSubtitleMode.allCases, selected: draft.subtitleMode, label: \.title) { picked in
                                draft.subtitleMode = picked
                            }
                        }
                    }

                    filterGroup(title: "影片时长") {
                        optionGrid(FilmDurationFilter.allCases, selected: draft.duration, label: \.shortTitle) { picked in
                            draft.duration = picked
                        }
                    }

                    filterGroup(title: "发行年份") {
                        let yearOptions = [""] + FilmListingFilterState.availableYears
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 120), spacing: 8)], spacing: 8) {
                            ForEach(yearOptions, id: \.self) { year in
                                let isSelected = draft.year == year
                                toggleChip(title: year.isEmpty ? "全部" : year, isSelected: isSelected) {
                                    draft.year = year
                                }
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
                        draft.resetFilters()
                    }
                    .disabled(!hasActiveFilters)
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
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 94, maximum: 144), spacing: 8)], spacing: 8) {
            ForEach(options) { option in
                toggleChip(title: option[keyPath: label], isSelected: option == selected) {
                    onSelect(option)
                }
            }
        }
    }

    private func toggleChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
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
