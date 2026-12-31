import SwiftUI
import UIKit

private enum LibraryTab: Hashable {
    case home, discover, favorites, mine, search
}

private struct SubmittedSearch {
    let keyword: String
    let results: Catalog
}

struct LibraryTabs: View {
    @ObservedObject var catalog: Catalog
    @ObservedObject private var siteSettings = SiteSettings.shared
    @StateObject private var library = FilmLibrary()
    @Environment(\.horizontalSizeClass) private var contentSizeClass
    @State private var tab = LibraryTab.home
    @StateObject private var previews = CardPreviewSelection()
    @State private var query = ""
    @State private var submitted: SubmittedSearch?
    @State private var queryBeforeDetail: String?
    @State private var homeHasStack = false

    var body: some View {
        TabView(selection: $tab) {
            Tab("首页", systemImage: "house", value: .home) {
                tabPage(onStackDepthChange: { homeHasStack = $0 > 0 }) { open in
                    HomeView(catalog: catalog, openDetail: open)
                }
            }
            Tab("发现", systemImage: "safari", value: .discover) {
                tabPage { _ in
                    DiscoverView(catalog: catalog) {
                        tab = .home
                        catalog.openSiteVerification()
                    }
                }
            }
            Tab("收藏", systemImage: "heart", value: .favorites) {
                tabPage { open in FavoritesView(openDetail: open) }
            }
            Tab("我的", systemImage: "person.crop.circle", value: .mine) {
                tabPage(resetsOnDomainSwitch: false) { open in MineView(openDetail: open) }
            }
            Tab(value: .search, role: .search) {
                tabPage { open in
                    FilmSearchView(catalog: catalog, query: query, submitted: submitted, search: performSearch) { film in
                        queryBeforeDetail = query
                        open(film)
                    }
                    .toolbar(.visible, for: .tabBar)
                    .onAppear {
                        if let previous = queryBeforeDetail {
                            query = previous
                            queryBeforeDetail = nil
                        }
                    }
                }
                .searchable(text: $query, prompt: "片名或番号")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit(of: .search) { performSearch(query) }
            }
        }
        .tabViewStyle(.tabBarOnly)
        .tabBarMinimizeBehavior(.never)
        .environment(\.horizontalSizeClass, .compact)
        .tint(rose)
        .environment(\.homeCovers, HomeCovers.shared)
        .environmentObject(library)
        .environmentObject(previews)
        .task {
            DomainAutoSelector.shared.probeAtStartupIfAuto {
                tab == .home && !homeHasStack && submitted == nil
            }
        }
        .onChange(of: tab) { _, _ in
            previews.active.removeAll()
        }
        .onChange(of: siteSettings.activeHost) { _, _ in
            submitted = nil
            catalog.switchHomeDomain(to: Site.home)
        }
        .onChange(of: query) { _, value in
            if queryBeforeDetail == nil && value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                submitted = nil
            }
        }
    }

    private func performSearch(_ value: String) {
        let keyword = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        query = keyword
        let terms = library.searchScript.terms(for: keyword)
        let results = Catalog(url: catalog.searchURL(for: terms.first),
                              fallbackSearchURL: terms.fallback.map { catalog.searchURL(for: $0) })
        submitted = SubmittedSearch(keyword: keyword, results: results)
        library.recordSearch(keyword)
    }

    private func tabPage<Content: View>(
        resetsOnDomainSwitch: Bool = true,
        onStackDepthChange: ((Int) -> Void)? = nil,
        @ViewBuilder _ content: @escaping (@escaping (Film) -> Void) -> Content
    ) -> some View {
        LibraryPage(
            resetsOnDomainSwitch: resetsOnDomainSwitch,
            onStackDepthChange: onStackDepthChange,
            content: content
        )
        .environment(\.horizontalSizeClass, contentSizeClass)
    }
}

enum LibraryRoute: Hashable {
    case detail(Film)
    case collection(CatalogLink)
    case directory(CatalogLink, CatalogPage)
}

private struct LibraryPage<Content: View>: View {
    let resetsOnDomainSwitch: Bool
    let onStackDepthChange: ((Int) -> Void)?
    let content: (@escaping (Film) -> Void) -> Content
    @ObservedObject private var siteSettings = SiteSettings.shared
    @EnvironmentObject private var library: FilmLibrary
    @EnvironmentObject private var previews: CardPreviewSelection
    @State private var path: [LibraryRoute] = []

    private func push(_ route: LibraryRoute) {
        path.append(route)
    }

    var body: some View {
        NavigationStack(path: $path) {
            content { push(.detail($0)) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ink.ignoresSafeArea())
                .navigationDestination(for: LibraryRoute.self) { route in
                    switch route {
                    case .detail(let film):
                        FilmDetail(film: film, openDetail: { push(.detail($0)) }, openCollection: { push(.collection($0)) })
                    case .collection(let link):
                        RemoteListing(url: link.url, script: library.searchScript, openDetail: { push(.detail($0)) })
                            .navigationTitle(link.name).navigationBarTitleDisplayMode(.inline)
                    case .directory(let link, .actors):
                        ActorsDirectoryView(link: link)
                    case .directory(let link, let page):
                        DirectoryListing(link: link, page: page)
                    }
                }
        }
        .onChange(of: path) { _, next in
            previews.active.removeAll()
            onStackDepthChange?(next.count)
        }
        .onChange(of: siteSettings.activeHost) { _, _ in
            if resetsOnDomainSwitch && !path.isEmpty {
                path.removeAll()
            }
        }
    }
}

struct FavoriteAction: View {
    @EnvironmentObject private var library: FilmLibrary
    let film: Film
    var body: some View {
        Button(library.contains(film) ? "取消收藏" : "收藏影片",
               systemImage: library.contains(film) ? "heart.slash" : "heart") { library.toggle(film) }
    }
}

@MainActor
private final class WaterfallAllocator {
    private var assignedColumn: [URL: Int] = [:]
    private var lastColumns = 0
    private var lastFirstID: URL?
    private var lockedWidth: CGFloat = 0
    private var lockedFontSize: CGFloat = 0
    private var titleHeightCache: [String: CGFloat] = [:]

    func buckets(for films: [Film], columns: Int, gridWidth: CGFloat) -> [[(Int, Film)]] {
        let count = max(1, columns)
        guard !films.isEmpty else {
            reset(columns: count, firstID: nil)
            return Array(repeating: [], count: count)
        }
        let firstID = films.first?.id
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let hasMeasuredWidth = gridWidth > 0

        if count != lastColumns || firstID != lastFirstID {
            reset(columns: count, firstID: firstID)
        } else if hasMeasuredWidth && (lockedWidth == 0 || abs(gridWidth - lockedWidth) > 24) {
            reset(columns: count, firstID: firstID)
        } else if lockedFontSize > 0 && abs(font.pointSize - lockedFontSize) > 0.5 {
            reset(columns: count, firstID: firstID)
        } else if !assignedColumn.isEmpty {
            let currentIDs = Set(films.map(\.id))
            if !assignedColumn.keys.allSatisfy(currentIDs.contains) {
                reset(columns: count, firstID: firstID)
            }
        }

        if hasMeasuredWidth && lockedWidth == 0 {
            lockedWidth = gridWidth
            lockedFontSize = font.pointSize
        }

        let effectiveWidth = hasMeasuredWidth ? gridWidth : (count == 3 ? 760 : 354)
        let columnWidth = max(110, (effectiveWidth - CGFloat(count - 1) * 10) / CGFloat(count))
        let maxTitleHeight = ceil(font.lineHeight * 2.0)
        let cardBaseHeight = columnWidth * 9.0 / 16.0 + 8.0 + 12.0

        var buckets = Array(repeating: [(Int, Film)](), count: count)
        var heights = Array(repeating: CGFloat(0), count: count)

        for (index, film) in films.enumerated() {
            let cardHeight = cardBaseHeight + measuredTitleHeight(
                film.title,
                width: columnWidth,
                font: font,
                maxHeight: maxTitleHeight
            )
            let column: Int
            if hasMeasuredWidth, let locked = assignedColumn[film.id], locked < count {
                column = locked
            } else {
                var shortest = 0
                for candidate in 1..<count where heights[candidate] < heights[shortest] {
                    shortest = candidate
                }
                if hasMeasuredWidth {
                    assignedColumn[film.id] = shortest
                }
                column = shortest
            }
            buckets[column].append((index, film))
            heights[column] += cardHeight
        }
        return buckets
    }

    private func reset(columns: Int, firstID: URL?) {
        assignedColumn.removeAll(keepingCapacity: true)
        lastColumns = columns
        lastFirstID = firstID
        lockedWidth = 0
        lockedFontSize = 0
    }

    private func measuredTitleHeight(_ title: String, width: CGFloat, font: UIFont, maxHeight: CGFloat) -> CGFloat {
        let key = "\(Int(width.rounded()))|\(Int((font.pointSize * 10).rounded()))|\(title)"
        if let cached = titleHeightCache[key] { return cached }
        let rect = (title as NSString).boundingRect(
            with: CGSize(width: width, height: maxHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        let measured = min(maxHeight, max(ceil(font.lineHeight), ceil(rect.height)))
        if titleHeightCache.count >= 512 {
            titleHeightCache.removeAll(keepingCapacity: true)
        }
        titleHeightCache[key] = measured
        return measured
    }
}

struct FilmGrid: View {
    @Environment(\.homeCovers) private var covers
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var gridWidth: CGFloat = 0
    @State private var allocator = WaterfallAllocator()
    let films: [Film]
    var tracksPages = false
    let openDetail: (Film) -> Void
    var onApproachEnd: ((Int, Int) -> Void)? = nil

    private var columnCount: Int {
        sizeClass == .regular ? 3 : 2
    }

    var body: some View {
        let _ = dynamicTypeSize
        let buckets = allocator.buckets(for: films, columns: columnCount, gridWidth: gridWidth)
        HStack(alignment: .top, spacing: 10) {
            ForEach(0..<buckets.count, id: \.self) { column in
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(buckets[column], id: \.1.id) { index, film in
                        let next = index + HomeCovers.lookAhead
                        let target = next < films.count ? films[next].cover : nil
                        FilmTile(film: film, openDetail: openDetail).id(film.id)
                            .onAppear {
                                onApproachEnd?(index, films.count)
                            }
                            .task(id: target, priority: .utility) {
                                guard let target, !Task.isCancelled else { return }
                                _ = await (covers ?? .shared).image(target, bucket: .card, priority: .utility)
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
                .scrollTargetLayout(isEnabled: tracksPages)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if abs(width - gridWidth) >= 1 { gridWidth = width }
        }
    }
}

struct CatalogSurface<Content: View>: View {
    @ObservedObject var catalog: Catalog
    @EnvironmentObject private var library: FilmLibrary
    @State private var showingSite = false
    var loadingLabel = "正在载入影片"
    @ViewBuilder let content: () -> Content

    var body: some View {
        let hasPreviousRecommendations = catalog.isRecommendationFeed && !catalog.displayFilms.isEmpty
        ZStack {
            // 已创建的 WebView 置于不透明底层，保持全屏视口尺寸以便准确测量 gateRect，验证弹窗弹出时自动让位。
            if (catalog.isRecommendationFeed || catalog.hasActiveWebView) && !showingSite {
                SiteView(webView: catalog.webView)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            switch catalog.state {
            case .website where !hasPreviousRecommendations:
                ContentUnavailableView {
                    Label("需要站点安全验证", systemImage: "checkmark.shield")
                } description: {
                    Text("请在弹窗中完成安全验证，完成后将自动载入影片。")
                } actions: {
                    Button("打开安全验证") {
                        catalog.openSiteVerification()
                        showingSite = true
                    }.buttonStyle(.glassProminent)
                }
            case .loading where !hasPreviousRecommendations:
                ink.overlay { ProgressView(loadingLabel) }
            case .error(let message) where !hasPreviousRecommendations:
                if catalog.isRetrying { ProgressView("正在重新连接") }
                else {
                    LoadError(message: message, retry: catalog.open)
                }
            default:
                content().frame(maxWidth: .infinity, maxHeight: .infinity).background(ink)
            }
            if showingSite {
                CenteredVerificationOverlay(catalog: catalog) {
                    showingSite = false
                }
                .transition(.opacity)
                .zIndex(50)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showingSite)
        .onChange(of: showingSite, initial: true) { _, presented in
            catalog.isVerificationPresented = presented
        }
        .onChange(of: catalog.verificationSheetNonce) { _, _ in
            if catalog.needsSiteVerification { showingSite = true }
        }
        .onChange(of: catalog.needsSiteVerification, initial: true) { _, needs in
            if needs {
                showingSite = true
            } else if showingSite {
                Task { @MainActor in
                    if !catalog.needsSiteVerification { showingSite = false }
                }
            }
        }
        .onChange(of: catalog.films, initial: true) { _, films in library.updateMetadata(from: films) }
    }
}

private struct RemoteListing: View {
    @StateObject private var catalog: Catalog
    let openDetail: (Film) -> Void

    init(url: URL, script: SearchScript, openDetail: @escaping (Film) -> Void) {
        let resolvedURL = Site.rewritingToActiveHost(url)
        let urls = script.collectionURLs(for: resolvedURL)
        _catalog = StateObject(wrappedValue: Catalog(url: urls.first, fallbackSearchURL: urls.fallback))
        self.openDetail = openDetail
    }

    var body: some View { ListingResults(catalog: catalog, openDetail: openDetail) }
}

private struct ListingResults: View {
    @ObservedObject var catalog: Catalog
    let openDetail: (Film) -> Void
    @State private var filterState: FilmListingFilterState
    @State private var showingFilters = false

    init(catalog: Catalog, openDetail: @escaping (Film) -> Void) {
        self.catalog = catalog
        self.openDetail = openDetail
        if let context = ListingFilterContext.resolve(from: catalog.currentListingURL) {
            _filterState = State(initialValue: FilmListingFilterState.parse(from: catalog.currentListingURL, context: context))
        } else {
            _filterState = State(initialValue: FilmListingFilterState())
        }
    }

    private var filterContext: ListingFilterContext? {
        ListingFilterContext.resolve(from: catalog.currentListingURL)
    }

    private var activeFilterCount: Int {
        guard let filterContext else { return 0 }
        return filterState.activeFilterCount(for: filterContext)
    }

    private func syncFilterState(from url: URL) {
        guard let context = ListingFilterContext.resolve(from: url) else { return }
        let parsed = FilmListingFilterState.parse(from: url, context: context)
        if parsed != filterState {
            filterState = parsed
        }
    }

    private func applyFilterState(_ next: FilmListingFilterState) {
        guard let context = filterContext else { return }
        filterState = next
        let targetURL = next.applying(to: catalog.currentListingURL, context: context)
        catalog.applyListingURL(targetURL)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let filterContext {
                FilmListingFilterBar(
                    context: filterContext,
                    state: filterState,
                    onSelectSort: { sortValue in
                        var updated = filterState
                        updated.sort = sortValue
                        applyFilterState(updated)
                    },
                    onUpdateState: applyFilterState,
                    onOpenFilterSheet: { showingFilters = true }
                )
                Divider().overlay(.white.opacity(0.08))
            }

            CatalogSurface(catalog: catalog) {
                CatalogResultsScroll(catalog: catalog) {
                    if catalog.films.isEmpty && catalog.cursor == nil {
                        ContentUnavailableView {
                            Label(activeFilterCount > 0 ? "没有符合筛选条件的影片" : "没有找到影片", systemImage: "magnifyingglass")
                        } description: {
                            Text(activeFilterCount > 0 ? "可以调整或清空当前筛选条件。" : "试试其他片名或番号。")
                        } actions: {
                            if activeFilterCount > 0 {
                                Button("重置筛选") {
                                    var cleared = filterState
                                    cleared.resetFilters()
                                    applyFilterState(cleared)
                                }
                                .buttonStyle(.glass)
                            }
                        }
                    } else {
                        FilmGrid(films: catalog.films, tracksPages: true, openDetail: openDetail) { index, total in
                            catalog.preloadMoreIfNeeded(currentIndex: index, totalCount: total)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ink.ignoresSafeArea())
        .sheet(isPresented: $showingFilters) {
            if let filterContext {
                FilmListingFilterSheet(context: filterContext, initialState: filterState) { updated in
                    applyFilterState(updated)
                }
            }
        }
        .onAppear {
            syncFilterState(from: catalog.currentListingURL)
            catalog.activate()
        }
        .onChange(of: catalog.currentListingURL) { _, nextURL in
            syncFilterState(from: nextURL)
        }
        .onDisappear { catalog.deactivate() }
    }
}

struct CatalogContinuation: View {
    @ObservedObject var catalog: Catalog

    var body: some View {
        if let cursor = catalog.cursor {
            Group {
                switch catalog.continuation {
                case .idle:
                    Color.clear.frame(height: 36).accessibilityHidden(true)
                        .onScrollVisibilityChange(threshold: 0.05) { visible in
                            if visible { catalog.activate(); catalog.loadMore() }
                        }
                        .id(cursor)
                case .loading:
                    ProgressView("正在载入更多").frame(minHeight: 44)
                case .failed(let message):
                    if catalog.isRetrying { ProgressView("正在重新连接") }
                    else {
                        VStack(spacing: 6) {
                            Text(message).font(.footnote).foregroundStyle(.secondary)
                            Button("重试", action: { catalog.loadMore(retrying: true) }).buttonStyle(.glass)
                        }
                    }
                case .verify:
                    Button("完成站点验证以继续浏览") { catalog.openSiteVerification() }.buttonStyle(.glass)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }
}

/// 居中极简验证浮层（垂直正中）：检测到 Cloudflare 验证框时仅裁切露出原始验证框；非标准验证页自动退回带操作栏的紧凑卡片。
struct CenteredVerificationOverlay: View {
    @ObservedObject var catalog: Catalog
    let dismiss: () -> Void

    private var compactCropRect: CGRect? {
        guard let rect = catalog.gateRect else { return nil }
        guard rect.width >= 160, rect.height >= 40, rect.height <= 140 else { return nil }
        return rect.cgRect
    }

    var body: some View {
        GeometryReader { geo in
            let maxCropWidth = max(280, geo.size.width - 24)
            ZStack {
                Color.black.opacity(0.58)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture(perform: dismiss)

                Group {
                    if let crop = compactCropRect, crop.width <= maxCropWidth {
                        let boxWidth = max(280, crop.width)
                        let boxHeight = max(62, crop.height)
                        SiteView(webView: catalog.webView, cropRect: crop)
                            .frame(width: boxWidth, height: boxHeight)
                            .clipShape(.rect(cornerRadius: 8))
                            .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
                    } else {
                        let fallbackWidth = min(geo.size.width * 0.90, 440)
                        let fallbackHeight = min(geo.size.height * 0.72, 560)
                        VStack(spacing: 0) {
                            HStack {
                                Text("站点访问确认")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Button("刷新") { catalog.refresh() }
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(rose)
                                Button("关闭", action: dismiss)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color(uiColor: .secondarySystemBackground))
                            Divider()
                            SiteView(webView: catalog.webView)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .frame(width: fallbackWidth, height: fallbackHeight)
                        .clipShape(.rect(cornerRadius: 18))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .strokeBorder(.white.opacity(0.14))
                                .allowsHitTesting(false)
                        }
                        .shadow(color: .black.opacity(0.45), radius: 22, y: 8)
                    }
                }
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
    }
}

private struct DiscoverView: View {
    @ObservedObject var catalog: Catalog
    let onOpenVerification: () -> Void
    @State private var expandedGroup: String?

    private static let outerChannelSlugs: Set<String> = [
        "hot", "latest", "censored", "uncensored", "subtitle", "4k",
        "stars", "genres", "studios", "series", "codes", "directors"
    ]

    private static let nonFilmSlugs: Set<String> = [
        "contact", "feedback", "cookie-policy", "content-policy",
        "terms", "privacy", "dmca", "report-abuse", "about", "faq",
        "help", "support", "login", "register", "account", "profile",
        "settings", "library", "games", "feed.xml", "sitemap.xml"
    ]

    private static let siteLocales: Set<String> = [
        "cn", "zh", "zh-cn", "zh-tw", "en", "ja", "ko", "ms", "th", "de", "fr", "vi", "id", "fil", "pt"
    ]

    private var displayedNavigationGroups: [NavigationGroup] {
        let source = catalog.navigationGroups
        return source.enumerated().compactMap { index, group in
            if group.children.isEmpty {
                guard let url = group.url else { return nil }
                return (Self.isNonFilmURL(url) || Self.duplicatesOuterEntry(url)) ? nil : group
            }
            let laterKeys = Set(source.dropFirst(index + 1).flatMap { nextGroup in
                let links = nextGroup.children.map(\.url) + (nextGroup.url.map { [$0] } ?? [])
                return links.map(Self.canonicalRouteKey)
            })
            let uniqueChildren = group.children.filter { child in
                !Self.isNonFilmURL(child.url) &&
                    !Self.duplicatesOuterEntry(child.url) &&
                    !laterKeys.contains(Self.canonicalRouteKey(child.url))
            }
            guard !uniqueChildren.isEmpty else { return nil }
            return NavigationGroup(name: group.name, url: group.url, children: uniqueChildren)
        }
    }

    private static func normalizedSegments(_ url: URL) -> [String] {
        var segments = url.pathComponents
            .filter { $0 != "/" }
            .map { $0.lowercased() }
        if segments.count > 1, let first = segments.first, siteLocales.contains(first) {
            segments.removeFirst()
        }
        return segments
    }

    private static func isNonFilmURL(_ url: URL) -> Bool {
        let segments = normalizedSegments(url)
        guard !segments.isEmpty else { return true }
        return segments.contains { nonFilmSlugs.contains($0) }
    }

    private static func canonicalRouteKey(_ url: URL) -> String {
        let path = normalizedSegments(url).joined(separator: "/")
        if let query = url.query, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return path
    }

    private static func duplicatesOuterEntry(_ url: URL) -> Bool {
        let segments = normalizedSegments(url)
        guard segments.count == 1, outerChannelSlugs.contains(segments[0]) else { return false }
        let slug = segments[0]
        let query = url.query ?? ""
        return query.isEmpty ||
            (slug == "latest" && query.contains("sort=uploadDate")) ||
            (slug == "censored" && query.contains("source=uc")) ||
            (slug == "subtitle" && query.contains("type=refined"))
    }

    var body: some View {
        let groups = displayedNavigationGroups
        List {
            Section {
                channelRow(.recent, icon: "clock.arrow.circlepath")
                channelRow(.hot, icon: "flame")
            }

            Section("片库专区") {
                channelRow(.censored, icon: "play.rectangle")
                channelRow(.uncensored, icon: "eye")
                channelRow(.uncensoredLeak, icon: "sparkles")
                channelRow(.subtitle, icon: "captions.bubble")
                channelRow(.fourK, icon: "4k.tv")
            }

            if !groups.isEmpty {
                Section("影片分类") {
                    ForEach(groups) { group in
                        if group.children.isEmpty, let url = group.url {
                            NavigationLink(value: route(for: CatalogLink(name: group.name, url: url))) {
                                Label(group.name, systemImage: icon(for: group))
                            }
                        } else {
                            DisclosureGroup(isExpanded: expansionBinding(for: group.id)) {
                                ForEach(group.children) { child in
                                    NavigationLink(value: route(for: child)) {
                                        Text(child.name)
                                    }
                                }
                            } label: {
                                Label(group.name, systemImage: icon(for: group))
                            }
                        }
                    }
                }
            } else if catalog.state == .loading {
                Section("影片分类") {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在读取站点分类")
                            .foregroundStyle(.secondary)
                    }
                }
            } else if catalog.state == .website {
                Section("影片分类") {
                    Button(action: onOpenVerification) {
                        Label("前往首页完成站点验证以加载分类", systemImage: "checkmark.shield")
                    }
                }
            }

            Section("索引目录") {
                directoryRow(.actors, page: .actors, icon: "person.2")
                directoryRow(.tags, page: .tags, icon: "tag")
                directoryRow(.studios, page: .tags, icon: "building.2")
                directoryRow(.series, page: .tags, icon: "square.grid.2x2")
                directoryRow(.codes, page: .tags, icon: "number")
                directoryRow(.directors, page: .tags, icon: "person.crop.square")
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("发现")
        .onAppear {
            if catalog.navigationGroups.isEmpty {
                catalog.activate(owner: "discover")
            }
        }
        .onDisappear {
            catalog.deactivate(owner: "discover")
        }
    }

    private func channelRow(_ channel: BrowseChannel, icon: String) -> some View {
        NavigationLink(value: LibraryRoute.collection(catalog.link(to: channel))) {
            Label(channel.title, systemImage: icon)
        }
    }

    private func directoryRow(_ channel: BrowseChannel, page: CatalogPage, icon: String) -> some View {
        NavigationLink(value: LibraryRoute.directory(catalog.link(to: channel), page)) {
            Label(channel.title, systemImage: icon)
        }
    }

    private func expansionBinding(for id: String) -> Binding<Bool> {
        Binding(
            get: { expandedGroup == id },
            set: { isExpanded in
                withAnimation(.snappy(duration: 0.22)) {
                    if isExpanded {
                        expandedGroup = id
                    } else if expandedGroup == id {
                        expandedGroup = nil
                    }
                }
            }
        )
    }

    private func route(for link: CatalogLink) -> LibraryRoute {
        let components = link.url.pathComponents
            .filter { $0 != "/" }
            .map { $0.lowercased() }
        let last = components.last
        let previous = components.dropLast().last
        if let last, ["stars", "actresses", "actors", "performers"].contains(last) {
            return .directory(link, .actors)
        }
        if let previous, ["stars", "actresses"].contains(previous), (last == "ranking" || last == "rankings") {
            return .directory(link, .actors)
        }
        if let last, ["genres", "tags", "categories", "studios", "makers", "series", "codes", "directors", "publishers"].contains(last) {
            return .directory(link, .tags)
        }
        return .collection(link)
    }

    private func icon(for group: NavigationGroup) -> String {
        let label = group.name.lowercased()
        if label.contains("字幕") || label.contains("subtitle") { return "captions.bubble" }
        if label.contains("日本") || label.contains("jav") { return "play.rectangle" }
        if label.contains("素人") || label.contains("amateur") { return "person.crop.square" }
        if label.contains("无码") || label.contains("無碼") || label.contains("uncensored") { return "eye" }
        if label.contains("亚洲") || label.contains("亞洲") || label.contains("asia") { return "globe.asia.australia" }
        return "square.grid.2x2"
    }
}

private struct DirectoryListing: View {
    let link: CatalogLink
    let page: CatalogPage
    @StateObject private var catalog: Catalog
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var actorColumnMinimum: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 104 : 78
    }

    init(link: CatalogLink, page: CatalogPage) {
        self.link = link
        self.page = page
        _catalog = StateObject(wrappedValue: Catalog(url: Site.rewritingToActiveHost(link.url), page: page))
    }

    var body: some View {
        CatalogSurface(catalog: catalog, loadingLabel: "正在读取" + link.name + "目录") {
            CatalogResultsScroll(catalog: catalog, maxWidth: 820) {
                if catalog.directory.isEmpty && catalog.cursor == nil {
                    ContentUnavailableView("暂无" + link.name, systemImage: page == .actors ? "person.2" : "tag")
                } else if page == .actors {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: actorColumnMinimum, maximum: 108), spacing: 12, alignment: .top)],
                        spacing: 14
                    ) {
                        ForEach(catalog.directory.enumerated(), id: \.element.id) { index, actor in
                            NavigationLink(value: LibraryRoute.collection(actor)) {
                                ActorCard(actor: actor)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(actor.name)
                            .id(actor.id)
                            .onAppear {
                                catalog.preloadMoreIfNeeded(currentIndex: index, totalCount: catalog.directory.count, threshold: 16)
                            }
                        }
                    }.scrollTargetLayout()
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(catalog.directory.enumerated(), id: \.element.id) { index, entry in
                            NavigationLink(value: LibraryRoute.collection(entry)) {
                                HStack {
                                    Text(entry.name)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                                }
                                .frame(minHeight: 48).contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            .overlay(alignment: .bottom) { Divider() }
                            .id(entry.id)
                            .onAppear {
                                catalog.preloadMoreIfNeeded(currentIndex: index, totalCount: catalog.directory.count, threshold: 12)
                            }
                        }
                    }.scrollTargetLayout()
                }
            }
        }
        .navigationTitle(link.name).navigationBarTitleDisplayMode(.inline)
        .onAppear { catalog.activate() }
        .onDisappear { catalog.deactivate() }
    }
}

struct ActorCard: View {
    @Environment(\.homeCovers) private var covers
    let actor: CatalogLink
    var avatarMaxWidth: CGFloat = 78

    private var initial: String? {
        let trimmed = actor.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first.map(String.init)
    }

    var body: some View {
        VStack(spacing: 6) {
            Circle()
                .fill(rose.opacity(0.16))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    ZStack {
                        if let initial {
                            Text(initial)
                                .font(.title2.weight(.semibold))
                                .foregroundStyle(rose)
                        } else {
                            Image(systemName: "person.fill")
                                .font(.title2).foregroundStyle(.secondary)
                        }
                        if let portrait = actor.portrait {
                            HomeCoverImage(url: portrait, covers: covers ?? .shared, bucket: .avatar).id(portrait)
                        }
                    }
                }
                .clipShape(Circle())
                .frame(maxWidth: avatarMaxWidth)
                .accessibilityHidden(true)
            Text(actor.name).font(.caption.weight(.medium)).lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }.contentShape(.rect)
    }
}

private struct FavoritesView: View {
    @EnvironmentObject private var library: FilmLibrary
    let openDetail: (Film) -> Void

    var body: some View {
        Group {
            if library.favorites.isEmpty {
                ContentUnavailableView("还没有收藏", systemImage: "heart",
                                       description: Text("在播放页点爱心，或长按影片卡片收藏。"))
            } else {
                ScrollView { FilmGrid(films: library.favorites, openDetail: openDetail).padding(18).frame(maxWidth: 1040) }
            }
        }
        .navigationTitle("收藏")
    }
}

private struct MineView: View {
    @EnvironmentObject private var library: FilmLibrary
    @ObservedObject private var siteSettings = SiteSettings.shared
    @ObservedObject private var offlineDownloads = OfflineDownloadManager.shared
    @AppStorage("getav.player.rate") private var rate = 1.0
    @AppStorage("getav.library.cardPreviews") private var cardPreviews = true
    @State private var confirmClear = false
    @State private var confirmClearCache = false
    @State private var confirmClearVideoCache = false
    @State private var cacheBytes: Int64 = 0
    @State private var videoCacheBytes: Int64 = 0
    @State private var resolvingHistoryFilmKey: String?
    @State private var pendingHistoryDownload: (film: Film, media: FilmSSRMedia, variants: [VideoQualityOption])?
    @State private var historyDownloadNotice: String?
    let openDetail: (Film) -> Void

    private var formattedCacheSize: String {
        ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file)
    }

    private var formattedVideoCacheSize: String {
        ByteCountFormatter.string(fromByteCount: videoCacheBytes, countStyle: .file)
    }

    private var formattedOfflineSummary: String {
        let count = offlineDownloads.records.count
        guard count > 0 else { return "暂无" }
        let size = ByteCountFormatter.string(fromByteCount: offlineDownloads.totalDiskBytes, countStyle: .file)
        return "\(count) 部 · \(size)"
    }

    var body: some View {
        List {
            Section("站点域名") {
                NavigationLink {
                    DomainSettingsView()
                } label: {
                    LabeledContent("默认主域名", value: siteSettings.activeHost)
                }
            }
            Section {
                Toggle("显示卡片预览按钮", isOn: $cardPreviews)
            } header: {
                Text("浏览偏好")
            } footer: {
                Text("轻点卡片直接进入详情；开启后可在封面右上角点击独立按钮静音预览。")
            }
            Section("播放偏好") {
                Picker("默认倍速", selection: $rate) {
                    ForEach(PlayerPreferences.rates, id: \.self) { Text(PlayerPreferences.rateLabel($0)).tag($0) }
                }
                Toggle("记录观看进度", isOn: $library.remembersHistory)
            }
            Section("搜索偏好") {
                Picker("搜索用字", selection: $library.searchScript) {
                    ForEach(SearchScript.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.navigationLink)
            }
            Section("离线缓存") {
                NavigationLink {
                    OfflineDownloadsView(openDetail: openDetail)
                } label: {
                    LabeledContent("已缓存影片", value: formattedOfflineSummary)
                }
            }
            Section {
                LabeledContent("图片与推荐缓存", value: formattedCacheSize)
                LabeledContent("视频播放缓存", value: formattedVideoCacheSize)
                Button("清理图片缓存", role: .destructive) { confirmClearCache = true }
                    .disabled(cacheBytes == 0)
                Button("清理视频缓存", role: .destructive) { confirmClearVideoCache = true }
                    .disabled(videoCacheBytes == 0)
            } header: {
                Text("存储与缓存")
            } footer: {
                Text("已看过的视频分片自动缓存到本地（上限 8 GB，满额自动清理最久未看片段），再次播放或回看可秒开。")
            }
            Section {
                LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
            }
            Section {
                if library.history.isEmpty {
                    Text("暂无观看记录").foregroundStyle(.secondary)
                } else {
                    ForEach(library.history) { entry in
                        HStack(spacing: 10) {
                            Button { openDetail(entry.film) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(entry.film.title).lineLimit(2).foregroundStyle(.primary)
                                    HStack(spacing: 6) {
                                        Text(entry.film.code + " · " + PlayerPreferences.clock(entry.seconds))
                                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                        if let rec = offlineDownloads.record(for: entry.film) {
                                            historyOfflineBadge(for: rec)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                            }.buttonStyle(.plain)

                            historyOfflineButton(for: entry.film)
                                .popover(
                                    isPresented: Binding(
                                        get: { pendingHistoryDownload?.film.libraryKey == entry.film.libraryKey },
                                        set: {
                                            if !$0 && pendingHistoryDownload?.film.libraryKey == entry.film.libraryKey {
                                                pendingHistoryDownload = nil
                                            }
                                        }
                                    )
                                ) {
                                    if let pending = pendingHistoryDownload,
                                       pending.film.libraryKey == entry.film.libraryKey {
                                        CompactOfflineQualityPopover(variants: pending.variants) { variant in
                                            pendingHistoryDownload = nil
                                            guard offlineDownloads.hasEnoughFreeStorage() else {
                                                historyDownloadNotice = OfflineDownloadManager.lowStorageNotice
                                                return
                                            }
                                            offlineDownloads.startDownload(
                                                film: pending.film,
                                                variant: variant,
                                                ssrMedia: pending.media
                                            )
                                        }
                                    }
                                }
                        }
                        .swipeActions(edge: .trailing) {
                            if let rec = offlineDownloads.record(for: entry.film) {
                                Button("删除缓存", role: .destructive) {
                                    offlineDownloads.delete(filmKey: rec.id)
                                }
                            } else {
                                Button("离线缓存") {
                                    prepareHistoryDownload(for: entry.film)
                                }
                                .tint(rose)
                            }
                        }
                    }
                }
            } header: {
                HStack {
                    Text("观看记录")
                    Spacer()
                    if !library.history.isEmpty { Button("清空") { confirmClear = true } }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("我的")
        .onAppear {
            Task {
                cacheBytes = await HomeCovers.shared.cacheSizeBytes()
                videoCacheBytes = await VideoDiskCache.shared.totalSizeBytes()
            }
        }
        .alert("清空本机观看记录？", isPresented: $confirmClear) {
            Button("清空观看记录", role: .destructive) { library.clearHistory() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清空本机观看记录，不会影响收藏内容。")
        }
        .alert("清理图片与首页缓存？", isPresented: $confirmClearCache) {
            Button("清理缓存", role: .destructive) {
                HomeCovers.shared.clearAllCaches()
                Task { cacheBytes = await HomeCovers.shared.cacheSizeBytes() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清理封面图片与首页缓存，不会影响收藏、观看记录和本地视频缓存。")
        }
        .alert("清理本地视频缓存？", isPresented: $confirmClearVideoCache) {
            Button("清理视频缓存", role: .destructive) {
                Task {
                    await VideoDiskCache.shared.clearAll()
                    videoCacheBytes = await VideoDiskCache.shared.totalSizeBytes()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空已缓存到本地的视频分片，下次播放需重新联网加载；不会影响收藏、观看记录和已保存的离线影片。")
        }
        .alert(
            "无法离线缓存",
            isPresented: Binding(
                get: { historyDownloadNotice != nil },
                set: { if !$0 { historyDownloadNotice = nil } }
            )
        ) {
            Button("知道了", role: .cancel) { historyDownloadNotice = nil }
        } message: {
            Text(historyDownloadNotice ?? "")
        }
    }

    @ViewBuilder
    private func historyOfflineBadge(for rec: OfflineMovieRecord) -> some View {
        switch rec.status {
        case .completed:
            Text("已离线 · \(rec.qualityLabel)")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
        case .downloading:
            Text("缓存 \(Int((rec.progress * 100).rounded()))%")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(rose)
        case .paused:
            Text("已暂停 \(Int((rec.progress * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.orange)
        case .failed:
            Text("缓存失败")
                .font(.caption2)
                .foregroundStyle(.red)
        }
    }

    @ViewBuilder
    private func historyOfflineButton(for film: Film) -> some View {
        if resolvingHistoryFilmKey == film.libraryKey {
            ProgressView()
                .controlSize(.small)
                .frame(width: 32, height: 32)
        } else if let rec = offlineDownloads.record(for: film) {
            switch rec.status {
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                    .frame(width: 32, height: 32)
            case .downloading:
                Button { offlineDownloads.pause(filmKey: rec.id) } label: {
                    Image(systemName: "pause.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.orange)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("暂停缓存")
            case .paused, .failed:
                Button { offlineDownloads.resume(filmKey: rec.id) } label: {
                    Image(systemName: "arrow.clockwise.circle.fill")
                        .font(.title3)
                        .foregroundStyle(rose)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("继续缓存")
            }
        } else {
            Button { prepareHistoryDownload(for: film) } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("离线缓存")
        }
    }

    private func prepareHistoryDownload(for film: Film) {
        guard resolvingHistoryFilmKey == nil else { return }
        resolvingHistoryFilmKey = film.libraryKey
        Task {
            defer { resolvingHistoryFilmKey = nil }
            guard let media = await Catalog.fetchSSRMedia(for: film.url) else {
                historyDownloadNotice = "暂未直接读取到该片源，请先点进影片详情页播放后再点「离线缓存」。"
                return
            }
            let variants = OfflineDownloadManager.selectableVariants(from: media)
            guard !variants.isEmpty else {
                historyDownloadNotice = "未找到可下载的清晰度档位，请点进影片详情页尝试缓存。"
                return
            }
            pendingHistoryDownload = (film, media, variants)
        }
    }
}

private struct FilmSearchView: View {
    @ObservedObject var catalog: Catalog
    let query: String
    let submitted: SubmittedSearch?
    @EnvironmentObject private var library: FilmLibrary
    @State private var confirmClear = false
    let search: (String) -> Void
    let openDetail: (Film) -> Void
    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var matches: [Film] {
        let terms = library.searchScript.terms(for: term)
        let first = localMatches(terms.first)
        if first.isEmpty, let fallback = terms.fallback { return localMatches(fallback) }
        return first
    }

    private func localMatches(_ keyword: String) -> [Film] {
        var seen = Set<String>()
        return (catalog.films + library.favorites + library.history.map(\.film)).filter {
            ($0.title.localizedCaseInsensitiveContains(keyword) || $0.code.localizedCaseInsensitiveContains(keyword)) &&
                seen.insert($0.libraryKey).inserted
        }
    }

    var body: some View {
        ZStack {
            if term.isEmpty {
                if library.searchHistory.isEmpty {
                    ContentUnavailableView("搜索影片", systemImage: "magnifyingglass", description: Text("输入片名或番号搜索全站。"))
                } else {
                    historyList
                }
            } else if let submitted, submitted.keyword == term {
                ListingResults(catalog: submitted.results, openDetail: openDetail)
                    .id(ObjectIdentifier(submitted.results))
            } else if !matches.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("本机匹配").font(.headline)
                            Spacer()
                            Button("搜索全站") { search(term) }
                        }
                        FilmGrid(films: matches, openDetail: openDetail)
                    }.padding(18).frame(maxWidth: 1040)
                }
            } else {
                ContentUnavailableView {
                    Label("搜索「" + term + "」", systemImage: "magnifyingglass")
                } actions: { Button("搜索全站") { search(term) }.buttonStyle(.glass) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("搜索")
        .scrollDismissesKeyboard(.interactively)
        .alert("清空本机搜索历史？", isPresented: $confirmClear) {
            Button("清空搜索历史", role: .destructive) { library.clearSearchHistory() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清空后将移除所有本机搜索记录。")
        }
    }

    private var historyList: some View {
        List {
            Section {
                ForEach(library.searchHistory, id: \.self) { item in
                    Button { search(item) } label: {
                        Label(item, systemImage: "clock.arrow.circlepath")
                            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .swipeActions {
                        Button("删除", role: .destructive) { library.removeSearch(item) }
                    }
                }
            } header: {
                HStack {
                    Text("搜索历史")
                    Spacer()
                    Button("清空") { confirmClear = true }
                }
            }
        }.scrollContentBackground(.hidden)
    }
}
