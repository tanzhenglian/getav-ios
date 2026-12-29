import SwiftUI
import WebKit

/// 站点域名管理页：支持自动/手动选择模式、从 getav.info 动态同步官方地址与并发测速、以及自定义地址增删。
struct DomainSettingsView: View {
    @ObservedObject private var siteSettings = SiteSettings.shared
    @ObservedObject private var autoSelector = DomainAutoSelector.shared

    @State private var showingAddDomain = false
    @State private var showingDirectory = false
    @State private var isRefreshingDirectory = false
    @State private var domainInput = ""
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    private var officialHostSet: Set<String> {
        Set(siteSettings.officialDomains.map(\.host))
    }

    private var fastestHost: String? {
        DomainProbe.selectFastestAvailable(
            officialOrder: siteSettings.officialDomains.map(\.host),
            results: autoSelector.probeResults
        )
    }

    private var displayedCustomDomains: [String] {
        siteSettings.customDomains.filter { !officialHostSet.contains($0) || $0 == siteSettings.activeHost }
    }

    var body: some View {
        List {
            Section {
                Toggle("自动选择最快地址", isOn: Binding(
                    get: { siteSettings.selectionMode == .auto },
                    set: { enableAuto in
                        errorMessage = nil
                        if enableAuto {
                            if siteSettings.officialDomains.isEmpty {
                                _ = siteSettings.enableAutoMode()
                                refreshOfficialAddresses()
                            } else {
                                autoSelector.enableAutoAndProbe()
                                statusMessage = "已开启自动选择，正在测速选出当前网络最快官方地址"
                            }
                        } else {
                            autoSelector.selectManual(siteSettings.activeHost)
                            statusMessage = "已锁定当前地址 \(siteSettings.activeHost)（手动模式，不再自动切换）"
                        }
                    }
                ))
            } header: {
                Text("选择模式")
            } footer: {
                if siteSettings.selectionMode == .auto {
                    Text("当前为自动模式：按当前网络测速结果选择可正常访问且延迟最低的官方地址；手动点击任意域名将切为手动模式。")
                } else {
                    Text("当前为手动模式：永久保留你的选择（\(siteSettings.activeHost)），重启或刷新官方地址均不会自动切换。")
                }
            }

            Section {
                if siteSettings.officialDomains.isEmpty {
                    Button {
                        refreshOfficialAddresses()
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "globe")
                                .foregroundStyle(rose)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("从 getav.info 获取官方地址")
                                    .foregroundStyle(.primary)
                                Text("动态读取发布页 Official domains 区域并自动测速")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isRefreshingDirectory {
                                ProgressView()
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                } else {
                    ForEach(siteSettings.officialDomains) { domain in
                        let isActive = domain.host == siteSettings.activeHost
                        let probe = autoSelector.probeResults[domain.host]
                        let isFastest = fastestHost == domain.host
                        Button {
                            autoSelector.selectManual(domain.host)
                            errorMessage = nil
                            statusMessage = "已手动选择 \(domain.host)，后续不再自动切换"
                        } label: {
                            HStack(spacing: 8) {
                                Text(domain.host)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                if !domain.label.isEmpty {
                                    Text(domain.label)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.white.opacity(0.10), in: .capsule)
                                }
                                if isActive {
                                    Text(siteSettings.selectionMode == .auto ? "自动" : "手动")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(rose)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(rose.opacity(0.16), in: .capsule)
                                }
                                Spacer()
                                ProbeStatusBadge(
                                    probe: probe,
                                    isProbing: autoSelector.isProbing,
                                    isFastest: isFastest
                                )
                                if isActive {
                                    Image(systemName: "checkmark")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(rose)
                                }
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                HStack(spacing: 12) {
                    Text("官方地址")
                    Spacer()
                    if isRefreshingDirectory {
                        ProgressView().controlSize(.mini)
                    } else {
                        Button("刷新地址") { refreshOfficialAddresses() }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(rose)
                    }
                    if !siteSettings.officialDomains.isEmpty {
                        if autoSelector.isProbing {
                            ProgressView().controlSize(.mini)
                        } else {
                            Button("重新测速") {
                                errorMessage = nil
                                statusMessage = nil
                                autoSelector.reprobeNow()
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(rose)
                        }
                    }
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let notice = autoSelector.notice {
                        Text(notice).foregroundStyle(.orange)
                    }
                    if let statusMessage {
                        Text(statusMessage).foregroundStyle(rose)
                    }
                }
            }

            Section {
                ForEach(displayedCustomDomains, id: \.self) { host in
                    let isActive = host == siteSettings.activeHost
                    Button {
                        autoSelector.selectManual(host)
                        errorMessage = nil
                        statusMessage = "已手动切换为自定义地址 \(host)"
                    } label: {
                        HStack(spacing: 8) {
                            Text(host).foregroundStyle(.primary)
                            if isActive {
                                Text("手动")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(rose)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(rose.opacity(0.16), in: .capsule)
                            }
                            Spacer()
                            if isActive {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(rose)
                            }
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing) {
                        Button("删除", role: .destructive) {
                            removeCustom(host)
                        }
                    }
                }
                Button {
                    errorMessage = nil
                    domainInput = ""
                    showingAddDomain = true
                } label: {
                    Label("添加自定义地址", systemImage: "plus.circle")
                }
            } header: {
                Text("自定义地址")
            } footer: {
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(.red)
                } else {
                    Text("左滑可删除未锁定的自定义地址。")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("站点域名")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("添加自定义地址", systemImage: "plus") {
                    errorMessage = nil
                    domainInput = ""
                    showingAddDomain = true
                }
            }
        }
        .overlay {
            if showingDirectory {
                DomainDirectoryOverlay(
                    onDismiss: { showingDirectory = false },
                    onOfficialDomainsSynced: { domains in
                        autoSelector.onOfficialDomainsUpdated(domains)
                        showingDirectory = false
                        statusMessage = "已同步 \(domains.count) 个官方地址，正在测速"
                        errorMessage = nil
                    },
                    onManualSelectDomain: { host in
                        autoSelector.selectManual(host)
                        showingDirectory = false
                        statusMessage = "已手动选择 \(host)，后续不再自动切换"
                        errorMessage = nil
                    }
                )
                .transition(.opacity)
                .zIndex(50)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: showingDirectory)
        .alert("添加自定义地址", isPresented: $showingAddDomain) {
            TextField("例如 getav.live", text: $domainInput)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("取消", role: .cancel) {}
            Button("添加") { submitDomain() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("输入站点域名或完整网址，仅添加到自定义列表，不会改变当前选择模式。")
        }
    }

    private func refreshOfficialAddresses() {
        guard !isRefreshingDirectory else { return }
        errorMessage = nil
        statusMessage = "正在从官方发布页刷新地址..."
        isRefreshingDirectory = true
        Task {
            defer { isRefreshingDirectory = false }
            switch await DomainProbe.fetchOfficialDomainsDetailed() {
            case .success(let domains):
                autoSelector.onOfficialDomainsUpdated(domains)
                statusMessage = "已同步 \(domains.count) 个官方地址，正在测速"
            case .verificationRequired:
                statusMessage = "发布页需要人机验证，请完成验证后自动同步"
                showingDirectory = true
            case .failed:
                statusMessage = nil
                errorMessage = "刷新官方地址失败，请检查网络后重试。"
            }
        }
    }

    private func submitDomain() {
        switch siteSettings.addCustom(domainInput) {
        case .added(let host):
            domainInput = ""
            errorMessage = nil
            statusMessage = "已添加自定义地址 \(host)（点击可手动切换）"
        case .duplicate(let host):
            errorMessage = "自定义地址「\(host)」已在列表中。"
        case .invalid:
            errorMessage = "请输入有效的域名，例如 getav.live。"
        }
    }

    private func removeCustom(_ host: String) {
        switch siteSettings.removeCustom(host) {
        case .removed:
            errorMessage = nil
            statusMessage = "已删除自定义地址 \(host)"
        case .blockedActiveManual:
            errorMessage = "当前正手动使用 \(host)，请先选择其他地址或开启自动选择后再删除。"
        case .notFound:
            break
        }
    }
}

private struct ProbeStatusBadge: View {
    let probe: DomainProbeResult?
    let isProbing: Bool
    let isFastest: Bool

    var body: some View {
        if probe == nil && isProbing {
            Text("测速中")
                .font(.caption2)
                .foregroundStyle(.secondary)
        } else if let probe {
            switch probe.status {
            case .available:
                let text = probe.latencyMs.map { "\($0)ms" } ?? "可访问"
                Text(isFastest ? "\(text) · 最快" : text)
                    .font(.caption.monospacedDigit().weight(isFastest ? .semibold : .regular))
                    .foregroundStyle(isFastest ? .green : Color.green.opacity(0.75))
            case .verificationRequired:
                Text("需要验证")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            case .rateLimited:
                Text("访问受限")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            case .invalidPage:
                Text("页面异常")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            case .unreachable:
                Text("连接失败")
                    .font(.caption2)
                    .foregroundStyle(.red.opacity(0.85))
            }
        }
    }
}

/// 当 getav.info/zh/ 触发人机验证时，弹窗加载发布页并在通过后自动提取 Official domains。
struct DomainDirectoryOverlay: View {
    let onDismiss: () -> Void
    let onOfficialDomainsSynced: ([OfficialDomain]) -> Void
    let onManualSelectDomain: (String) -> Void

    @State private var session: WebSession
    @State private var discoveredDomains: [OfficialDomain] = []
    @State private var syncedOnce = false

    private static let extractScript = """
    (function() {
      try {
        var compact = function(v) { return String(v || '').replace(/\\s+/g, ' ').trim(); };
        var container = document.querySelector('[aria-label="Official domains" i], [aria-label*="official domain" i], [aria-label*="官方域名" i]');
        if (!container) {
          var nodes = document.querySelectorAll('h1,h2,h3,h4,div,p,span,section');
          for (var i = 0; i < nodes.length; i++) {
            var n = nodes[i];
            if (n.childElementCount > 2) continue;
            var t = compact(n.textContent);
            if (/^(?:Official domains|官方域名|官方地址|最新地址)$/i.test(t)) {
              var candidate = n.nextElementSibling || n.parentElement;
              if (candidate && candidate.querySelectorAll('a[href]').length > 0) {
                container = candidate;
                break;
              }
            }
          }
        }
        if (!container) return '[]';
        var links = container.querySelectorAll('a[href]');
        var out = [];
        for (var j = 0; j < links.length; j++) {
          var a = links[j];
          var href = a.href || a.getAttribute('href') || '';
          if (!/^https?:\\/\\//i.test(href)) continue;
          var text = compact(a.innerText || a.textContent || '');
          var label = '';
          if (/主站|primary|main/i.test(text)) label = '主站';
          else if (/备用|備用|backup|mirror/i.test(text)) label = '备用';
          out.push({ url: href, label: label });
        }
        return JSON.stringify(out);
      } catch (e) {
        return '[]';
      }
    })();
    """

    init(
        onDismiss: @escaping () -> Void,
        onOfficialDomainsSynced: @escaping ([OfficialDomain]) -> Void,
        onManualSelectDomain: @escaping (String) -> Void
    ) {
        self.onDismiss = onDismiss
        self.onOfficialDomainsSynced = onOfficialDomainsSynced
        self.onManualSelectDomain = onManualSelectDomain
        _session = State(initialValue: WebSession(
            entry: Site.directoryPageURL,
            autoplay: false,
            lazy: false,
            extraAllowedHosts: [Site.directoryPageHost]
        ))
    }

    var body: some View {
        GeometryReader { geo in
            let cardWidth = min(geo.size.width * 0.94, 540)
            let cardHeight = min(geo.size.height * 0.84, 700)
            ZStack {
                Color.black.opacity(0.68)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture(perform: onDismiss)

                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("官方发布页（getav.info）")
                                .font(.subheadline.weight(.semibold))
                            Text(discoveredDomains.isEmpty
                                 ? "如遇人机验证请在下方手动勾选，通过后自动同步官方地址"
                                 : "已同步 \(discoveredDomains.count) 个官方地址并开始测速")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("刷新") {
                            syncedOnce = false
                            session.load(URLRequest(url: Site.directoryPageURL, cachePolicy: .reloadIgnoringLocalCacheData))
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(rose)
                        Button("完成", action: onDismiss)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color(uiColor: .secondarySystemBackground))

                    if !discoveredDomains.isEmpty {
                        Divider()
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(discoveredDomains) { domain in
                                    let tag = domain.label.isEmpty ? "" : " (\(domain.label))"
                                    Button("\(domain.host)\(tag)") {
                                        onManualSelectDomain(domain.host)
                                    }
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(rose.opacity(0.18), in: .capsule)
                                    .foregroundStyle(.white)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                        .background(ink)
                    }

                    Divider()
                    SiteView(webView: session.webView)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .frame(width: cardWidth, height: cardHeight)
                .clipShape(.rect(cornerRadius: 18))
                .overlay {
                    RoundedRectangle(cornerRadius: 18)
                        .strokeBorder(.white.opacity(0.14))
                        .allowsHitTesting(false)
                }
                .shadow(color: .black.opacity(0.45), radius: 22, y: 8)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea()
        .onAppear {
            session.onExternalMainFrameURL = { targetURL in
                if let host = Site.normalizeHost(targetURL.absoluteString),
                   discoveredDomains.contains(where: { $0.host == host }) {
                    onManualSelectDomain(host)
                }
                return true
            }
            session.load(URLRequest(url: Site.directoryPageURL, cachePolicy: .reloadIgnoringLocalCacheData))
        }
        .task {
            while !Task.isCancelled {
                if let raw = try? await session.evaluate(Self.extractScript) as? String,
                   !raw.isEmpty, raw != "[]",
                   let entries = try? JSONDecoder().decode([RawOfficialDomainEntry].self, from: Data(raw.utf8)) {
                    let parsed = Site.parseOfficialDomains(entries)
                    if !parsed.isEmpty && parsed != discoveredDomains {
                        discoveredDomains = parsed
                        if !syncedOnce {
                            syncedOnce = true
                            onOfficialDomainsSynced(parsed)
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
        .onDisappear { session.webView.stopLoading() }
    }
}
