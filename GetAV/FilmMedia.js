// Installed in the detail playback WebView to skip pre-roll ads safely and locate the real film stream.
(() => {
  const widget = "media-player, [data-media-player], .vds-video-layout, .plyr, .video-js, #player, [data-player], .jwplayer";
  const unwanted = 'a[href], .thumbnail, [class*="preview"], [class*="trailer"], .advertisement, [class*="ad-"], [id*="ad-"]';
  const prepared = new WeakSet();
  const slots = new WeakMap();
  const prefix = "missav-film-frame:";
  const area = node => node.clientWidth * node.clientHeight;
  const mediaURL = value => {
    if (!value) return "";
    try {
      const u = new URL(value, document.baseURI);
      if (!/^https?:$/.test(u.protocol) || u.username || u.password ||
          /(?:^|[/.\-_])(preview|trailer|thumbnail|ads?|preroll|vast|banner|promo)(?:[/.\-_]|$)/i.test(u.pathname) ||
          /(?:doubleclick|googlesyndication|exoclick|juicyads|trafficjunky|camsk5|stripchat|chaturbate)/i.test(u.hostname)) {
        return "";
      }
      return u.href;
    } catch { return ""; }
  };

  function applyAudioAllowance(allowed) {
    window.__getavAllowAudio = !!allowed;
    if (allowed) {
      document.querySelectorAll("video,audio").forEach(el => {
        if (el instanceof HTMLMediaElement) el.muted = false;
      });
    } else {
      document.querySelectorAll("video,audio").forEach(mute);
    }
  }

  window.addEventListener("message", e => {
    if (typeof e.data !== "string") return;
    if (window !== window.top && e.source === window.parent && e.data.startsWith(prefix)) {
      window.webkit?.messageHandlers?.filmFrame?.postMessage(e.data.slice(prefix.length));
    }
  });

  function mute(el) {
    if (window.__getavAllowAudio) return;
    if (el instanceof HTMLMediaElement) {
      if (!el.muted) el.muted = true;
      if (el instanceof HTMLVideoElement && !el.playsInline) el.playsInline = true;
    }
  }
  for (const event of ["loadstart", "play", "playing", "volumechange"]) {
    document.addEventListener(event, e => mute(e.target), true);
  }

  function playAdVideosMuted() {
    document.querySelectorAll("video").forEach(v => {
      mute(v);
      if (v.paused && (v.currentSrc || v.src || v.querySelector("source[src]"))) {
        v.play().catch(() => {});
      }
    });
  }

  function detectAndHandleAd() {
    const visibleEl = el => el && !!(el.offsetWidth || el.offsetHeight || el.getClientRects().length);
    const buttons = [...document.querySelectorAll("button, [role=button]")].filter(visibleEl);
    const skipBtn = buttons.find(b => /跳过广告|跳過廣告|skip ad/i.test((b.textContent || "").trim()));
    if (skipBtn && !skipBtn.disabled && skipBtn.getAttribute("aria-disabled") !== "true") {
      try { skipBtn.click(); } catch {}
      playAdVideosMuted();
      return true;
    }
    const waitSkip = buttons.find(b => /\d+\s*秒后可跳过|\d+\s*秒後可跳過|skip in \d+/i.test((b.textContent || "").trim()));
    if (waitSkip) {
      playAdVideosMuted();
      return true;
    }
    const adBadge = [...document.querySelectorAll("span, div, p")].some(el => {
      if (el.childElementCount > 1 || !visibleEl(el)) return false;
      const t = (el.textContent || "").trim();
      return /^广告\s*[•·]|^廣告\s*[•·]|^Ad\s*[•·]\s*\d+s/i.test(t);
    });
    if (adBadge) {
      playAdVideosMuted();
      return true;
    }
    return false;
  }

  function subtitlePriority(track) {
    const u = (track.url || "").toLowerCase();
    const lang = (track.lang || "").toLowerCase();
    if (/\/refined\/zh\.vtt(?:\?|$)/.test(u)) return 100;
    if (/\/refined\/zh[-_]?tw\.vtt(?:\?|$)/.test(u)) return 90;
    if (/\/refined\/[^/]+\.vtt(?:\?|$)/.test(u)) return 80;
    if (/\/zh\.vtt(?:\?|$)/.test(u) || lang === "zh" || lang === "zh-cn" || lang === "zh-hans") return 60;
    if (/\/zh[-_]?tw\.vtt(?:\?|$)/.test(u) || lang === "zh-hant" || lang === "zh-tw") return 50;
    return 10;
  }

  function collectSubtitles(main) {
    const byUrl = new Map();
    const addTrack = (rawUrl, label, lang) => {
      const u = mediaURL(rawUrl);
      if (!u) return;
      const lower = u.toLowerCase();
      const detectedLang = lang || (/\/zh[-_]?tw\.vtt/.test(lower) ? "zh-Hant" : /\/zh\.vtt/.test(lower) ? "zh" : "und");
      const detectedLabel = /\/refined\/zh\.vtt/.test(lower)
        ? "AI 精校中字"
        : /\/refined\/zh[-_]?tw\.vtt/.test(lower)
          ? "AI 精校繁中"
          : (label || (detectedLang.startsWith("zh") ? "中文字幕" : "字幕"));
      if (!byUrl.has(u)) {
        byUrl.set(u, {url: u, label: detectedLabel, lang: detectedLang});
      }
    };
    if (main) {
      for (const t of main.querySelectorAll("track[src]")) {
        addTrack(t.getAttribute("src"), t.label, t.srclang);
      }
    }
    for (const e of performance.getEntriesByType("resource")) {
      if (/\.vtt(?:\?|$)/i.test(e.name)) {
        addTrack(e.name, "", "");
      }
    }
    try {
      const scriptText = [...document.querySelectorAll("script")].map(s => s.textContent || "").join("\n");
      const vttMatches = scriptText.match(/https?:\/\/[^"'\\\s]+\.vtt(?:\?[^"'\\\s]*)?/gi) || [];
      for (const raw of vttMatches) {
        addTrack(raw, "", "");
      }
    } catch {}
    return [...byUrl.values()]
      .sort((a, b) => subtitlePriority(b) - subtitlePriority(a))
      .slice(0, 8);
  }

  function pickManifest(records, direct, allowTiming) {
    const entries = records.filter(r => r && mediaURL(r.url));
    const matches = direct ? entries.filter(r => r.url === direct || r.requested === direct) : [];
    const exact = matches.find(r => r.body || r.typed) || matches[0];
    if (exact) return exact;
    const confirmed = entries.filter(r => r.body || r.typed);
    const pool = confirmed.length ? confirmed : allowTiming ? entries : [];
    const children = new Set(pool.flatMap(r => r.children || []));
    const aliases = new Set(pool.filter(r => r.requested !== r.url).map(r => r.requested));
    const roots = pool.filter(r => !children.has(r.url) && !children.has(r.requested) && !aliases.has(r.url));
    if (roots.length === 1) return roots[0];
    if (roots.length) {
      const named = roots.filter(r =>
        (Array.isArray(r.variants) && r.variants.length > 0) ||
        /\/(?:master|playlist|index|multivariant)\.m3u8$/i.test(new URL(r.url).pathname)
      );
      if (named.length >= 1) return named[named.length - 1];
      return roots[roots.length - 1];
    }
    return null;
  }

  window.missavFilm = {
    setAllowAudio(allowed) {
      applyAudioAllowance(allowed);
    },
    subtitles() {
      const main = document.querySelector("video");
      return collectSubtitles(main);
    },
    inspect(records, stage) {
    if (!document.querySelector("video, media-player, [data-media-player], .vds-video-layout, #player, [data-player], .plyr") &&
        /IP_BANNED|访问已被临时封禁|訪問已被臨時封禁|directory_scrape_burst/i.test((document.body?.innerText || "").slice(0, 16384))) {
      return {kind: "ipBanned"};
    }
    if (document.querySelector("#challenge-running, #challenge-stage") ||
        [...document.querySelectorAll('dialog[open], [role="dialog"][aria-modal="true"], .fixed.inset-0')]
          .some(el => el.getClientRects().length && /(?:年满|年滿|满|滿|over|aged?)\s*(?:18|21)|(?:18|21)\s*(?:岁|歲|\+)|age verification|年龄验证|年齡驗證|安全验证|安全驗證|verify you are human/i.test(el.textContent))) {
      return {kind: "gate"};
    }

    if (detectAndHandleAd()) {
      document.querySelectorAll("video,audio").forEach(mute);
      return {kind: "ad"};
    }

    const videos = [...document.querySelectorAll("video")].filter(v => !v.closest(unwanted));
    const main = videos.find(v => v.closest(widget)) || videos.sort((a, b) => area(b) - area(a))[0];
    if (!main) {
      const frame = [...document.querySelectorAll("iframe")].filter(f => !f.closest(unwanted) &&
        (f.closest(widget) || f.hasAttribute("allowfullscreen"))).sort((a, b) => area(b) - area(a))[0];
      if (frame?.contentWindow) {
        if (!slots.has(frame)) slots.set(frame, crypto.randomUUID());
        const slot = slots.get(frame);
        frame.contentWindow.postMessage(prefix + slot, "*");
        return {kind: "frame", slot};
      }
      if (!document.querySelector(widget) && window === window.top && !records.some(r => r.body)) return {kind: "missing"};
    }
    if (main?.mediaKeys || main?.webkitKeys) return {kind: "protected"};

    const direct = main && [
      main.currentSrc,
      ...[...main.querySelectorAll("source[src]")].filter(s => !s.type || main.canPlayType(s.type)).map(s => s.src),
      main.src
    ].map(mediaURL).find(Boolean);

    const observed = performance.getEntriesByType("resource").filter(e =>
      ["fetch", "xmlhttprequest", "video", "other"].includes(e.initiatorType) && !(e.responseStatus >= 400)
    );
    const requestedOrigins = new Set(observed.map(e => mediaURL(e.name)).filter(Boolean).map(u => new URL(u).origin));
    const candidates = Array.isArray(records) ? records.slice(0, 48) : [];
    const known = new Set(candidates.flatMap(r => [r.url, r.requested]));
    for (const e of observed) {
      const u = mediaURL(e.name);
      if (u && !known.has(u) && /\.m3u8$/i.test(new URL(u).pathname)) {
        known.add(u);
        candidates.push({url: u, requested: u, typed: false, body: false});
      }
    }
    const manifest = pickManifest(candidates, direct, !!main);
    const chosen = direct && direct !== manifest?.requested && direct !== manifest?.url ? null : manifest;
    if (chosen?.protected) return {kind: "protected"};

    const entry = chosen && (chosen.body || chosen.typed) ? mediaURL(chosen.requested) : "";
    const url = entry || chosen?.url || direct;
    if (url) {
      const playlists = new Set();
      const origins = new Set([new URL(url).origin]);
      if (chosen) {
        playlists.add(url);
        playlists.add(chosen.url);
        origins.add(new URL(chosen.url).origin);
        const related = [chosen];
        for (const r of related) {
          for (const o of r.mediaOrigins || []) if (requestedOrigins.has(o)) origins.add(o);
          for (const child of r.children || []) {
            if (playlists.has(child)) continue;
            playlists.add(child);
            const item = candidates.find(c => c.url === child || c.requested === child);
            if (item && !related.includes(item)) {
              related.push(item);
              playlists.add(item.url);
            }
          }
        }
      }
      const variants = [];
      if (chosen && Array.isArray(chosen.variants)) {
        for (const item of chosen.variants) {
          const variantURL = mediaURL(item?.url);
          if (!variantURL) continue;
          const width = Number(item.width || 0);
          const height = Number(item.height || 0);
          const bandwidth = Number(item.bandwidth || 0);
          const name = typeof item.name === "string" ? item.name.trim() : "";
          const label = height >= 2160
            ? "4K (2160p)"
            : (height > 0 ? `${height}p` : (name || (bandwidth > 0 ? `${Math.round(bandwidth / 1000)}kbps` : "默认")));
          playlists.add(variantURL);
          origins.add(new URL(variantURL).origin);
          variants.push({url: variantURL, label, width, height, bandwidth});
        }
      }
      for (const e of observed) {
        const u = mediaURL(e.name);
        if (u && /\.(?:m3u8|m4s|mp4|ts|aac|vtt)$/i.test(new URL(u).pathname)) origins.add(new URL(u).origin);
      }
      return {
        kind: "media",
        url,
        page: location.href,
        userAgent: navigator.userAgent,
        policy: document.querySelector('meta[name="referrer"]')?.content || "strict-origin-when-cross-origin",
        cors: !!chosen || (main && main.crossOrigin !== null),
        origins: [...origins],
        playlists: [...playlists],
        subtitles: collectSubtitles(main),
        variants
      };
    }

    if (main && stage !== "passive") {
      document.querySelectorAll("video,audio").forEach(mute);
      main.preload = "metadata";
      if (stage === "prepare") return {kind: "prime"};
      if (!prepared.has(main)) {
        prepared.add(main);
        if (main.networkState === HTMLMediaElement.NETWORK_EMPTY && (main.src || main.querySelector("source[src]"))) main.load();
        main.play().catch(() => {});
      }
    }
    return {kind: "missing"};
  }};
})();
