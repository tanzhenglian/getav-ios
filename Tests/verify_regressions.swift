import Foundation
import WebKit

@MainActor
func runSuite() async {
    let repoRoot = "/Users/tanzhenglian/.gemini/antigravity/scratch/getav-ios"
    let catalogJS = try! String(contentsOfFile: "\(repoRoot)/GetAV/Catalog.js", encoding: .utf8)
    let playlistObserverJS = try! String(contentsOfFile: "\(repoRoot)/GetAV/PlaylistObserver.js", encoding: .utf8)
    let filmMediaJS = try! String(contentsOfFile: "\(repoRoot)/GetAV/FilmMedia.js", encoding: .utf8)

    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 780))
    webView.loadHTMLString("<html><body></body></html>", baseURL: URL(string: "https://getav.live/zh"))
    try? await Task.sleep(for: .milliseconds(300))
    _ = try! await webView.callAsyncJavaScript("window.__missavExtract = (\(catalogJS)); return true;", arguments: [:], in: nil, contentWorld: .defaultClient)

    func runInert(_ html: String, mode: String, href: String) async -> [String: Any] {
        let json = try! await webView.callAsyncJavaScript(
            "return window.__missavExtract(mode, new DOMParser().parseFromString(html, 'text/html'), href, allowedHosts);",
            arguments: ["mode": mode, "html": html, "href": href, "allowedHosts": ["getav.live"]],
            in: nil,
            contentWorld: .defaultClient
        ) as! String
        return try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [String: Any]
    }

    // 1. Home page GetAV card extraction
    let homeHTML = """
    <html><body>
      <aside>
        <h3>片库</h3>
        <ul>
          <li><a href="https://getav.live/zh/censored">有码</a></li>
          <li><a href="https://getav.live/zh/uncensored">无码</a></li>
        </ul>
      </aside>
      <main>
        <h2>大家正在看</h2>
        <article>
          <a href="https://getav.live/zh/videos/ssni-001">
            <img src="https://static.worldstatic.com/images/cover/ssni-001_abc.jpg" alt="测试影片一" />
            <span>AI 精校字幕</span>
            <span>01:58:20</span>
          </a>
          <h3><a href="https://getav.live/zh/videos/ssni-001">测试影片一 完整标题</a></h3>
        </article>
        <button>加载更多</button>
      </main>
    </body></html>
    """
    let homeRes = await runInert(homeHTML, mode: "home", href: "https://getav.live/zh")
    let homeFilms = homeRes["films"] as! [[String: Any]]
    precondition(homeFilms.count == 1, "Expected 1 home film, got \(homeFilms.count)")
    precondition((homeFilms[0]["title"] as? String) == "测试影片一 完整标题", "Unexpected title: \(homeFilms[0])")
    precondition((homeFilms[0]["duration"] as? String) == "01:58:20", "Unexpected duration: \(homeFilms[0])")
    precondition((homeFilms[0]["cover"] as? String)?.contains("ssni-001_abc.jpg") == true, "Missing cover")
    let homeStatus = homeRes["home"] as! [String: Any]
    precondition((homeStatus["found"] as? Bool) == true && (homeStatus["more"] as? Bool) == true, "Unexpected home status")

    // 2. Detail page with <details data-related-videos> + actors & tags
    let detailHTML = """
    <html><head>
      <meta property="og:title" content="SSNI-001 详情标题 | GetAV" />
    </head><body>
      <main>
        <h1>SSNI-001 详情标题</h1>
        <img src="https://static.worldstatic.com/images/cover/ssni-001_abc.jpg" />
        <a href="https://getav.live/zh/stars/demo-actor">三上悠亚</a>
        <a href="https://getav.live/zh/genres/demo-genre">单体作品</a>
        <details data-related-videos>
          <summary>相似推荐</summary>
          <div>
            <a href="https://getav.live/zh/videos/ssni-002">
              <img src="https://static.worldstatic.com/images/cover/ssni-002_def.jpg" alt="推荐影片二" />
              <span>推荐影片二</span>
            </a>
          </div>
        </details>
      </main>
    </body></html>
    """
    let detailRes = await runInert(detailHTML, mode: "detail", href: "https://getav.live/zh/videos/ssni-001")
    let detailMeta = detailRes["detail"] as! [String: Any]
    precondition((detailMeta["title"] as? String) == "SSNI-001 详情标题", "Unexpected detail title")
    precondition(((detailMeta["actors"] as? [[String: Any]])?.count ?? 0) == 1, "Missing actor")
    precondition(((detailMeta["tags"] as? [[String: Any]])?.count ?? 0) == 1, "Missing tag")
    let related = detailRes["films"] as! [[String: Any]]
    precondition(related.count == 1 && (related[0]["url"] as? String)?.hasSuffix("/ssni-002") == true, "Missing related video")

    // 3. Actors directory (/zh/stars)
    let actorsHTML = """
    <html><body><main>
      <ul>
        <li>
          <a href="https://getav.live/zh/stars/alice">
            <img src="https://static.worldstatic.com/images/avatars/alice.jpg" alt="乙爱丽丝" />
            <h4>乙爱丽丝</h4>
            <p>120 部影片</p>
          </a>
        </li>
      </ul>
    </main></body></html>
    """
    let actorsRes = await runInert(actorsHTML, mode: "actors", href: "https://getav.live/zh/stars")
    let actorsDir = actorsRes["directory"] as! [[String: Any]]
    precondition(actorsDir.count == 1 && (actorsDir[0]["name"] as? String) == "乙爱丽丝", "Unexpected actors dir: \(actorsDir)")
    precondition((actorsDir[0]["portrait"] as? String)?.contains("alice.jpg") == true, "Missing actor portrait")

    // 4. Cloudflare gate detection
    let gateHTML = """
    <html><head><title>Just a moment...</title></head>
    <body><div id="challenge-stage"><iframe src="https://challenges.cloudflare.com/cdn-cgi/challenge-platform/foo"></iframe></div></body></html>
    """
    let gateRes = await runInert(gateHTML, mode: "home", href: "https://getav.live/zh")
    precondition((gateRes["gate"] as? Bool) == true, "Cloudflare gate was not detected!")

    // 5. FilmMedia.js pre-roll ad detection & subtitle priority sorting
    let playerWebView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    let playerHTML = """
    <html><body>
      <media-player>
        <video src="https://cdn.example.com/videos/stream.m3u8">
          <track src="https://cdn.example.com/sub/en.vtt" srclang="en" label="English" />
          <track src="https://cdn.example.com/sub/refined/zh.vtt" srclang="zh" label="中文" />
        </video>
      </media-player>
      <button>3 秒后可跳过</button>
    </body></html>
    """
    playerWebView.loadHTMLString(playerHTML, baseURL: URL(string: "https://getav.live/zh/videos/ssni-001"))
    try? await Task.sleep(for: .milliseconds(400))
    _ = try! await playerWebView.callAsyncJavaScript("\(filmMediaJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .defaultClient)
    let adInspect = try! await playerWebView.callAsyncJavaScript(
        "return window.missavFilm.inspect([], 'passive');",
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! [String: Any]
    precondition((adInspect["kind"] as? String) == "ad", "Pre-roll ad not detected: \(adInspect)")

    let subs = try! await playerWebView.callAsyncJavaScript(
        "return window.missavFilm.subtitles();",
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! [[String: Any]]
    precondition(subs.count == 2, "Expected 2 subtitles, got \(subs.count)")
    precondition((subs[0]["label"] as? String) == "AI 精校中字", "Refined zh subtitle should sort first: \(subs)")

    // 6. P2-1 regression: sliding-window pagination without rel=last must keep lastPage nil
    let slidingPageHTML = """
    <html><body><main>
      <article>
        <a href="https://getav.live/zh/videos/ssni-003">
          <img src="https://static.worldstatic.com/images/cover/ssni-003_xyz.jpg" alt="测试影片三" />
          <h3>测试影片三</h3>
        </a>
      </article>
      <nav>
        <a href="https://getav.live/zh/latest?page=1">1</a>
        <a href="https://getav.live/zh/latest?page=2">2</a>
        <a href="https://getav.live/zh/latest?page=3">3</a>
        <a href="https://getav.live/zh/latest?page=4">4</a>
        <a href="https://getav.live/zh/latest?page=5">5</a>
        <a rel="next" href="https://getav.live/zh/latest?page=2">下一页</a>
      </nav>
    </main></body></html>
    """
    let pageRes = await runInert(slidingPageHTML, mode: "listing", href: "https://getav.live/zh/latest?page=1")
    let controls = pageRes["controls"] as! [String: Any]
    precondition(controls["pageURL"] is String, "Expected paged controls")
    precondition(controls["lastPage"] == nil || controls["lastPage"] is NSNull,
                 "Sliding window max page must not masquerade as lastPage: \(controls)")

    // 7. P1-3 & P2 regression: untrusted page postMessage cannot disable forced muting;
    //    only isolated .defaultClient call to setAllowAudio(true) may unmute media elements.
    _ = try! await playerWebView.callAsyncJavaScript(
        """
        window.postMessage('getav-allow-audio:1', '*');
        await new Promise(r => setTimeout(r, 30));
        return true;
        """,
        arguments: [:],
        in: nil,
        contentWorld: .page
    )
    let stillMutedAfterPostMessage = try! await playerWebView.callAsyncJavaScript(
        """
        const v = document.querySelector('video');
        v.muted = false;
        v.dispatchEvent(new Event('volumechange'));
        return v.muted === true && !window.__getavAllowAudio;
        """,
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! Bool
    precondition(stillMutedAfterPostMessage, "Untrusted window.postMessage bypassed native forced muting!")

    let unmuted = try! await playerWebView.callAsyncJavaScript(
        """
        const v = document.querySelector('video');
        v.muted = true;
        window.missavFilm.setAllowAudio(true);
        v.dispatchEvent(new Event('volumechange'));
        return v.muted === false && window.__getavAllowAudio === true;
        """,
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! Bool
    precondition(unmuted, "setAllowAudio(true) failed to unmute media element")

    // 8. Synthesized #EXTM3U Blob master playlist with /index.txt variants -> pick highest quality & expose all variants
    let blobWebView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    let blobHTML = """
    <html><body>
      <div data-media-player=""><video playsinline></video></div>
    </body></html>
    """
    blobWebView.loadHTMLString(blobHTML, baseURL: URL(string: "https://getav.ws/zh/videos/dldss-590"))
    try? await Task.sleep(for: .milliseconds(350))
    _ = try! await blobWebView.callAsyncJavaScript("\(playlistObserverJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .page)
    _ = try! await blobWebView.callAsyncJavaScript("\(filmMediaJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .defaultClient)
    _ = try! await blobWebView.callAsyncJavaScript(
        """
        const m3u8 = [
          '#EXTM3U',
          '#EXT-X-VERSION:3',
          '#EXT-X-STREAM-INF:BANDWIDTH=400000,RESOLUTION=426x240,NAME="240p"',
          'https://static.worldstatic.com/cdn/assets/deliveries/v2/q240/index.txt?t=1',
          '#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720,NAME="720p"',
          'https://static.worldstatic.com/cdn/assets/deliveries/v2/q720/index.txt?t=2',
          '#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,NAME="1080p"',
          'https://static.worldstatic.com/cdn/assets/deliveries/v2/q1080/index.txt?t=3',
          '#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=854x480,NAME="480p"',
          'https://static.worldstatic.com/cdn/assets/deliveries/v2/q480/index.txt?t=4'
        ].join('\\n');
        const url = URL.createObjectURL(new Blob([m3u8], {type: 'application/x-mpegurl'}));
        document.querySelector('video').src = url;
        await new Promise(r => setTimeout(r, 80));
        return true;
        """,
        arguments: [:],
        in: nil,
        contentWorld: .page
    )
    let blobRecords = try! await blobWebView.evaluateJavaScript("window.__missavObservedHLS()", in: nil, contentWorld: .page) as! [[String: Any]]
    let blobInspect = try! await blobWebView.callAsyncJavaScript(
        "return window.missavFilm.inspect(records, 'load');",
        arguments: ["records": blobRecords],
        in: nil,
        contentWorld: .defaultClient
    ) as! [String: Any]
    precondition((blobInspect["kind"] as? String) == "media", "Synthesized #EXTM3U Blob failed to resolve: \(blobInspect)")
    precondition((blobInspect["url"] as? String) == "https://static.worldstatic.com/cdn/assets/deliveries/v2/q1080/index.txt?t=3",
                 "Expected highest quality 1080p variant by default, got: \(blobInspect)")
    let variantLabels = (blobInspect["variants"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
    precondition(variantLabels == ["1080p", "720p", "480p", "240p"], "Unexpected variant order: \(variantLabels)")

    // 8b. Multi-root manifest competition: newer synthesized Blob index.txt with variants must win over an earlier playlist.m3u8
    let competingRecords: [[String: Any]] = [[
        "url": "https://cdn.other.example/early/playlist.m3u8",
        "requested": "https://cdn.other.example/early/playlist.m3u8",
        "body": true,
        "typed": true,
        "protected": false,
        "children": [String](),
        "mediaOrigins": [String](),
        "variants": [[String: Any]]()
    ]] + blobRecords
    let competingInspect = try! await blobWebView.callAsyncJavaScript(
        "return window.missavFilm.inspect(records, 'load');",
        arguments: ["records": competingRecords],
        in: nil,
        contentWorld: .defaultClient
    ) as! [String: Any]
    precondition((competingInspect["url"] as? String) == "https://static.worldstatic.com/cdn/assets/deliveries/v2/q1080/index.txt?t=3",
                 "Newer Blob index.txt variant should win over earlier playlist.m3u8: \(competingInspect)")

    // 9. GetAV 21+ age-verification dialog must return gate in both FilmMedia.js and Catalog.js
    let ageGateWebView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    let ageGateHTML = """
    <html><body>
      <div class="fixed inset-0" style="width:390px;height:700px;">
        <button>我已年满 21 岁 - 进入</button>
      </div>
    </body></html>
    """
    ageGateWebView.loadHTMLString(ageGateHTML, baseURL: URL(string: "https://getav.ws/zh/videos/dldss-590"))
    try? await Task.sleep(for: .milliseconds(350))
    _ = try! await ageGateWebView.callAsyncJavaScript("\(filmMediaJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .defaultClient)
    let ageGateInspect = try! await ageGateWebView.callAsyncJavaScript(
        "return window.missavFilm.inspect([], 'load');",
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! [String: Any]
    precondition((ageGateInspect["kind"] as? String) == "gate", "21+ age gate not detected in FilmMedia.js: \(ageGateInspect)")
    let catalogAgeGate = await runInert(ageGateHTML, mode: "home", href: "https://getav.live/zh")
    precondition((catalogAgeGate["gate"] as? Bool) == true, "21+ age gate not detected in Catalog.js: \(catalogAgeGate)")

    // 10. Actors /api/stars JSON decoding, avatar URL resolution & Pinyin A-Z surname grouping/search logic
    let starsJSON = """
    {
      "success": true,
      "data": {
        "stars": [
          { "id": "440", "name": "三上悠亚", "originalName": "三上悠亜", "avatar": null, "localAvatar": "/images/avatars/440_f520ad41.avif" },
          { "id": "102", "name": "桥本有菜", "originalName": "橋本ありな", "avatar": "https://cdn.example.com/a.jpg", "localAvatar": null },
          { "id": "88", "name": "河北彩花", "originalName": "河北彩花", "avatar": null, "localAvatar": "/images/avatars/88.avif" },
          { "id": "77", "name": "123测试", "originalName": null, "avatar": null, "localAvatar": null }
        ],
        "pagination": { "page": 1, "limit": 100, "total": 9445, "totalPages": 95 }
      }
    }
    """
    struct StarsResp: Decodable {
        struct Payload: Decodable {
            struct Star: Decodable { let id: String; let name: String; let localAvatar: String?; let avatar: String? }
            struct Page: Decodable { let page: Int; let limit: Int; let total: Int; let totalPages: Int }
            let stars: [Star]
            let pagination: Page
        }
        let data: Payload
    }
    let decodedStars = try! JSONDecoder().decode(StarsResp.self, from: Data(starsJSON.utf8))
    precondition(decodedStars.data.stars.count == 4 && decodedStars.data.pagination.total == 9445, "Stars JSON decode failed")
    func surnameLetter(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = trimmed.applyingTransform(.mandarinToLatin, reverse: false) ?? trimmed
        let l = m.applyingTransform(.toLatin, reverse: false) ?? m
        let s = (l.applyingTransform(.stripDiacritics, reverse: false) ?? l).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if let first = s.first, first >= "A", first <= "Z" { return String(first) }
        return "#"
    }
    precondition(surnameLetter("三上悠亚") == "S", "Expected S for 三上悠亚")
    precondition(surnameLetter("桥本有菜") == "Q", "Expected Q for 桥本有菜")
    precondition(surnameLetter("河北彩花") == "H", "Expected H for 河北彩花")
    precondition(surnameLetter("123测试") == "#", "Expected # for 123测试")
    let tradQuery = "橋本".applyingTransform(StringTransform(rawValue: "Hant-Hans"), reverse: false) ?? ""
    precondition("桥本有菜".contains(tradQuery), "Traditional->Simplified match failed: \(tradQuery)")

    // 11. Directory pages (/zh/stars, /zh/genres) carrying Cloudflare passive challenge-platform script must NOT trigger false gate
    let starsWithPassiveCF = """
    <html><head>
      <title>日本AV演员大全 | GetAV</title>
      <script src="/cdn-cgi/challenge-platform/scripts/jsd/main.js"></script>
    </head><body><main>
      <div class="fixed inset-0"><button>18-24</button><button>25-29</button></div>
      <ul>
        <li>
          <a href="https://getav.live/zh/stars/440">
            <img src="https://static.worldstatic.com/images/avatars/440.avif" alt="三上悠亚" />
            <h4>三上悠亚</h4>
          </a>
        </li>
      </ul>
    </main></body></html>
    """
    let passiveCFRes = await runInert(starsWithPassiveCF, mode: "actors", href: "https://getav.live/zh/stars")
    precondition((passiveCFRes["gate"] as? Bool) != true, "Passive CF script on /zh/stars falsely triggered gate: \(passiveCFRes)")
    let passiveCFDir = passiveCFRes["directory"] as? [[String: Any]] ?? []
    precondition(passiveCFDir.count == 1 && (passiveCFDir[0]["name"] as? String) == "三上悠亚", "Expected extracted actor on /zh/stars: \(passiveCFRes)")

    // 11b. Slow-streaming or empty search page carrying Cloudflare precursor script must NOT trigger false gate
    let emptyWithPrecursor = """
    <html><head>
      <title>搜索结果 | GetAV</title>
      <script src="https://getav.ws/cdn-cgi/challenge-platform/scripts/precursor/main.js?ray=abc"></script>
    </head><body><main><p>暂无相关影片</p></main></body></html>
    """
    let emptyPrecursorRes = await runInert(emptyWithPrecursor, mode: "listing", href: "https://getav.ws/zh/search?q=nope")
    precondition((emptyPrecursorRes["gate"] as? Bool) != true, "Precursor script on empty search page falsely triggered gate: \(emptyPrecursorRes)")

    // 12. FilmMedia.js tightened age-gate regex must NOT false-trigger on numeric filter ranges like "18-24"
    let filmNumericKind = try! await playerWebView.callAsyncJavaScript(
        """
        const overlay = document.createElement('div');
        overlay.className = 'fixed inset-0';
        overlay.style.cssText = 'position:fixed;inset:0;width:320px;height:400px;';
        overlay.textContent = '18-24 25-29';
        document.body.appendChild(overlay);
        const result = window.missavFilm.inspect([], 0);
        overlay.remove();
        return result && result.kind ? String(result.kind) : '';
        """,
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! String
    precondition(filmNumericKind != "gate", "Numeric 18-24 overlay falsely triggered FilmMedia gate: \(filmNumericKind)")

    // 13. Compile and execute REAL production Swift models from FilmListingFilters.swift, ActorsDirectoryView.swift & MediaSessionRelay.swift
    let filterSource = try! String(contentsOfFile: "\(repoRoot)/GetAV/FilmListingFilters.swift", encoding: .utf8)
    let actorsSource = try! String(contentsOfFile: "\(repoRoot)/GetAV/ActorsDirectoryView.swift", encoding: .utf8)
    let relaySource = try! String(contentsOfFile: "\(repoRoot)/GetAV/MediaSessionRelay.swift", encoding: .utf8)

    guard let filterSplit = filterSource.range(of: "struct FilmListingFilterBar: View") else {
        fatalError("Could not locate FilmListingFilterBar boundary in FilmListingFilters.swift")
    }
    let filterModels = String(filterSource[..<filterSplit.lowerBound])
        .replacingOccurrences(of: "import SwiftUI", with: "import Foundation")

    guard let actorsStart = actorsSource.range(of: "enum ActorGender"),
          let actorsEnd = actorsSource.range(of: "    @MainActor\n    static func fetchPage(") else {
        fatalError("Could not locate model boundaries in ActorsDirectoryView.swift")
    }
    let actorsModels = String(actorsSource[actorsStart.lowerBound..<actorsEnd.lowerBound]) + "\n}\n"

    guard let relayOrderStart = relaySource.range(of: "    static func orderMasterVariantsFastStartFirst("),
          let relayOrderEnd = relaySource.range(of: "    private func sendHeaders(") else {
        fatalError("Could not locate orderMasterVariantsFastStartFirst boundary in MediaSessionRelay.swift")
    }
    let relayOrderingModel = "enum RelayOrderingProbe {\n" + String(relaySource[relayOrderStart.lowerBound..<relayOrderEnd.lowerBound]) + "\n}\n"

    let harness = """
    import Foundation
    import os

    struct CatalogLink: Codable, Hashable, Identifiable, Sendable {
        var name: String
        let url: URL
        var portrait: URL? = nil
        var id: URL { url }
    }

    \(filterModels)

    \(actorsModels)

    \(relayOrderingModel)

    // --- Real production MediaSessionRelay fast-start 480p-first (never 240p) ordering test ---
    let rawMaster = [
        "#EXTM3U",
        "#EXT-X-STREAM-INF:BANDWIDTH=1400000,RESOLUTION=1920x1080",
        "http://127.0.0.1:9999/t/1080.m3u8",
        "#EXT-X-STREAM-INF:BANDWIDTH=850000,RESOLUTION=1280x720",
        "http://127.0.0.1:9999/t/720.m3u8",
        "#EXT-X-STREAM-INF:BANDWIDTH=450000,RESOLUTION=854x480",
        "http://127.0.0.1:9999/t/480.m3u8",
        "#EXT-X-STREAM-INF:BANDWIDTH=180000,RESOLUTION=426x240",
        "http://127.0.0.1:9999/t/240.m3u8"
    ]
    let fastStartMaster = RelayOrderingProbe.orderMasterVariantsFastStartFirst(rawMaster)
    let orderedURIs = fastStartMaster.filter { $0.hasPrefix("http://") }
    precondition(orderedURIs == ["http://127.0.0.1:9999/t/480.m3u8", "http://127.0.0.1:9999/t/720.m3u8", "http://127.0.0.1:9999/t/1080.m3u8", "http://127.0.0.1:9999/t/240.m3u8"], "Expected 480p-first order avoiding 240p, got \\(orderedURIs)")

    // --- Real production FilmListingFilterState & ListingFilterContext tests ---
    let searchURL = URL(string: "https://getav.live/zh/search?q=SSIS&page=3&is4k=1&subMode=all&year=threeMonths")!
    let searchCtx = ListingFilterContext.resolve(from: searchURL)!
    precondition(searchCtx == .search, "Expected .search context")
    var parsedSearch = FilmListingFilterState.parse(from: searchURL, context: searchCtx)
    precondition(parsedSearch.is4K && parsedSearch.subtitles && parsedSearch.subtitleMode == .all, "Search filter parse failed")
    precondition(parsedSearch.year == "threeMonths", "Relative year parse failed")
    let searchTags = parsedSearch.activeTags(for: searchCtx).map(\\.title)
    precondition(searchTags.contains("近 3 个月"), "Expected Chinese label for threeMonths, got \\(searchTags)")
    precondition(!searchTags.contains("threeMonths年"), "Raw English year tag leaked: \\(searchTags)")
    precondition(FilmListingFilterState.yearDisplayTitle("month") == "近 1 个月")
    precondition(FilmListingFilterState.yearDisplayTitle("rollingYear") == "近 1 年")
    precondition(FilmListingFilterState.yearDisplayTitle("older") == "更早")
    precondition(FilmListingFilterState.yearDisplayTitle("2025") == "2025年")

    parsedSearch.sort = "popular"
    parsedSearch.censorship = .censored
    parsedSearch.solo = true
    parsedSearch.duration = .medium
    parsedSearch.year = "2025"
    let builtSearch = parsedSearch.applying(to: searchURL, context: searchCtx)
    let searchQ = Dictionary(uniqueKeysWithValues: (URLComponents(url: builtSearch, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    precondition(searchQ["q"] == "SSIS", "Search q lost: \\(searchQ)")
    precondition(searchQ["page"] == nil, "page not cleared: \\(searchQ)")
    precondition(searchQ["is4k"] == nil && searchQ["4k"] == "1", "Canonical 4k expected: \\(searchQ)")
    precondition(searchQ["sort"] == "popular" && searchQ["censorship"] == "censored" && searchQ["solo"] == "1")
    precondition(searchQ["sub"] == "1" && searchQ["subMode"] == "all" && searchQ["duration"] == "medium" && searchQ["year"] == "2025")

    // Context sanitization: /zh/censored hides censorship & uc; /zh/subtitle hides sub & supports type
    let censoredURL = URL(string: "https://getav.live/zh/censored?source=uc&censorship=uncensored&uc=1&4k=1")!
    let censoredCtx = ListingFilterContext.resolve(from: censoredURL)!
    let censoredState = FilmListingFilterState.parse(from: censoredURL, context: censoredCtx)
    precondition(censoredState.censoredSource == .aiUncensored && censoredState.censorship == .all && !censoredState.aiUncensored && censoredState.is4K)
    let builtCensored = censoredState.applying(to: censoredURL, context: censoredCtx).absoluteString
    precondition(builtCensored.contains("source=uc") && builtCensored.contains("4k=1") && !builtCensored.contains("censorship=") && !builtCensored.contains("uc=1"))

    // Actor detail (/zh/stars/{id}): defaults to GetAV DEFAULT_DIRECTORY_SORT ("date"), supports sortBy/sort, writes sortBy
    let starURL = URL(string: "https://getav.ws/zh/stars/440")!
    let starCtx = ListingFilterContext.resolve(from: starURL)!
    precondition(starCtx == .starDetail, "Expected .starDetail context for /zh/stars/440, got \\(starCtx)")
    var starState = FilmListingFilterState.parse(from: starURL, context: starCtx)
    precondition(starState.sort == "date", "Expected default actor sort 'date', got \\(starState.sort)")
    precondition(starCtx.sortOptions.first == FilmSortOption(value: "date", title: "发行日期"), "Expected release date first for actor detail")
    let starLegacySortURL = URL(string: "https://getav.ws/zh/stars/440?sort=popular")!
    precondition(FilmListingFilterState.parse(from: starLegacySortURL, context: starCtx).sort == "popular", "Expected sort= fallback on actor detail")
    let starPrecedenceURL = URL(string: "https://getav.ws/zh/stars/440?sort=popular&sortBy=latest")!
    precondition(FilmListingFilterState.parse(from: starPrecedenceURL, context: starCtx).sort == "latest", "Expected sortBy precedence on actor detail")
    starState.sort = "latest"
    let starBuiltLatest = starState.applying(to: starLegacySortURL, context: starCtx)
    let starLatestQ = Dictionary(uniqueKeysWithValues: (URLComponents(url: starBuiltLatest, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    precondition(starLatestQ["sortBy"] == "latest" && starLatestQ["sort"] == nil, "Expected canonical sortBy=latest with stale sort cleared, got \\(starLatestQ)")
    starState.sort = "date"
    let starBuiltDate = starState.applying(to: starBuiltLatest, context: starCtx)
    let starDateQ = Dictionary(uniqueKeysWithValues: (URLComponents(url: starBuiltDate, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    precondition(starDateQ["sortBy"] == "date" && starDateQ["sort"] == nil, "Expected canonical sortBy=date, got \\(starDateQ)")

    // --- Real production ActorDirectoryCache.merge, ActorDirectoryIndex & StarsAPIClient tests ---
    let existing = [
        ActorDirectoryCache.Item(id: "A", name: "三上悠亚", avatar: "/old-a.jpg"),
        ActorDirectoryCache.Item(id: "B", name: "桥本有菜", avatar: "/old-b.jpg"),
        ActorDirectoryCache.Item(id: "C", name: "河北彩花", avatar: "/old-c.jpg")
    ]
    let incoming = [
        ActorDirectoryCache.Item(id: "B", name: "桥本有菜", avatar: "/new-b.jpg"),
        ActorDirectoryCache.Item(id: "D", name: "新有菜", avatar: "/new-d.jpg"),
        ActorDirectoryCache.Item(id: "A", name: "三上悠亚", avatar: nil)
    ]
    let ranked = ActorDirectoryCache.merge(existing: existing, incoming: incoming, prependNew: true, reorderIncomingFirst: true)
    precondition(ranked.items.map(\\.id) == ["B", "D", "A", "C"], "Expected ranked order [B, D, A, C], got \\(ranked.items.map(\\.id))")
    precondition(ranked.insertedCount == 1 && ranked.updatedCount == 1, "Expected 1 insert & 1 update, got \\(ranked)")
    precondition(ranked.items.first(where: { $0.id == "A" })?.avatar == "/old-a.jpg", "Nil incoming avatar must keep existing avatar")
    precondition(ranked.items.first(where: { $0.id == "B" })?.avatar == "/new-b.jpg", "Non-empty incoming avatar must update")

    // Pure rank swap (0 inserts, 0 updates, items order changed)
    let swapped = ActorDirectoryCache.merge(
        existing: [existing[0], existing[1]],
        incoming: [existing[1], existing[0]],
        prependNew: true,
        reorderIncomingFirst: true
    )
    precondition(swapped.items.map(\\.id) == ["B", "A"] && swapped.items != [existing[0], existing[1]])

    // Production ActorDirectoryIndex grouping & multi-form search
    let decoded = StarsAPIClient.decode(
        data: Data(#"{"success":true,"data":{"stars":[{"id":"440","name":"三上悠亚","originalName":null,"avatar":"/a.jpg","localAvatar":null},{"id":"2","name":"桥本有菜","originalName":null,"avatar":null,"localAvatar":"/b.avif"}],"pagination":{"page":1,"limit":100,"total":2,"totalPages":1}}}"#.utf8),
        host: "getav.live"
    )!
    precondition(decoded.actors.count == 2 && decoded.actors[0].portrait?.absoluteString == "https://static.worldstatic.com/a.jpg")
    let sections = ActorDirectoryIndex.groupedSections(from: decoded.actors)
    precondition(sections.map(\\.letter) == ["Q", "S"], "Expected [Q, S], got \\(sections.map(\\.letter))")
    precondition(ActorDirectoryIndex.filter(decoded.actors, query: "橋本").count == 1, "Traditional query failed")
    precondition(ActorDirectoryIndex.filter(decoded.actors, query: "zzz").count == 0 && ActorDirectoryIndex.filter(decoded.actors, query: "ssyy").count == 1 && ActorDirectoryIndex.filter(decoded.actors, query: "sanshang").count == 1, "Pinyin query failed")
    print("[PASS] Real production Swift models verified")
    """

    let tmpFile = FileManager.default.temporaryDirectory.appendingPathComponent("getav_prod_logic_test_\(UUID().uuidString).swift")
    try! harness.write(to: tmpFile, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: tmpFile) }
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
    proc.arguments = [tmpFile.path]
    let pipe = Pipe()
    proc.standardOutput = pipe
    proc.standardError = pipe
    try! proc.run()
    proc.waitUntilExit()
    let procOut = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    precondition(proc.terminationStatus == 0, "Real production Swift logic test failed:\n\(procOut)")

    // 14. Catalog.js IP_BANNED detection & detail duplicate tag name deduplication
    let ipBannedHTML = """
    <html><body><pre>{"success":false,"error":"访问已被临时封禁","code":"IP_BANNED","reason":"自动封禁：directory_scrape_burst 连续触发","retryAfter":83699}</pre></body></html>
    """
    let ipBannedRes = await runInert(ipBannedHTML, mode: "listing", href: "https://getav.live/zh/latest")
    precondition((ipBannedRes["ipBanned"] as? Bool) == true, "Expected ipBanned=true, got: \(ipBannedRes)")
    precondition((ipBannedRes["gate"] as? Bool) != true, "IP_BANNED must not be misclassified as gate: \(ipBannedRes)")

    let dupTagDetailHTML = """
    <html><body><main>
      <h1>TEST-001 标题</h1>
      <a href="https://getav.live/zh/studios/madonna">Madonna</a>
      <a href="https://getav.live/zh/makers/madonna">madonna</a>
      <a href="https://getav.live/zh/genres/1">单体作品</a>
    </main></body></html>
    """
    let dupTagRes = await runInert(dupTagDetailHTML, mode: "detail", href: "https://getav.live/zh/videos/test-001")
    let dupTags = (dupTagRes["detail"] as? [String: Any])?["tags"] as? [[String: Any]] ?? []
    precondition(dupTags.count == 2, "Expected deduplicated 2 tags (Madonna + 单体作品), got: \(dupTags)")

    // 15. Empty works message recognition ("暂无作品" / "该演员暂未收录任何作品") & FilmMedia.js IP_BANNED fast detection
    let emptyWorksHTML = """
    <html><body><main><p>该演员暂未收录任何作品</p></main></body></html>
    """
    let emptyWorksRes = await runInert(emptyWorksHTML, mode: "listing", href: "https://getav.live/zh/stars/999?4k=1")
    precondition((emptyWorksRes["empty"] as? Bool) == true, "Expected empty=true for 暂未收录作品, got: \(emptyWorksRes)")

    let banWebView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    banWebView.loadHTMLString("<html><body><pre>{\"code\":\"IP_BANNED\",\"error\":\"访问已被临时封禁\"}</pre></body></html>", baseURL: URL(string: "https://getav.live/zh/videos/test-001"))
    try? await Task.sleep(for: .milliseconds(300))
    _ = try! await banWebView.callAsyncJavaScript("\(filmMediaJS); return true;", arguments: [:], in: nil, contentWorld: .defaultClient)
    let banInspectKind = try! await banWebView.callAsyncJavaScript(
        "const r = window.missavFilm.inspect([], 0); return r && r.kind ? String(r.kind) : '';",
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! String
    precondition(banInspectKind == "ipBanned", "Expected FilmMedia ipBanned, got: \(banInspectKind)")

    // 16. FilmMedia.js RSC videoSources extraction (uncensored default priority) + Blob URL exact match
    let ucWebView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    let ucHTML = """
    <html><body>
      <media-player><video playsinline></video></media-player>
      <script>
        self.__next_f = self.__next_f || [];
        self.__next_f.push([1, "1:[\\"$\\",\\"div\\",null,{\\"movie\\":{\\"videoSources\\":[{\\"id\\":\\"1\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"raw_1080p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/raw1080/index.txt?t=a\\\\u0026e=1\\",\\"priority\\":25},{\\"id\\":\\"2\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"raw_4k\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/raw4k/index.txt?t=b\\\\u0026e=1\\",\\"priority\\":50},{\\"id\\":\\"3\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"uc-u_480p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/uc480/index.txt?t=c\\\\u0026e=1\\",\\"priority\\":40},{\\"id\\":\\"4\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"uc-u_1080p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/uc1080/index.txt?t=d\\\\u0026e=1\\",\\"priority\\":45},{\\"id\\":\\"5\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"cn_720p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/cn720/index.txt?t=e\\\\u0026e=1\\",\\"priority\\":30},{\\"id\\":\\"6\\",\\"source\\":\\"streamtape\\",\\"type\\":\\"raw_1080p\\",\\"url\\":\\"https://streamtape.com/e/xyz\\",\\"priority\\":10}]}}]"]);
      </script>
    </body></html>
    """
    ucWebView.loadHTMLString(ucHTML, baseURL: URL(string: "https://getav.live/zh/videos/nhdtc-003"))
    try? await Task.sleep(for: .milliseconds(350))
    _ = try! await ucWebView.callAsyncJavaScript("\(filmMediaJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .defaultClient)
    let ucInspect = try! await ucWebView.callAsyncJavaScript(
        "return window.missavFilm.inspect([], 'passive');",
        arguments: [:],
        in: nil,
        contentWorld: .defaultClient
    ) as! [String: Any]
    precondition((ucInspect["kind"] as? String) == "media", "Expected media from RSC videoSources: \(ucInspect)")
    precondition((ucInspect["url"] as? String) == "https://static.worldstatic.com/cdn/assets/deliveries/v2/uc1080/index.txt?t=d&e=1",
                 "Uncensored 1080p with unescaped & must be default primary URL, got: \(ucInspect["url"] ?? "nil")")
    let lines = ucInspect["sourceLines"] as? [[String: Any]] ?? []
    let lineIDs = lines.compactMap { $0["id"] as? String }
    let lineLabels = lines.compactMap { $0["label"] as? String }
    precondition(lineIDs == ["cracked", "4k", "subtitle"], "Expected [cracked, 4k, subtitle], got: \(lineIDs)")
    precondition(lineLabels == ["无码", "4K 原版", "中字"], "Expected [无码, 4K 原版, 中字], got: \(lineLabels)")
    let ucVariants = (lines[0]["variants"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
    precondition(ucVariants == ["1080p", "480p"], "Expected uc variants [1080p, 480p], got: \(ucVariants)")

    // 16b. Blob URL exact matching when videoSources is absent (first Blob assigned to <video> must win over second Blob created later)
    let multiBlobWebView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    multiBlobWebView.loadHTMLString("<html><body><div data-media-player><video playsinline></video></div></body></html>", baseURL: URL(string: "https://getav.live/zh/videos/legacy-001"))
    try? await Task.sleep(for: .milliseconds(350))
    _ = try! await multiBlobWebView.callAsyncJavaScript("\(playlistObserverJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .page)
    _ = try! await multiBlobWebView.callAsyncJavaScript("\(filmMediaJS)\nreturn true;", arguments: [:], in: nil, contentWorld: .defaultClient)
    _ = try! await multiBlobWebView.callAsyncJavaScript(
        """
        const ucM3U8 = '#EXTM3U\\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\\nhttps://static.worldstatic.com/uc/1080/index.txt';
        const rawM3U8 = '#EXTM3U\\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\\nhttps://static.worldstatic.com/raw/1080/index.txt';
        const ucBlob = URL.createObjectURL(new Blob([ucM3U8], {type: 'application/x-mpegurl'}));
        URL.createObjectURL(new Blob([rawM3U8], {type: 'application/x-mpegurl'}));
        document.querySelector('video').src = ucBlob;
        await new Promise(r => setTimeout(r, 80));
        return true;
        """,
        arguments: [:],
        in: nil,
        contentWorld: .page
    )
    let multiBlobRecords = try! await multiBlobWebView.evaluateJavaScript("window.__missavObservedHLS()", in: nil, contentWorld: .page) as! [[String: Any]]
    let multiBlobInspect = try! await multiBlobWebView.callAsyncJavaScript(
        "return window.missavFilm.inspect(records, 'load');",
        arguments: ["records": multiBlobRecords],
        in: nil,
        contentWorld: .defaultClient
    ) as! [String: Any]
    precondition((multiBlobInspect["url"] as? String) == "https://static.worldstatic.com/uc/1080/index.txt",
                 "Active <video> blobUrl must win over later-created raw Blob, got: \(multiBlobInspect)")

    // 17. Catalog.js detail SSR media extraction (single-request fast-start: uncensored default + subtitles + streamtape filtered)
    let ssrDetailHTML = """
    <html><head>
      <meta property="og:title" content="BF-597 详情标题 | GetAV" />
    </head><body>
      <main>
        <h1>BF-597 详情标题</h1>
        <a href="https://getav.live/zh/stars/eimi">深田咏美</a>
      </main>
      <script>
        self.__next_f = self.__next_f || [];
        self.__next_f.push([1, "1:[\\"$\\",\\"div\\",null,{\\"movie\\":{\\"subtitles\\":[{\\"path\\":\\"https://static.worldstatic.com/subtitles/BF-597/en.vtt\\"},{\\"path\\":\\"https://static.worldstatic.com/subtitles/BF-597/refined/zh.vtt\\"}],\\"videoSources\\":[{\\"id\\":\\"1\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"raw_1080p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/raw1080/index.txt?t=1\\\\u0026e=9\\",\\"priority\\":25},{\\"id\\":\\"2\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"uc-u_480p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/uc480/index.txt?t=2\\\\u0026e=9\\",\\"priority\\":40},{\\"id\\":\\"3\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"uc-u_1080p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/assets/deliveries/v2/uc1080/index.txt?t=3\\\\u0026e=9\\",\\"priority\\":45},{\\"id\\":\\"4\\",\\"source\\":\\"streamtape\\",\\"type\\":\\"raw_1080p\\",\\"url\\":\\"https://streamtape.com/e/bad\\",\\"priority\\":10}]}}]"]);
      </script>
    </body></html>
    """
    let ssrDetailRes = await runInert(ssrDetailHTML, mode: "detail", href: "https://getav.live/zh/videos/bf-597")
    let ssrDetailObj = ssrDetailRes["detail"] as? [String: Any]
    precondition((ssrDetailObj?["hasRelatedSection"] as? Bool) == false, "Detail without related section must report hasRelatedSection=false")
    let ssrMedia = ssrDetailObj?["media"] as? [String: Any]
    precondition((ssrMedia?["url"] as? String) == "https://static.worldstatic.com/cdn/assets/deliveries/v2/uc1080/index.txt?t=3&e=9",
                 "SSR detail media must default to uncensored 1080p: \(ssrMedia ?? [:])")
    let ssrLineIDs = (ssrMedia?["sourceLines"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    precondition(ssrLineIDs == ["cracked", "original"], "Expected SSR sourceLines [cracked, original], got: \(ssrLineIDs)")
    let ssrSubs = ssrMedia?["subtitles"] as? [[String: Any]] ?? []
    precondition((ssrSubs.first?["label"] as? String) == "AI 精校中字", "Expected AI 精校中字 first in SSR subtitles, got: \(ssrSubs)")

    // 18. Relative filePath subtitles in movie.subtitles (SSR + FilmMedia.js)
    let relSubHTML = """
    <html><head><title>SRTD-167</title></head><body>
      <main><h1>SRTD-167 相对路径字幕</h1></main>
      <script>
        self.__next_f = self.__next_f || [];
        self.__next_f.push([1, "1:[\\"$\\",\\"div\\",null,{\\"movie\\":{\\"subtitles\\":[{\\"filePath\\":\\"/subtitles/SRTD-167/refined/zh.vtt\\",\\"language\\":\\"zh\\",\\"source\\":\\"refined\\"}],\\"videoSources\\":[{\\"id\\":\\"1\\",\\"source\\":\\"tiktok\\",\\"type\\":\\"raw_1080p\\",\\"url\\":\\"https://static.worldstatic.com/cdn/srtd167/1080/index.txt\\",\\"priority\\":25}]}}]"]);
      </script>
    </body></html>
    """
    let relSubRes = await runInert(relSubHTML, mode: "detail", href: "https://getav.ws/zh/v/srtd-167")
    let relMedia = (relSubRes["detail"] as? [String: Any])?["media"] as? [String: Any]
    let relSubs = relMedia?["subtitles"] as? [[String: Any]] ?? []
    precondition((relSubs.first?["url"] as? String) == "https://getav.ws/subtitles/SRTD-167/refined/zh.vtt",
                 "Expected relative filePath subtitle resolved to https://getav.ws/subtitles/SRTD-167/refined/zh.vtt, got: \(relSubs)")
    precondition((relSubs.first?["label"] as? String) == "AI 精校中字", "Expected AI 精校中字 label, got: \(relSubs)")

    // 19. Same-site /api/subtitle-proxy extraction, spaced JSON key, and offline error page non-recognition
    let proxySubHTML = """
    <html><head><title>SRTD-167</title></head><body>
      <main><h1>SRTD-167 代理字幕</h1></main>
      <script>
        const payload = {
          "subtitles": [
            {"filePath": "/api/subtitle-proxy?id=1&lang=en", "language": "en", "source": "auto"},
            {"filePath": "/api/subtitle-proxy?id=2&lang=zh", "language": "zh", "source": "refined"}
          ],
          "videoSources": [
            {"id": "1", "source": "tiktok", "type": "raw_1080p", "url": "https://static.worldstatic.com/cdn/srtd167/1080/index.txt", "priority": 25}
          ]
        };
      </script>
    </body></html>
    """
    let proxySubRes = await runInert(proxySubHTML, mode: "detail", href: "https://getav.ws/zh/v/srtd-167")
    let proxySubs = ((proxySubRes["detail"] as? [String: Any])?["media"] as? [String: Any])?["subtitles"] as? [[String: Any]] ?? []
    precondition((proxySubs.first?["url"] as? String) == "https://getav.ws/api/subtitle-proxy?id=2&lang=zh",
                 "Expected same-site refined subtitle-proxy sorted first, got: \(proxySubs)")
    precondition((proxySubs.first?["label"] as? String) == "AI 精校中字", "Expected AI 精校中字 for refined proxy sub, got: \(proxySubs)")

    let offlineErrHTML = """
    <html><head><title>您已离线</title></head><body>
      <main><h1>您已离线</h1><p>未连接到互联网</p></main>
    </body></html>
    """
    let offlineErrRes = await runInert(offlineErrHTML, mode: "detail", href: "https://getav.ws/zh/v/srtd-167")
    precondition((offlineErrRes["detail"] as? [String: Any]) == nil,
                 "Offline browser error page must not be recognized as valid film detail: \(offlineErrRes)")

    print("[PASS] GetAV Catalog.js, FilmMedia.js, Actors & Listing Filters regression suite (all 19 groups, incl. production Swift models)")
}

var completed = false
Task { @MainActor in
    await runSuite()
    completed = true
}
let deadline = Date(timeIntervalSinceNow: 15)
while !completed && Date() < deadline {
    RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.05))
}
if !completed {
    fputs("[FAIL] Regression test suite timed out before completion!\n", stderr)
    exit(1)
}
exit(0)
