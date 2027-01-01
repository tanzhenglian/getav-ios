import SwiftUI
import WebKit

/// 播放与详情一体化页面：顶部固定 16:9 原生播放器（AVPlayer + AirPlay + 精校字幕），下方独立滚动浏览简介、演员标签与相似推荐。
struct FilmDetail: View {
    private let original: Film
    let openDetail: (Film) -> Void
    let openCollection: (CatalogLink) -> Void

    @StateObject private var page: Catalog
    @StateObject private var session: Playback
    @ObservedObject private var offlineDownloads = OfflineDownloadManager.shared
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
    @State private var playbackStarted = false
    @State private var showingQualityPicker = false
    @State private var showingOfflineActions = false
    @State private var downloadNotice: String?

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
        .background {
            SystemFullscreen(
                film: film,
                session: session,
                rate: $rate,
                isPresented: $immersive,
                onConfirmSite: { confirmingSite = true }
            )
        }
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            previews.active.removeAll()
            page.activate()
            startPlaybackIfReady()
        }
        .onChange(of: page.detailFastFetchResolved) { _, resolved in
            if resolved {
                startPlaybackIfReady()
            }
        }
        .onDisappear {
            saveProgress()
            page.deactivate()
            if !immersive {
                session.stop()
                playbackStarted = false
            }
        }
        .onChange(of: immersive) { _, value in session.usingSystemControls = value }
        .onChange(of: session.mode) { _, mode in
            if case .error = mode {
                immersive = false
                saveProgress()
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
            JumpToTimeSheet(timeline: session.timeline, seek: { session.seek(to: $0, source: .jump) })
        }
        .alert("无法离线缓存", isPresented: Binding(
            get: { downloadNotice != nil },
            set: { if !$0 { downloadNotice = nil } }
        )) {
            Button("知道了", role: .cancel) { downloadNotice = nil }
        } message: {
            Text(downloadNotice ?? "")
        }
    }

    private var availableDownloadVariants: [VideoQualityOption] {
        let fromSession = session.downloadableVariants
        if !fromSession.isEmpty { return fromSession }
        if let ssr = page.metadata?.media {
            return OfflineDownloadManager.selectableVariants(from: ssr)
        }
        return []
    }

    private func beginOfflineDownload(variant: VideoQualityOption) {
        guard offlineDownloads.hasEnoughFreeStorage() else {
            downloadNotice = OfflineDownloadManager.lowStorageNotice
            return
        }
        if let ctx = session.activeDownloadContext {
            offlineDownloads.startDownload(
                film: film,
                variant: variant,
                source: ctx.source,
                subtitle: ctx.subtitle,
                preloadedSubtitleText: ctx.preloadedSubtitleText
            )
        } else if let ssr = page.metadata?.media {
            offlineDownloads.startDownload(film: film, variant: variant, ssrMedia: ssr)
        } else {
            downloadNotice = "片源仍在加载中，请稍候开始播放后再点离线缓存。"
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
                    offlineCacheButton
                    let isFavorited = library.contains(film)
                    Button { library.toggle(film) } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isFavorited ? "heart.fill" : "heart")
                                .foregroundStyle(isFavorited ? rose : .primary)
                            Text("收藏")
                                .foregroundStyle(.primary)
                        }
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                    .accessibilityLabel(isFavorited ? "已收藏" : "收藏")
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

    @ViewBuilder
    private var offlineCacheButton: some View {
        if let rec = offlineDownloads.record(for: film) {
            Button {
                showingOfflineActions = true
            } label: {
                switch rec.status {
                case .completed:
                    Label("已离线 · \(rec.qualityLabel)", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.green)
                case .downloading:
                    Label("缓存 \(Int((rec.progress * 100).rounded()))%", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .foregroundStyle(rose)
                case .paused:
                    Label("已暂停 \(Int((rec.progress * 100).rounded()))%", systemImage: "pause.circle")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .foregroundStyle(.orange)
                case .failed:
                    Label("缓存失败", systemImage: "exclamationmark.circle")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.red)
                }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .popover(isPresented: $showingOfflineActions, arrowEdge: .top) {
                CompactOfflineActionsPopover(
                    record: rec,
                    onPause: {
                        showingOfflineActions = false
                        offlineDownloads.pause(filmKey: rec.id)
                    },
                    onResume: {
                        showingOfflineActions = false
                        offlineDownloads.resume(filmKey: rec.id)
                    },
                    onDelete: {
                        showingOfflineActions = false
                        offlineDownloads.delete(filmKey: rec.id)
                    }
                )
            }
        } else {
            Button {
                if availableDownloadVariants.isEmpty {
                    downloadNotice = "正在读取清晰度，请稍候重试。"
                } else {
                    showingQualityPicker = true
                }
            } label: {
                Label("离线缓存", systemImage: "arrow.down.circle")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .popover(isPresented: $showingQualityPicker, arrowEdge: .top) {
                CompactOfflineQualityPopover(variants: availableDownloadVariants) { variant in
                    showingQualityPicker = false
                    beginOfflineDownload(variant: variant)
                }
            }
        }
    }

    private func startPlaybackIfReady() {
        guard !playbackStarted else { return }
        let resume = library.resumeTime(for: film)
        if let offline = offlineDownloads.completedRecord(for: film.libraryKey) {
            playbackStarted = true
            session.startWithOfflineRecord(offline, at: resume, rate: rate, volume: 1.0)
            return
        }
        guard page.detailFastFetchResolved else { return }
        playbackStarted = true
        if page.isRateLimited {
            session.failRateLimited("当前 IP 已被站点临时限制，请切换网络或代理节点后重试")
        } else if let ssrMedia = page.metadata?.media {
            session.startWithSSRMedia(ssrMedia, at: resume, rate: rate, volume: 1.0)
        } else {
            session.start(at: resume, rate: rate, volume: 1.0)
        }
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
