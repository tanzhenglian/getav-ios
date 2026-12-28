import SwiftUI

let ink = Color(red: 0.05, green: 0.043, blue: 0.06)
let rose = Color(red: 1.0, green: 0.48, blue: 0.69)

struct HomeView: View {
    @ObservedObject var catalog: Catalog
    let openDetail: (Film) -> Void
    @State private var position = ScrollPosition(edge: .top)
    @State private var atTop = true
    @State private var lastManualRefreshAt: ContinuousClock.Instant?

    var body: some View {
        CatalogSurface(catalog: catalog) { catalogue }
            .onAppear { catalog.activate() }
            .onDisappear { catalog.deactivate() }
            .background { HomeTabReselection(action: returnToTopOrRefresh).frame(width: 0, height: 0) }
            .navigationTitle("首页")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 0) {
                        Text("Get").foregroundStyle(.primary)
                        Text("AV").foregroundStyle(rose)
                    }
                    .font(.system(size: 22, weight: .heavy, design: .rounded).italic())
                    .accessibilityLabel("GetAV")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if catalog.state == .loading || catalog.isRetrying {
                        Button(action: refreshRecommendations) {
                            ProgressView()
                        }
                        .accessibilityLabel("正在更新推荐，轻点可重新刷新")
                    } else {
                        Button("刷新推荐", systemImage: "arrow.clockwise", action: refreshRecommendations)
                    }
                }
            }
    }

    private func returnToTopOrRefresh() {
        if catalog.state == .website {
            catalog.openSiteVerification()
        } else if catalog.state == .ready && !atTop {
            withAnimation { position.scrollTo(edge: .top) }
        } else {
            refreshRecommendations()
        }
    }

    private func refreshRecommendations() {
        let now = ContinuousClock.now
        if let previous = lastManualRefreshAt, previous.duration(to: now) < .milliseconds(600) {
            return
        }
        lastManualRefreshAt = now
        position.scrollTo(edge: .top)
        atTop = true
        catalog.deferHomeReplacement = false
        catalog.refresh()
    }

    private var catalogue: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                let items = catalog.displayFilms
                let heading = items.first?.group.trimmingCharacters(in: .whitespacesAndNewlines)
                Text((heading?.isEmpty == false ? heading : nil) ?? "大家正在看")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                if let first = items.first {
                    FilmTile(film: first, featured: true, openDetail: openDetail)
                        .id(first.id).accessibilityIdentifier("hero")
                    FilmGrid(films: Array(items.dropFirst()), openDetail: openDetail) { index, total in
                        catalog.preloadMoreIfNeeded(currentIndex: index, totalCount: total)
                    }
                } else {
                    Text("站点暂无推荐影片").foregroundStyle(.secondary)
                }
                CatalogContinuation(catalog: catalog)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: 1040)
            .frame(maxWidth: .infinity)
        }
        .scrollPosition($position)
        .refreshable {
            position.scrollTo(edge: .top)
            atTop = true
            catalog.deferHomeReplacement = false
            await catalog.refreshAndWait()
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, offset in
            atTop = offset <= 1
            catalog.deferHomeReplacement = offset > 120
        }
        .overlay(alignment: .top) {
            homeStatusBanner
        }
        .background(LinearGradient(colors: [Color(red: 0.12, green: 0.076, blue: 0.115), ink],
                                   startPoint: .topLeading, endPoint: .center).ignoresSafeArea())
    }

    @ViewBuilder
    private var homeStatusBanner: some View {
        if catalog.pendingHomeFilms != nil && catalog.pendingHomeNewCount > 0 {
            Button {
                withAnimation(.snappy) {
                    position.scrollTo(edge: .top)
                    atTop = true
                    catalog.deferHomeReplacement = false
                    catalog.applyPendingHomeUpdates()
                }
            } label: {
                Label("有 \(catalog.pendingHomeNewCount) 部新推荐", systemImage: "sparkles")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if catalog.state == .website, !catalog.isVerificationPresented, !catalog.displayFilms.isEmpty {
            HStack(spacing: 10) {
                Label("需要完成安全验证", systemImage: "checkmark.shield")
                    .font(.caption)
                    .lineLimit(1)
                Button("前往验证") { catalog.openSiteVerification() }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(rose)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        } else if case .error(let message) = catalog.state, !catalog.displayFilms.isEmpty {
            HStack(spacing: 10) {
                Text(message).font(.caption).lineLimit(1)
                Button("站点验证") { catalog.openSiteVerification() }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Button("重试", action: refreshRecommendations)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(rose)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .capsule)
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

struct Cover: View {
    @Environment(\.homeCovers) private var covers
    let film: Film
    var bucket: HomeCovers.SizeBucket = .card

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.33, green: 0.15, blue: 0.26),
                                    Color(red: 0.12, green: 0.10, blue: 0.18)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "film.stack").font(.largeTitle).foregroundStyle(.white.opacity(0.22))
            if let url = film.cover {
                HomeCoverImage(url: url, covers: covers ?? .shared, bucket: bucket).id(url)
            }
        }
        .accessibilityHidden(true)
    }
}

struct FilmCoverMetadata: View {
    let film: Film

    var body: some View {
        HStack(alignment: .bottom, spacing: 4) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(film.badges, id: \.self) { badge in
                    Text(badge)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.indigo.opacity(0.9), in: .rect(cornerRadius: 5))
                }
            }
            Spacer(minLength: 0)
            if let duration = film.duration {
                Text(duration).monospacedDigit()
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.black.opacity(0.76), in: .rect(cornerRadius: 5))
                    .fixedSize()
            }
        }
        .font(.caption.weight(.medium)).foregroundStyle(.white)
        .padding(5).allowsHitTesting(false)
    }
}

struct FilmCard: View {
    let film: Film
    let previewing: Bool
    let featured: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Color.clear.aspectRatio(16.0 / 9, contentMode: .fit)
                .overlay {
                    Cover(film: film, bucket: featured ? .hero : .card)
                    if previewing { ThumbnailPreview(film: film) }
                }
                .clipped()
                .overlay(alignment: .bottom) { FilmCoverMetadata(film: film) }
                .clipShape(.rect(cornerRadius: featured ? 12 : 6))
            Text(film.title)
                .font(featured ? .title3.weight(.semibold) : .subheadline)
                .multilineTextAlignment(.leading)
                .lineLimit(featured ? 3 : 2)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .contentShape(.rect)
    }
}

struct LoadError: View {
    let message: String
    let retry: () -> Void
    var verifySite: (() -> Void)? = nil
    var body: some View {
        ContentUnavailableView {
            Label("载入失败", systemImage: "wifi.exclamationmark")
        } description: {
            Text(message)
        } actions: {
            HStack(spacing: 12) {
                Button("重新载入", action: retry).buttonStyle(.glass)
                if let verifySite {
                    Button("站点验证", action: verifySite).buttonStyle(.glass)
                }
            }
        }
    }
}
