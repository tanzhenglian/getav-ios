import SwiftUI
import WebKit

/// 播放与详情一体化页面：顶部固定 16:9 双模播放器（原生 AVPlayer + AirPlay + 精校字幕 / 内嵌网页播放器），下方独立滚动浏览简介、演员标签与相似推荐。
struct FilmDetail: View {
    private let original: Film
    let openDetail: (Film) -> Void
    let openCollection: (CatalogLink) -> Void

    @StateObject private var page: Catalog
    @StateObject private var session: Playback
    @EnvironmentObject private var library: FilmLibrary
    @EnvironmentObject private var previews: CardPreviewSelection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("getav.player.rate") private var rate = 1.0

    @State private var immersive = false
    @State private var jumpOpen = false
    @State private var confirmingSite = false
    @State private var showingDetailSite = false
    @State private var titleExpanded = false

    private var film: Film {
        var result = original
        if let title = page.metadata?.title, !title.isEmpty { result.title = title }
        if result.cover == nil, let cover = page.metadata?.cover { result.cover = cover }
        return result
    }

    init(film: Film, openDetail: @escaping (Film) -> Void, openCollection: @escaping (CatalogLink) -> Void) {
        let resolvedURL = Site.rewritingToActiveHost(film.url)
        self.original = film
        self.openDetail = openDetail
        self.openCollection = openCollection
        _page = StateObject(wrappedValue: Catalog(url: resolvedURL, page: .detail))
        _session = StateObject(wrappedValue: Playback(entry: resolvedURL))
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height * 1.35
            Group {
                if isLandscape {
                    HStack(spacing: 0) {
                        playerStage
                            .frame(width: geo.size.width * 0.58)
                            .frame(maxHeight: .infinity)
                            .background(Color.black)
                        detailsScroll
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(spacing: 0) {
                        playerStage
                            .frame(width: geo.size.width, height: min(geo.size.width * 9 / 16, geo.size.height * 0.44))
                            .background(Color.black)
                        detailsScroll
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ink.ignoresSafeArea())
        .background(alignment: .top) {
            Color.black.frame(height: 120).ignoresSafeArea(edges: .top)
        }
        .background {
            if page.hasActiveWebView && !showingDetailSite {
                SiteView(webView: page.webView)
                    .opacity(0.01)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .background { SystemFullscreen(player: session.player, subtitleText: session.activeSubtitleText, isPresented: $immersive) }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        .onAppear {
            previews.active.removeAll()
            page.activate()
            session.start(at: library.resumeTime(for: film), rate: rate, volume: 1.0)
        }
        .onDisappear {
            saveProgress()
            page.deactivate()
            if !immersive { session.stop() }
        }
        .onChange(of: immersive) { _, value in session.usingSystemControls = value }
        .onChange(of: session.mode) { _, mode in
            if case .error = mode {
                immersive = false
                saveProgress()
            } else if mode == .webPlayer {
                immersive = false
            }
        }
        .onChange(of: rate) { _, value in session.setRate(value) }
        .onChange(of: session.hasPlayed) { _, played in if played { saveProgress() } }
        .onChange(of: Int(session.timeline.elapsed / 15)) { _, _ in saveProgress() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { saveProgress() } }
        .onChange(of: page.verificationSheetNonce) { _, _ in
            if page.needsSiteVerification { showingDetailSite = true }
        }
        .onChange(of: page.needsSiteVerification, initial: true) { _, needs in
            if needs {
                showingDetailSite = true
            } else if showingDetailSite {
                Task { @MainActor in
                    if !page.needsSiteVerification { showingDetailSite = false }
                }
            }
        }
        .onChange(of: page.metadata?.title) { _, _ in library.updateMetadata(from: [film]) }
        .onChange(of: page.metadata?.cover) { _, _ in library.updateMetadata(from: [film]) }
        .onChange(of: page.films) { _, related in library.updateMetadata(from: related) }
        .overlay {
            if showingDetailSite {
                CenteredVerificationOverlay(catalog: page) {
                    showingDetailSite = false
                }
                .transition(.opacity)
                .zIndex(50)
            } else if confirmingSite {
                FilmAccessConfirmationOverlay(
                    url: Site.rewritingToActiveHost(film.url),
                    dismiss: { confirmingSite = false },
                    resume: {
                        confirmingSite = false
                        session.reloadFilm()
                    }
                )
                .transition(.opacity)
                .zIndex(50)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showingDetailSite)
        .animation(.easeInOut(duration: 0.2), value: confirmingSite)
        .sheet(isPresented: $jumpOpen) {
            JumpToTimeSheet(timeline: session.timeline, seek: session.seek)
        }
    }

    private var playerStage: some View {
        InlinePlayerStage(
            film: film,
            session: session,
            immersive: immersive,
            rate: $rate,
            onBack: { dismiss() },
            onFullscreen: { immersive = true },
            onShowJump: { jumpOpen = true },
            onConfirmSite: { confirmingSite = true }
        )
    }

    private var detailsScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 10) {
                    Text(film.code)
                        .font(.subheadline.monospaced().bold())
                        .foregroundStyle(rose)
                    if let duration = film.duration {
                        Text(duration)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { library.toggle(film) } label: {
                        Label(library.contains(film) ? "已收藏" : "收藏",
                              systemImage: library.contains(film) ? "heart.fill" : "heart")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(library.contains(film) ? rose : .primary)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }

                Button {
                    withAnimation(.snappy(duration: 0.2)) { titleExpanded.toggle() }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Text(film.title)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .lineLimit(titleExpanded ? nil : 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: titleExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                }
                .buttonStyle(.plain)

                if let metadata = page.metadata {
                    if !metadata.actors.isEmpty { metadataRow("演员", links: metadata.actors) }
                    if !metadata.tags.isEmpty { metadataRow("标签", links: metadata.tags) }
                }

                switch page.state {
                case .ready: EmptyView()
                case .loading where page.metadata == nil:
                    ProgressView("正在读取影片资料")
                        .font(.caption)
                case .loading: EmptyView()
                case .website:
                    Button("前往站点完成验证") {
                        page.openSiteVerification()
                        showingDetailSite = true
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                case .error(let message):
                    HStack(spacing: 10) {
                        Text(message).font(.caption).foregroundStyle(.secondary)
                        Button("重试", action: page.open)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(rose)
                    }
                }

                Divider()
                relatedSection
            }
            .padding(16)
            .frame(maxWidth: 860)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await page.refreshAndWait() }
    }

    private func saveProgress() {
        guard session.hasPlayed else { return }
        library.record(film, seconds: session.timeline.elapsed, duration: session.timeline.duration)
    }

    @ViewBuilder
    private var relatedSection: some View {
        if !page.films.isEmpty {
            Text("相关推荐").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            FilmGrid(films: page.films, openDetail: openDetail)
        } else if !page.finishedReadingRelated {
            Text("相关推荐").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            RelatedSkeletonGrid()
        }
    }

    private func metadataRow(_ title: String, links: [CatalogLink]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title).foregroundStyle(.secondary)
            DetailLinkLayout {
                ForEach(links) { link in
                    Button(link.name) { openCollection(link) }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule)
                }
            }
        }.font(.subheadline)
    }
}

private struct RelatedSkeletonGrid: View {
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var columnCount: Int {
        sizeClass == .regular ? 3 : 2
    }

    var body: some View {
        let count = columnCount
        HStack(alignment: .top, spacing: 10) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(0..<2, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 8) {
                            Color.clear.aspectRatio(16.0 / 9, contentMode: .fit)
                                .overlay { ShimmerBlock() }
                                .clipShape(.rect(cornerRadius: 6))
                            ShimmerBlock()
                                .frame(height: 14)
                                .clipShape(.rect(cornerRadius: 4))
                            ShimmerBlock()
                                .frame(width: 110, height: 14)
                                .clipShape(.rect(cornerRadius: 4))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .accessibilityLabel("正在载入相关推荐")
    }
}

private struct DetailLinkLayout: Layout {
    private func positions(width: CGFloat, views: Subviews) -> (points: [CGPoint], height: CGFloat) {
        let limit = width > 0 ? width : .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        var points: [CGPoint] = []
        for view in views {
            let size = view.sizeThatFits(ProposedViewSize(width: limit.isFinite ? limit : nil, height: nil))
            let itemWidth = min(size.width, limit)
            if x > 0 && x + itemWidth > limit { x = 0; y += rowHeight + 8; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += itemWidth + 8
            rowHeight = max(rowHeight, size.height)
        }
        return (points, y + rowHeight)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 0
        return CGSize(width: width, height: positions(width: width, views: subviews).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let points = positions(width: bounds.width, views: subviews).points
        for (view, point) in zip(subviews, points) {
            let size = view.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            view.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y),
                       proposal: ProposedViewSize(width: min(size.width, bounds.width), height: size.height))
        }
    }
}
