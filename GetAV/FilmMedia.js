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
    const label = (track.label || "").toLowerCase();
    if (/\/refined\/zh\.vtt(?:\?|$)/.test(u) || label.includes("精校中字")) return 100;
    if (/\/refined\/zh[-_]?tw\.vtt(?:\?|$)/.test(u) || label.includes("精校繁中")) return 90;
    if (/\/refined\/[^/]+\.vtt(?:\?|$)/.test(u) || label.includes("精校")) return 80;
    if (/\/zh\.vtt(?:\?|$)/.test(u) || lang === "zh" || lang === "zh-cn" || lang === "zh-hans") return 60;
    if (/\/zh[-_]?tw\.vtt(?:\?|$)/.test(u) || lang === "zh-hant" || lang === "zh-tw") return 50;
    return 10;
  }

  function findFiberMovie(anchorEl) {
    const startNodes = [anchorEl, document.querySelector(widget), document.querySelector("video")].filter(Boolean);
    for (const node of startNodes) {
      try {
        const fk = Object.keys(node).find(k => k.indexOf("__reactFiber") === 0);
        if (!fk) continue;
        let cur = node[fk];
        for (let i = 0; i < 45 && cur; i++, cur = cur.return) {
          const m = cur.memoizedProps?.movie;
          if (m && typeof m === "object" && (Array.isArray(m.videoSources) || Array.isArray(m.subtitles))) {
            return m;
          }
        }
      } catch {}
    }
    return null;
  }

  function normalizeSubUrl(raw, rootRelative = true) {
    if (!raw || typeof raw !== "string") return "";
    const cleaned = raw.trim().replace(/\\\//g, "/").replace(/\\u0026/gi, "&").replace(/\\u002f/gi, "/");
    if (!cleaned) return "";
    if (!rootRelative || /^https?:\/\//i.test(cleaned) || cleaned.startsWith("/")) return cleaned;
    return "/" + cleaned;
  }

  function isSameSiteSubtitleProxy(href) {
    try {
      const parsed = new URL(href);
      return parsed.origin === location.origin && /^\/api\/subtitle-proxy(?:\/|$)/i.test(parsed.pathname);
    } catch {
      return false;
    }
  }

  function collectSubtitles(main, fiberMovie) {
    const byUrl = new Map();
    const addTrack = (rawUrl, label, lang, rootRelative = true, allowProxy = false) => {
      const u = mediaURL(normalizeSubUrl(rawUrl, rootRelative));
      if (!u) return;
      const isVtt = /\.vtt(?:\?|$)/i.test(u);
      if (!isVtt && !(allowProxy && isSameSiteSubtitleProxy(u))) return;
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
    const ingestSubtitleObjects = list => {
      if (!Array.isArray(list)) return;
      for (const s of list) {
        if (!s || typeof s !== "object") continue;
        const candidate = s.filePath || s.path || s.url || s.src || "";
        if (candidate) {
          const lang = String(s.language || s.lang || "").trim();
          const isRefined = String(s.source || "").toLowerCase() === "refined";
          const lbl = isRefined && /^zh[-_]?tw|^zh[-_]?hant/i.test(lang)
            ? "AI 精校繁中"
            : isRefined && /^zh/i.test(lang)
              ? "AI 精校中字"
              : String(s.label || "");
          addTrack(candidate, lbl, lang, true, true);
        }
      }
    };
    const resolvedFiber = fiberMovie || findFiberMovie(main);
    ingestSubtitleObjects(resolvedFiber?.subtitles);
    ingestSubtitleObjects(parseScriptJsonArray("subtitles"));
    for (const t of document.querySelectorAll("track[src]")) {
      addTrack(t.getAttribute("src"), t.label || t.getAttribute("label") || "", t.srclang || t.getAttribute("srclang") || "", false, true);
    }
    for (const e of performance.getEntriesByType("resource")) {
      if (/\.vtt(?:\?|$)/i.test(e.name) || isSameSiteSubtitleProxy(e.name)) {
        addTrack(e.name, "", "", true, true);
      }
    }
    try {
      const scriptText = [...document.querySelectorAll("script")]
        .map(s => s.textContent || "")
        .join("\n")
        .replace(/\\\//g, "/")
        .replace(/\\u0026/gi, "&")
        .replace(/\\u002f/gi, "/");
      const vttMatches = scriptText.match(/https?:\/\/[^"'\\\s]+\.vtt(?:\?[^"'\\\s]*)?/gi) || [];
      for (const raw of vttMatches) {
        addTrack(raw, "", "", true, false);
      }
      const relVttRe = /["'](\/[^"'\\\s]+\.vtt(?:\?[^"'\\\s]*)?)["']/gi;
      let relMatch;
      while ((relMatch = relVttRe.exec(scriptText)) !== null) {
        addTrack(relMatch[1], "", "", true, false);
      }
      const proxyRe = /["'](\/api\/subtitle-proxy[^"'\\\s]*)["']/gi;
      let proxyMatch;
      while ((proxyMatch = proxyRe.exec(scriptText)) !== null) {
        addTrack(proxyMatch[1], "", "", true, true);
      }
    } catch {}
    return [...byUrl.values()]
      .sort((a, b) => subtitlePriority(b) - subtitlePriority(a))
      .slice(0, 8);
  }

  function buildSubDiag(main, fiberMovie) {
    try {
      const f = fiberMovie || findFiberMovie(main);
      const arr = parseScriptJsonArray("subtitles");
      const tracks = document.querySelectorAll("track").length;
      const fSubs = Array.isArray(f?.subtitles) ? f.subtitles : [];
      const first = fSubs[0] || arr[0] || null;
      const rawPath = first && typeof first === "object"
        ? String(first.filePath || first.path || first.url || first.src || "")
        : "";
      const pathKind = !rawPath ? "none" : rawPath.split("?")[0].slice(0, 48);
      return `fiber=${fSubs.length} arr=${arr.length} track=${tracks} path=${pathKind}`;
    } catch {
      return "";
    }
  }

  function sourceFamily(rawType) {
    const t = String(rawType || "").trim().toLowerCase();
    if (/cn|sub|中字|字幕/.test(t)) return "cn";
    if (/^(?:uc|u(?:$|[_-])|cracked)/.test(t) || /uc|cracked|無碼|无码/.test(t)) return "uc";
    return "raw";
  }

  function resolutionFromType(rawType) {
    const t = String(rawType || "").trim().toLowerCase();
    if (t.includes("4k") || t.includes("2160")) return {width: 3840, height: 2160, bandwidth: 4500000, label: "4K (2160p)"};
    if (t.includes("1440") || t.includes("2k")) return {width: 2560, height: 1440, bandwidth: 2600000, label: "1440p"};
    if (t.includes("1080") || t.includes("fhd")) return {width: 1920, height: 1080, bandwidth: 1400000, label: "1080p"};
    if (t.includes("720") || /(?:^|[_-])hd(?:$|[_-])/.test(t)) return {width: 1280, height: 720, bandwidth: 850000, label: "720p"};
    if (t.includes("480") || /(?:^|[_-])sd(?:$|[_-])/.test(t)) return {width: 854, height: 480, bandwidth: 450000, label: "480p"};
    if (t.includes("360")) return {width: 640, height: 360, bandwidth: 300000, label: "360p"};
    if (t.includes("240")) return {width: 426, height: 240, bandwidth: 180000, label: "240p"};
    return {width: 0, height: 0, bandwidth: 0, label: "默认"};
  }

  function extractJsonArrayAt(text, openBracketIndex, rscEscaped) {
    let depth = 0;
    let inString = false;
    let escaped = false;
    for (let i = openBracketIndex; i < text.length; i++) {
      const ch = text[i];
      if (rscEscaped) {
        if (inString) {
          if (text.startsWith('\\\\\\"', i)) {
            i += 2;
            continue;
          }
          if (text.startsWith("\\\\", i)) {
            i += 1;
            continue;
          }
          if (text.startsWith('\\"', i)) {
            inString = false;
            i += 1;
            continue;
          }
          if (ch === '"') return null;
          continue;
        }
        if (text.startsWith('\\"', i)) {
          inString = true;
          i += 1;
          continue;
        }
        if (ch === '"') return null;
        if (ch === "[") {
          depth++;
        } else if (ch === "]") {
          depth--;
          if (depth === 0) return text.slice(openBracketIndex, i + 1);
        }
        continue;
      }
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (ch === "\\") {
          escaped = true;
        } else if (ch === '"') {
          inString = false;
        }
        continue;
      }
      if (ch === '"') {
        inString = true;
      } else if (ch === "[") {
        depth++;
      } else if (ch === "]") {
        depth--;
        if (depth === 0) return text.slice(openBracketIndex, i + 1);
      }
    }
    return null;
  }

  function findArrayStartAfterKey(content, afterKeyIdx) {
    let i = afterKeyIdx;
    while (i < content.length && /\s/.test(content[i])) i++;
    if (content[i] !== ":") return -1;
    i++;
    while (i < content.length && /\s/.test(content[i])) i++;
    return content[i] === "[" ? i : -1;
  }

  function parseScriptJsonArray(key) {
    const scripts = [...document.querySelectorAll("script")];
    const escapedKey = `\\"${key}\\"`;
    const rawKey = `"${key}"`;
    for (const s of scripts) {
      const content = s.textContent || "";
      if (!content.includes(key)) continue;
      let searchFrom = 0;
      while (searchFrom < content.length) {
        const escapedIdx = content.indexOf(escapedKey, searchFrom);
        if (escapedIdx < 0) break;
        const afterKey = escapedIdx + escapedKey.length;
        const start = findArrayStartAfterKey(content, afterKey);
        if (start >= 0) {
          const slice = extractJsonArrayAt(content, start, true);
          if (slice) {
            try {
              const decoded = JSON.parse('"' + slice + '"');
              const parsed = JSON.parse(decoded);
              if (Array.isArray(parsed) && parsed.length) return parsed;
            } catch {}
          }
        }
        searchFrom = afterKey;
      }
      searchFrom = 0;
      while (searchFrom < content.length) {
        const rawIdx = content.indexOf(rawKey, searchFrom);
        if (rawIdx < 0) break;
        const afterKey = rawIdx + rawKey.length;
        const start = findArrayStartAfterKey(content, afterKey);
        if (start >= 0) {
          const slice = extractJsonArrayAt(content, start, false);
          if (slice) {
            try {
              const parsed = JSON.parse(slice);
              if (Array.isArray(parsed) && parsed.length) return parsed;
            } catch {}
          }
        }
        searchFrom = afterKey;
      }
    }
    return [];
  }

  function parseVideoSourcesFromScripts() {
    return parseScriptJsonArray("videoSources");
  }

  function extractStructuredSourceLines(observedRecords) {
    const rawSources = parseVideoSourcesFromScripts();
    if (!rawSources.length) return [];

    // 合并已观测到的更精确清晰度元数据（如 width/height/bandwidth）
    const observedVariantByUrl = new Map();
    for (const rec of observedRecords || []) {
      for (const v of rec?.variants || []) {
        const vu = mediaURL(v?.url);
        if (vu && !observedVariantByUrl.has(vu)) observedVariantByUrl.set(vu, v);
      }
    }

    const families = new Map();
    for (const item of rawSources) {
      if (!item || typeof item !== "object") continue;
      if (String(item.source || "").toLowerCase() === "streamtape") continue;
      const u = mediaURL(item.url);
      if (!u) continue;
      const fam = sourceFamily(item.type);
      if (!families.has(fam)) families.set(fam, []);
      families.get(fam).push({url: u, type: String(item.type || ""), priority: Number(item.priority || 0)});
    }

    const orderPriority = {cracked: 0, "4k": 1, original: 2, subtitle: 3};
    const groups = [];
    for (const [fam, list] of families.entries()) {
      const byKey = new Map();
      for (const entry of list) {
        const inferred = resolutionFromType(entry.type);
        const obs = observedVariantByUrl.get(entry.url);
        const width = Number(obs?.width || inferred.width || 0);
        const height = Number(obs?.height || inferred.height || 0);
        const bandwidth = Number(obs?.bandwidth || inferred.bandwidth || 0);
        const label = height >= 2160
          ? "4K (2160p)"
          : (height > 0 ? `${height}p` : inferred.label);
        const key = height > 0 ? `h:${height}` : `u:${entry.url}`;
        const existing = byKey.get(key);
        if (!existing || entry.priority > existing._priority || bandwidth > existing.bandwidth) {
          byKey.set(key, {url: entry.url, label, width, height, bandwidth, _priority: entry.priority});
        }
      }
      const variants = [...byKey.values()]
        .sort((a, b) => (b.height - a.height) || (b.bandwidth - a.bandwidth))
        .map(({url, label, width, height, bandwidth}) => ({url, label, width, height, bandwidth}));
      if (!variants.length) continue;

      const has4K = variants.some(v => v.height >= 2160);
      let id = "original";
      let label = "原版";
      if (fam === "uc") {
        id = "cracked";
        label = "无码";
      } else if (fam === "cn") {
        id = "subtitle";
        label = "中字";
      } else if (has4K) {
        id = "4k";
        label = "4K 原版";
      }
      groups.push({id, label, url: variants[0].url, variants});
    }

    return groups.sort((a, b) => (orderPriority[a.id] ?? 99) - (orderPriority[b.id] ?? 99));
  }

  function pickManifest(records, direct, allowTiming, rawDirect) {
    const entries = records.filter(r => r && mediaURL(r.url));
    if (rawDirect && /^blob:/i.test(rawDirect)) {
      const blobMatch = entries.find(r => r.blobUrl === rawDirect);
      if (blobMatch) return blobMatch;
    }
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

    const rawDirect = main && [
      main.currentSrc,
      ...[...main.querySelectorAll("source[src]")].filter(s => !s.type || main.canPlayType(s.type)).map(s => s.src),
      main.src
    ].find(Boolean) || "";
    const direct = mediaURL(rawDirect);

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

    const structuredLines = extractStructuredSourceLines(candidates);
    if (structuredLines.length > 0) {
      const primary = structuredLines[0];
      const playlists = new Set();
      const origins = new Set([new URL(primary.url).origin]);
      for (const line of structuredLines) {
        playlists.add(line.url);
        origins.add(new URL(line.url).origin);
        for (const v of line.variants) {
          playlists.add(v.url);
          origins.add(new URL(v.url).origin);
        }
      }
      for (const e of observed) {
        const u = mediaURL(e.name);
        if (u && /\.(?:m3u8|m4s|mp4|ts|aac|vtt)$/i.test(new URL(u).pathname)) origins.add(new URL(u).origin);
      }
      const fiberMovie = findFiberMovie(main);
      const subs = collectSubtitles(main, fiberMovie);
      return {
        kind: "media",
        url: primary.url,
        page: location.href,
        userAgent: navigator.userAgent,
        policy: document.querySelector('meta[name="referrer"]')?.content || "strict-origin-when-cross-origin",
        cors: true,
        origins: [...origins],
        playlists: [...playlists],
        subtitles: subs,
        subDiag: subs.length ? "" : buildSubDiag(main, fiberMovie),
        variants: primary.variants,
        sourceLines: structuredLines
      };
    }

    const manifest = pickManifest(candidates, direct, !!main, rawDirect);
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
      const fiberMovie = findFiberMovie(main);
      const subs = collectSubtitles(main, fiberMovie);
      return {
        kind: "media",
        url,
        page: location.href,
        userAgent: navigator.userAgent,
        policy: document.querySelector('meta[name="referrer"]')?.content || "strict-origin-when-cross-origin",
        cors: !!chosen || (main && main.crossOrigin !== null),
        origins: [...origins],
        playlists: [...playlists],
        subtitles: subs,
        subDiag: subs.length ? "" : buildSubDiag(main, fiberMovie),
        variants,
        sourceLines: []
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
