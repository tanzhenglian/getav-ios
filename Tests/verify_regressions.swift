import Foundation
import WebKit

@MainActor
func runSuite() async {
    let repoRoot = "/Users/tanzhenglian/.gemini/antigravity/scratch/getav-ios"
    let catalogJS = try! String(contentsOfFile: "\(repoRoot)/GetAV/Catalog.js", encoding: .utf8)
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

    print("[PASS] GetAV Catalog.js & FilmMedia.js WebKit regression suite (all 7 groups)")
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
