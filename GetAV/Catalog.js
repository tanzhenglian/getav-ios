((mode, doc, pageHref, allowedHosts) => {
  const d = doc || document;
  const isInert = !d.defaultView;
  const loc = new URL(pageHref || location.href);
  const baseHref = pageHref || d.baseURI || loc.href;
  const detailPage = mode === "detail";
  const compact = value => (value || "").replace(/\s+/g, " ").trim();

  const hasHiddenInlineStyle = (el, checkVisibility) => {
    const pattern = checkVisibility ? /\b(?:display\s*:\s*none|visibility\s*:\s*hidden)\b/i : /\bdisplay\s*:\s*none\b/i;
    for (let node = el; node && node.nodeType === 1; node = node.parentElement) {
      const style = node.getAttribute("style");
      if (style && pattern.test(style)) return true;
    }
    return false;
  };
  const visible = el => {
    if (!el) return false;
    if (isInert) {
      return !el.closest('template,noscript,[hidden],[aria-hidden="true"],[x-cloak],.hidden') &&
        !hasHiddenInlineStyle(el, false);
    }
    return !!(el.offsetWidth || el.offsetHeight || el.getClientRects().length);
  };
  const shown = el => {
    if (!el || el.closest('template,noscript,[hidden],[aria-hidden="true"],[x-cloak]')) return false;
    if (isInert) {
      return !el.closest(".hidden") && !hasHiddenInlineStyle(el, true);
    }
    if (typeof el.checkVisibility === "function") {
      return el.checkVisibility({visibilityProperty: true, opacityProperty: true});
    }
    return visible(el);
  };
  const imgShown = el => {
    if (!el || el.closest('template,noscript,[hidden],[aria-hidden="true"]')) return false;
    if (isInert) {
      if (el.parentElement?.closest('[x-cloak]')) return false;
      return !el.closest(".hidden") && !hasHiddenInlineStyle(el, true);
    }
    if (el.closest('[x-cloak]')) return false;
    if (typeof el.checkVisibility === "function") {
      return el.checkVisibility({visibilityProperty: true, opacityProperty: false});
    }
    return visible(el);
  };
  const textOf = el => el ? (isInert ? (el.textContent || "") : (el.innerText || "")) : "";
  const visibleInnerText = el => {
    if (!el) return "";
    if (!isInert) return el.innerText || "";
    let out = "";
    for (const node of el.childNodes) {
      if (node.nodeType === Node.TEXT_NODE) {
        out += node.textContent || "";
      } else if (node.nodeType === Node.ELEMENT_NODE &&
                 !node.matches("script,style,template,noscript") && shown(node)) {
        out += visibleInnerText(node);
      }
    }
    return out;
  };
  const hasVisibleEmptyText = (scope, pattern) => {
    if (!scope) return false;
    const busy = [...scope.querySelectorAll('[aria-busy=true],[role=progressbar],.animate-spin')].some(visible);
    if (busy) return false;
    return [...scope.querySelectorAll("p,span,div,li,h2,h3,[role=status]")].some(el =>
      !el.childElementCount && !el.closest("header,nav,aside,footer,form,script,style,template,noscript") &&
      shown(el) && pattern.test(compact(textOf(el)))
    );
  };

  const hasSiteContent = !!d.querySelector(
    'a[href*="/videos/"], .thumbnail, [data-video-id], video, #player, [data-player], .plyr, media-player, [data-media-player], .vds-video-layout, main a[href*="/stars/"], main a[href*="/genres/"], main a[href*="/studios/"], main a[href*="/series/"], main a[href*="/codes/"], main a[href*="/directors/"]'
  );
  const challengeSelectors = [
    "#challenge-stage", "#challenge-running", "#challenge-form", "#turnstile-wrapper",
    '[id^="cf-chl"]', '[class*="cf-chl"]', 'input[name="cf-turnstile-response"]', ".cf-turnstile",
    'iframe[src*="challenges.cloudflare.com"]', 'meta[http-equiv="refresh" i][content*="__cf_chl"]'
  ].join(",");
  const challengeTitle = /^(?:just a moment|attention required|one more step|请稍候|請稍候|安全验证|安全驗證|正在进行安全验证|正在進行安全驗證)/i;
  const challengeCopy = /正在进行安全验证|正在進行安全驗證|验证您是真人|驗證您是真人|确认您是真人|確認您是真人|verify you are human|performing security verification|checking if the site connection is secure|checking your browser|enable javascript and cookies to continue|needs to review the security of your connection/i;
  const ipBannedCopy = /IP_BANNED|访问已被临时封禁|訪問已被臨時封禁|directory_scrape_burst/i;
  const bodyCopy = !hasSiteContent ? compact(textOf(d.body)).slice(0, 1200) : "";
  if (!hasSiteContent && ipBannedCopy.test(bodyCopy)) {
    return JSON.stringify({films: [], ipBanned: true});
  }

  function measureGateRect() {
    if (isInert) return null;
    const candidates = [
      d.querySelector('iframe[src*="challenges.cloudflare.com"]'),
      d.querySelector("#turnstile-wrapper"),
      d.querySelector(".cf-turnstile"),
      d.querySelector('input[name="cf-turnstile-response"]')?.parentElement,
      d.querySelector("#challenge-stage")
    ].filter(Boolean);
    for (const el of candidates) {
      const rect = el.getBoundingClientRect();
      if (rect.width >= 160 && rect.height >= 40) {
        return {
          x: Math.max(0, Math.round(rect.left + window.scrollX)),
          y: Math.max(0, Math.round(rect.top + window.scrollY)),
          width: Math.round(rect.width),
          height: Math.round(rect.height)
        };
      }
    }
    return null;
  }

  const gates = d.querySelectorAll('dialog[open], [role="dialog"], .fixed.inset-0, #challenge-running');
  if (d.querySelector("#challenge-stage, #challenge-running, #challenge-form") ||
      (!hasSiteContent && (
        !!d.querySelector(challengeSelectors) ||
        challengeTitle.test(compact(d.title)) ||
        challengeCopy.test(bodyCopy)
      )) ||
      [...gates].some(el => {
        if (isInert && el.closest("[x-show]") && !el.matches("#challenge-running, dialog[open]")) return false;
        const text = compact(el.textContent);
        if (/搜番号|热门搜索|按 ESC 关闭/i.test(text)) return false;
        return visible(el) && /(?:年满|年滿|满|滿|over|aged?)\s*(?:18|21)|(?:18|21)\s*(?:岁|歲|\+)|age verification|年龄验证|年齡驗證|verify you are human|安全验证|安全驗證/i.test(text);
      })) {
    return JSON.stringify({films: [], gate: true, gateRect: measureGateRect()});
  }

  function url(value) {
    if (!value) return null;
    try {
      const result = new URL(value, baseHref);
      return /^https?:$/.test(result.protocol) ? result : null;
    } catch { return null; }
  }

  const siteHosts = (Array.isArray(allowedHosts) && allowedHosts.length
    ? allowedHosts.map(h => String(h).toLowerCase())
    : ["getav.live"]).map(h =>
      h.startsWith("www.") && h.slice(4).includes(".") ? h.slice(4) : h
    );
  const onSite = u => !!u && !u.username && !u.password && (u.origin === loc.origin ||
    (u.protocol === "https:" && siteHosts.some(h => {
      const host = u.hostname.toLowerCase();
      return host === h || host.endsWith("." + h);
    })));
  const local = a => {
    const u = url(a?.getAttribute("href"));
    return onSite(u) ? u : null;
  };
  const root = d.querySelector("main, [role=main]") || d.body;
  if (!root) return JSON.stringify({films: []});

  const listPath = u => u.pathname.replace(/\/$/, "");
  const isVideoPath = u => !!u && /\/videos\/[^/?#]+\/?$/i.test(u.pathname);
  const chrome = detailPage
    ? 'header,footer,[role=banner],[role=contentinfo],[role=menu],[role=dialog],template'
    : 'header,nav,aside,footer,[role=navigation],[role=banner],[role=contentinfo],[role=menu],[role=dialog],template';
  const inChrome = el => {
    if (!el) return true;
    if (el.closest(chrome)) return true;
    if (detailPage) {
      const nav = el.closest('nav,[role=navigation]');
      if (nav && !nav.closest('[data-related-videos]') && !/相似|相关|推荐|related|similar/i.test(nav.getAttribute("aria-label") || "")) {
        return true;
      }
    }
    return false;
  };

  function listURL(target, firstPage = false) {
    if (!onSite(target) || listPath(target) !== listPath(loc)) return null;
    const explicit = new Set(target.searchParams.keys());
    for (const [key, value] of new URLSearchParams(loc.search)) {
      if (!explicit.has(key)) target.searchParams.append(key, value);
    }
    if (firstPage) target.searchParams.delete("page");
    target.hash = "";
    return target;
  }

  let cachedLinks = null;
  const getLinks = () => cachedLinks || (cachedLinks = [...d.querySelectorAll("a[href]")]);

  function listingControls() {
    const current = new URL(loc.href);
    const sortLinks = new Map();
    let selectedSort = null;
    for (const a of root.querySelectorAll('a[href*="sort="]')) {
      if (a.closest(chrome)) continue;
      const target = listURL(local(a), true);
      const label = compact(a.textContent);
      if (!target || !label || label.length > 24) continue;
      const key = target.searchParams.get("sort");
      if (!key) continue;
      sortLinks.set(key, {name: label, url: target.href});
      if (current.searchParams.get("sort") === key || a.getAttribute("aria-current")) {
        selectedSort = label;
      }
    }
    if (!sortLinks.size) {
      const select = root.querySelector('select[name="sort"]');
      for (const option of select?.options || []) {
        if (option.disabled || !option.value) continue;
        const target = new URL(current);
        target.searchParams.set("sort", option.value);
        target.searchParams.delete("page");
        const name = compact(option.textContent);
        sortLinks.set(option.value, {name, url: target.href});
        if (option.selected) selectedSort = name;
      }
    }
    const field = d.querySelector('input[name="page"], input[type="number"][aria-label*="页"], input[type="number"][placeholder*="页"]');
    const pageNumber = value => {
      const digits = compact(String(value ?? "")).replace(/[,，]/g, "");
      const number = Number(digits);
      return /^\d+$/.test(digits) && Number.isSafeInteger(number) && number > 0 ? number : null;
    };
    const currentPage = pageNumber(field?.value) || pageNumber(current.searchParams.get("page")) || 1;
    const lastLink = listURL(local(d.querySelector('[rel~="last"][href]')));
    const lastPage = pageNumber(field?.max) ||
      pageNumber(field?.parentElement?.textContent.match(/[/／]\s*([\d,，]+)/)?.[1]) ||
      pageNumber(lastLink?.searchParams.get("page"));
    const paged = !!field || !!lastPage || getLinks().some(a => {
      const target = local(a);
      return target && listPath(target) === listPath(current) && pageNumber(target.searchParams.get("page")) &&
        (a.relList.contains("next") || a.relList.contains("prev") || /下一[页頁]|上一[页頁]|^\d+$/.test(compact(a.textContent)));
    });
    return {sorts: [...sortLinks.values()], selectedSort, currentPage, lastPage, pageURL: paged ? current.href : null};
  }

  function nextPage() {
    const links = getLinks();
    const candidates = [
      ...d.querySelectorAll('link[rel~="next"], a[rel~="next"]'),
      ...links.filter(a => /下一[页頁]|next page|^next$|次のページ/i.test(a.getAttribute("aria-label") || a.title || compact(a.textContent)))
    ];
    const current = new URL(loc.href);
    current.hash = "";
    const currentNumber = Number(current.searchParams.get("page") || 1);
    const numbered = links.find(a => {
      const u = local(a);
      return /^\d+$/.test(compact(a.textContent)) && u && listPath(u) === listPath(current) &&
        Number(u.searchParams.get("page")) === currentNumber + 1 && Number(compact(a.textContent)) === currentNumber + 1;
    });
    if (numbered) candidates.push(numbered);
    for (const a of candidates) {
      const u = local(a);
      if (!u || a.getAttribute("aria-disabled") === "true" || a.hasAttribute("disabled")) continue;
      u.hash = "";
      if (u.href !== current.href) return listURL(u)?.href || u.href;
    }
    return null;
  }

  function visibleImgAlt(container) {
    for (const img of container.querySelectorAll("img")) {
      if (!imgShown(img)) continue;
      const alt = compact(img.alt);
      if (alt) return alt;
    }
    return "";
  }

  function extractImageUrl(img) {
    if (!img || !imgShown(img)) return null;
    const picture = img.closest("picture")?.querySelector("source");
    const srcsetFirst = value => value ? value.split(",")[0]?.trim().split(/\s+/)[0] : null;
    for (const value of [
      img.dataset?.src,
      img.dataset?.original,
      img.dataset?.lazySrc,
      srcsetFirst(img.dataset?.srcset),
      srcsetFirst(picture?.getAttribute("data-srcset")),
      img.currentSrc,
      img.getAttribute("src"),
      srcsetFirst(img.getAttribute("srcset")),
      srcsetFirst(picture?.getAttribute("srcset"))
    ]) {
      if (!value || /^data:image\/svg\+xml/i.test(value) || /placeholder\.(?:avif|png|jpg|webp)/i.test(value)) continue;
      const u = url(value);
      if (u && !u.username && !u.password && (u.protocol === "https:" || u.origin === loc.origin)) {
        return u.href;
      }
    }
    return null;
  }

  function actorPortrait(card) {
    if (!shown(card)) return null;
    for (const img of card.querySelectorAll("img")) {
      const href = extractImageUrl(img);
      if (href) return href;
    }
    const bgNodes = [card, ...card.querySelectorAll("[style],[data-bg],[data-background-image],[data-background]")];
    for (const el of bgNodes) {
      if (!shown(el)) continue;
      const inline = el.style?.backgroundImage || "";
      for (const value of [el.dataset?.bg, el.dataset?.backgroundImage, el.dataset?.background, inline]) {
        if (!value || value === "none") continue;
        const wrapped = value.match(/url\(\s*(?:"([^"]+)"|'([^']+)'|([^)]*?))\s*\)/i);
        const candidate = wrapped ? wrapped[1] || wrapped[2] || wrapped[3] : value === inline ? null : value;
        const u = url(candidate);
        if (u && !u.username && !u.password) return u.href;
      }
    }
    return null;
  }

  if (mode === "actors" || mode === "tags") {
    const path = mode === "actors"
      ? /\/(?:stars|actresses|actors|performers)\/(?!rankings?\/?$)[^/]+\/?$/i
      : /\/(?:genres|tags|categories|studios|makers|series|codes|directors|publishers)\/[^/]+\/?$/i;
    const entries = new Map();
    for (const a of root.querySelectorAll("a[href]")) {
      if (a.closest(chrome) || !shown(a)) continue;
      const u = local(a);
      if (!u || !path.test(u.pathname)) continue;
      const heading = a.querySelector("h1,h2,h3,h4,h5,h6");
      const headingName = heading && shown(heading) ? compact(visibleInnerText(heading)) : "";
      const textName = compact(visibleInnerText(a))
        .replace(/\s*\d[\d,.]*\s*(?:[条條部个個]\s*)?(?:影片|作品|视频|視頻|videos?|movies?).*$/i, "")
        .replace(/\s+\d[\d,.]*\s*$/, "")
        .trim();
      const name = headingName || textName || visibleImgAlt(a) || compact(a.title);
      const isHeading = !!headingName;
      u.hash = "";
      const entry = entries.get(u.href) || {name: "", url: u.href, portrait: null, _hasHeading: false};
      if (name && name.length <= 100) {
        const shouldReplace = !entry.name ||
          (isHeading && !entry._hasHeading) ||
          (isHeading === entry._hasHeading && name.length > entry.name.length);
        if (shouldReplace) {
          entry.name = name;
          entry._hasHeading = isHeading;
        }
      }
      if (mode === "actors" && !entry.portrait) {
        entry.portrait = actorPortrait(a);
        const row = a.closest("li,article,figure") || a.parentElement;
        if (!entry.portrait && row && [...row.querySelectorAll("a[href]")].every(link => {
          const other = local(link);
          return !other || !path.test(other.pathname) || other.pathname === u.pathname;
        })) {
          entry.portrait = actorPortrait(row);
        }
      }
      entries.set(u.href, entry);
    }
    const directory = [...entries.values()]
      .filter(e => e.name)
      .map(({name, url: u, portrait}) => ({name, url: u, portrait}));
    const empty = !directory.length && hasVisibleEmptyText(root, /^(?:(?:[暂暫])?[无無](?:[数數][据據]|[资資]料|内容|內容)|(?:[没沒]有|未找到|找不到).{0,10}(?:[结結]果|[数數][据據]|[资資]料)|no (?:results?|data|items?)(?: found)?|0\s+(?:results?|items?))[。.!！]?$/i);
    return JSON.stringify({films: [], directory, empty, next: nextPage(), controls: listingControls()});
  }

  // Build section headings AFTER computing card containers so video card <h3> titles are never treated as section headers.
  const allHeadings = [...root.querySelectorAll("h2,h3,h4,[role=heading]")].filter(h => !h.closest(chrome));
  const moreLabel = /^(?:加[载載]更多|[载載]入更多|显示更多|顯示更多|load more|show more|もっと見る)$/i;
  let moreControl = null;
  let homeBusy = false;
  if (mode === "home" || mode === "advanceRecommendations") {
    const moreButtons = [...root.querySelectorAll('button,a,[role=button]')].filter(el =>
      !el.closest(chrome) && visible(el) &&
      (moreLabel.test(compact(el.textContent)) || moreLabel.test(compact(el.getAttribute("aria-label"))))
    );
    moreControl = moreButtons.find(el => !el.disabled && el.getAttribute("aria-disabled") !== "true") || moreButtons[0] || null;
    homeBusy = !!moreControl?.matches(':disabled,[aria-disabled=true],[aria-busy=true]') ||
      [...root.querySelectorAll('[aria-busy=true],[role=progressbar],.animate-spin')].some(el => !el.closest(chrome) && visible(el));
    if (mode === "advanceRecommendations") {
      if (isInert || !moreControl || homeBusy) return "waiting";
      moreControl.scrollIntoView({block: "center"});
      moreControl.click();
      return "clicked";
    }
  }

  const pathKey = u => u.pathname.replace(/\/$/, "");
  const badge = /^(?:AI\s*精校字幕|精校字幕|(?:(?:简体|簡體|繁体|繁體)?中文|中英|英文|英语|英語|日文|韩文|韓文)字幕|中字|字幕|中文配音|english subs?|english subtitles?|[无無][码碼](?:影片|流出|破解)?|破[坏壞]版?|破解(?:流出)?|流出|[无無]修正|有[码碼](?:影片)?|[独獨]家|高清|4K|HD|FHD|VR|UC)$/i;
  const clock = /^\d{1,3}:\d{2}(?::\d{2})?$/;
  const visibleText = el => shown(el) ? compact(visibleInnerText(el)) : "";
  const labelText = text => compact(text).replace(/^(?:【(.+)】|\[(.+)\])$/, (_, a, b) => a || b);
  const isMetadata = text => badge.test(labelText(text)) || clock.test(text);

  function stripBadgePrefix(value, onBadge) {
    let prefix;
    while ((prefix = value.match(/^(【[^】]+】|\[[^\]]+\])\s*/)) && badge.test(labelText(prefix[1]))) {
      onBadge?.(labelText(prefix[1]));
      value = value.slice(prefix[0].length);
    }
    return value;
  }
  function captionText(el) {
    if (!shown(el)) return "";
    return compact(visibleInnerText(el).split(/\n/).filter(line => !isMetadata(compact(line))).join(" "));
  }
  function filmTitle(candidates) {
    let truncated = "";
    for (const candidate of candidates) {
      const value = stripBadgePrefix(compact(candidate).replace(/\s*\|\s*GetAV\s*$/i, ""));
      if (!value || badge.test(value) || clock.test(value) || /^(?:影片|封面|播放|poster|thumbnail|play)$/i.test(value)) continue;
      if (value.split(/[\s｜|、,，/]+/).every(isMetadata)) continue;
      if (/(?:…+|\.{3})$/.test(value)) {
        if (!truncated) truncated = value;
        continue;
      }
      return value;
    }
    return truncated || null;
  }

  function previewURL(card) {
    const video = card.querySelector("video");
    const source = video?.querySelector("source");
    const candidates = [video?.currentSrc, video?.getAttribute("src"), video?.dataset?.src,
      source?.getAttribute("src"), source?.dataset?.src];
    const previewNodes = [card, ...card.querySelectorAll(
      'video,source,[data-preview],[data-preview-url],[data-preview-src],[data-video-url],[data-video-src],[data-src]'
    )];
    for (const el of previewNodes) {
      for (const attr of el.attributes || []) {
        if (/^data-(?:preview(?:-url|-src)?|video-(?:url|src))$/i.test(attr.name)) {
          candidates.push(attr.value);
        } else if (/preview|\.mp4|\.webm|\.m3u8/i.test(attr.value)) {
          candidates.push(...Array.from(attr.value.matchAll(/["']([^"']+\.(?:mp4|webm|m3u8)(?:\?[^"']*)?)["']/gi), m => m[1]));
        }
      }
    }
    for (const value of candidates) {
      const candidate = url(value);
      if (candidate && !/^(?:true|false)$/i.test(value) && (candidate.protocol === "https:" || candidate.origin === loc.origin)) {
        return candidate.href;
      }
    }
    return null;
  }

  // Collect all video links inside main (GetAV uses /zh/videos/{slug} for every film card)
  // On detailPage, also inspect <details data-related-videos> ("相似推荐") even when collapsed in SSR.
  const relatedDetails = detailPage ? d.querySelector('[data-related-videos]') : null;
  if (relatedDetails && !isInert && !relatedDetails.open) {
    try { relatedDetails.open = true; } catch {}
  }
  const ownerKey = new Map();
  const MULTI = Symbol("multi");
  const candidateAnchors = [];
  for (const a of root.querySelectorAll("a[href]")) {
    if (inChrome(a)) continue;
    const inRelatedBlock = !!a.closest('[data-related-videos]');
    if (!inRelatedBlock && !shown(a)) continue;
    const target = local(a);
    if (!target || !isVideoPath(target)) continue;
    target.hash = "";
    const key = pathKey(target);
    if (detailPage && key === pathKey(loc)) continue;
    candidateAnchors.push({a, target, key, inRelatedBlock});
    for (let node = a.parentElement; node && node !== d.documentElement; node = node.parentElement) {
      const existing = ownerKey.get(node);
      if (existing === MULTI) break;
      if (existing === undefined) ownerKey.set(node, key);
      else if (existing !== key) ownerKey.set(node, MULTI);
      else break;
    }
  }

  function cardForAnchor(a, key) {
    let card = a;
    while (card.parentElement && !card.matches("article,li,figure,[data-video-id]")) {
      const parent = card.parentElement;
      if (parent === root || parent.matches("body,main,section,nav,aside,header,footer,ul,ol,[role=list]")) break;
      const owner = ownerKey.get(parent);
      if (owner && owner !== key) break;
      card = parent;
    }
    return card;
  }

  const items = new Map();
  const byKey = new Map();
  for (const {a, target, key, inRelatedBlock} of candidateAnchors) {
    if (!byKey.has(key)) byKey.set(key, {target, anchors: [], inRelatedBlock: false});
    const entry = byKey.get(key);
    entry.anchors.push(a);
    if (inRelatedBlock) entry.inRelatedBlock = true;
  }

  const cardContainers = new Set();
  for (const [key, groupInfo] of byKey) {
    const primaryAnchor = groupInfo.anchors.find(a => a.querySelector("img")) || groupInfo.anchors[0];
    const container = cardForAnchor(primaryAnchor, key);
    groupInfo.primaryAnchor = primaryAnchor;
    groupInfo.container = container;
    cardContainers.add(container);
  }
  const headings = allHeadings.filter(h => {
    if (h.querySelector('a[href*="/videos/"]') || h.closest('a[href*="/videos/"]')) return false;
    for (const card of cardContainers) {
      if (card.contains(h)) return false;
    }
    return true;
  });

  const cdnOrigin = (() => {
    for (const img of d.querySelectorAll("img[src]")) {
      const s = img.getAttribute("src") || "";
      if (/\/images\/(?:cover|avatars)\//i.test(s)) {
        const u = url(s);
        if (u) return u.origin;
      }
    }
    return "https://static.worldstatic.com";
  })();

  function resolveCdnPath(value) {
    if (!value || typeof value !== "string") return null;
    if (/placeholder\.(?:avif|png|jpg|webp)/i.test(value)) return null;
    if (/^https?:\/\//i.test(value)) return value;
    if (value.startsWith("/")) return cdnOrigin + value;
    return null;
  }

  function extractMovieFromFiber(el) {
    if (isInert || !el) return null;
    try {
      const fk = Object.keys(el).find(k => k.indexOf("__reactFiber") === 0);
      if (!fk) return null;
      let p = el[fk];
      for (let i = 0; i < 12 && p; i++, p = p.return) {
        const m = p.memoizedProps?.movie;
        if (m && typeof m === "object" && (m.localImg || m.img || m.previewVideoUrl || m.title)) {
          return m;
        }
      }
    } catch {}
    return null;
  }

  const scriptMovieMetaByCode = new Map();
  try {
    const scriptText = [...d.querySelectorAll("script")].map(s => s.textContent || "").join("\n");
    const coverMatches = scriptText.match(/(?:https?:\/\/[^"'\\\s]+)?\/images\/cover\/(?:thumb\/)?([A-Za-z0-9_-]+?)_[a-f0-9]+(?:_thumb)?\.(?:jpg|jpeg|webp|avif)(?:\?[^"'\\\s]*)?/gi) || [];
    for (const raw of coverMatches) {
      const m = raw.match(/\/images\/cover\/(?:thumb\/)?([A-Za-z0-9-]+)_[a-f0-9]+/i);
      if (!m) continue;
      const codeKey = m[1].toLowerCase();
      const resolved = resolveCdnPath(raw);
      if (resolved && (!scriptMovieMetaByCode.has(codeKey) || /\.jpg(?:\?|$)/i.test(resolved))) {
        scriptMovieMetaByCode.set(codeKey, resolved);
      }
    }
  } catch {}

  for (const [key, groupInfo] of byKey) {
    const {target, anchors, primaryAnchor, container, inRelatedBlock} = groupInfo;
    if (!inRelatedBlock && !shown(container)) continue;

    const img = container.querySelector("img") || primaryAnchor.querySelector("img");
    const slug = target.pathname.split("/").filter(Boolean).pop() || "";
    if (!slug || /^(?:undefined|null)$/i.test(slug)) continue;
    const code = slug.toUpperCase();
    const fiberMovie = extractMovieFromFiber(primaryAnchor);
    const coverHref = extractImageUrl(img) ||
      resolveCdnPath(fiberMovie?.localImg) ||
      resolveCdnPath(fiberMovie?.img) ||
      scriptMovieMetaByCode.get(slug.toLowerCase()) ||
      null;

    const badges = new Set();
    const addBadge = label => badges.add(label);
    let duration = null;
    for (const node of container.querySelectorAll("span,div,time,.badge,[data-badge],[data-duration]")) {
      if (node.childElementCount > 1) continue;
      const label = labelText(visibleText(node));
      if (!label || label.length > 24) continue;
      if (clock.test(label)) duration ??= label;
      if (badge.test(label)) addBadge(label);
    }
    if (!duration && typeof fiberMovie?.durationFormatted === "string") {
      const cleanDur = fiberMovie.durationFormatted.replace(/\.\d+$/, "").replace(/^0(?=\d:)/, "");
      if (clock.test(cleanDur)) duration = cleanDur;
    }

    const ownTitles = [...container.querySelectorAll("h2,h3,h4,figcaption")].map(captionText);
    const imgAlt = img ? compact(img.alt) : "";
    const textAnchors = anchors.filter(a => !a.querySelector("img"));
    const anchorTexts = textAnchors.flatMap(a => {
      const text = captionText(a);
      stripBadgePrefix(text, addBadge);
      const t = compact(a.title);
      return t && t.length > text.length ? [t, text] : [text, t];
    });
    const allAnchorTitles = anchors.map(a => compact(a.title || a.getAttribute("aria-label") || ""));
    const fiberTitle = typeof fiberMovie?.title === "string" ? fiberMovie.title : "";
    const title = filmTitle([fiberTitle, ...ownTitles, imgAlt, ...anchorTexts, ...allAnchorTitles]
      .filter(v => compact(v).toUpperCase() !== code)) || code;

    const preview = previewURL(container) || resolveCdnPath(fiberMovie?.previewVideoUrl) || null;
    const heading = headings
      .filter(h => !container.contains(h) && (h.compareDocumentPosition(primaryAnchor) & Node.DOCUMENT_POSITION_FOLLOWING))
      .pop();
    const sectionGroup = compact(heading?.textContent).replace(/(?:查看更多|更多|查看全部|view all)\s*$/i, "").trim();

    items.set(target.href, {
      url: target.href,
      title,
      badges: [...badges],
      cover: coverHref,
      preview,
      duration,
      group: detailPage ? "相关推荐" : (sectionGroup || "大家正在看")
    });
  }

  if (detailPage) {
    const filmHeading = [...root.querySelectorAll("h1")].find(h => !h.closest(chrome) && visible(h));
    const actors = new Map();
    const tags = new Map();
    const seenTagNames = new Set();
    const actorPath = /\/(?:stars|actresses|actors|performers)\/(?!rankings?\/?$)[^/]+\/?$/i;
    const tagPath = /\/(?:genres|tags|categories|studios|makers|series|codes|directors|publishers)\/[^/]+\/?$/i;

    for (const a of root.querySelectorAll("a[href]")) {
      if (inChrome(a) || !shown(a)) continue;
      const u = local(a);
      if (!u || (u.pathname === loc.pathname && u.search === loc.search)) continue;
      if (isVideoPath(u)) continue;
      const isActor = actorPath.test(u.pathname);
      const isTag = tagPath.test(u.pathname);
      if (!isActor && !isTag) continue;
      const name = compact(visibleInnerText(a)) || visibleImgAlt(a) || compact(a.title);
      if (!name || name.length > 80 || /^(?:更多|全部|查看|all|more)/i.test(name)) continue;
      u.hash = "";
      if (isActor) {
        actors.set(u.href, {name, url: u.href});
      } else {
        const normName = name.toLowerCase();
        if (!tags.has(u.href) && !seenTagNames.has(normName)) {
          seenTagNames.add(normName);
          tags.set(u.href, {name, url: u.href});
        }
      }
    }

    const title = filmTitle([
      visibleText(filmHeading),
      d.querySelector('meta[property="og:title"]')?.content,
      d.title
    ]);
    const detailCoverImg = [...d.querySelectorAll("img[src]")].find(i => /\/images\/cover\//i.test(i.getAttribute("src") || ""));
    const detailSlug = (loc.pathname.split("/").filter(Boolean).pop() || "").toLowerCase();
    const ogRaw = d.querySelector('meta[property="og:image"]')?.content || "";
    const ogImage = extractImageUrl(detailCoverImg) ||
      scriptMovieMetaByCode.get(detailSlug) ||
      (!/opengraph-image/i.test(ogRaw) ? url(ogRaw)?.href : null) ||
      null;
    const ssrMedia = (() => {
      try {
        const docBase = (() => {
          const b = d.querySelector("base[href]")?.getAttribute("href");
          if (b) {
            try { return new URL(b, loc.href).href; } catch {}
          }
          return loc.href;
        })();
        const mediaURL = (value, customBase) => {
          if (!value) return "";
          try {
            const u = new URL(value, customBase || loc.href);
            if (!/^https?:$/.test(u.protocol) || u.username || u.password ||
                /(?:^|[/.\-_])(preview|trailer|thumbnail|ads?|preroll|vast|banner|promo)(?:[/.\-_]|$)/i.test(u.pathname) ||
                /(?:doubleclick|googlesyndication|exoclick|juicyads|trafficjunky|camsk5|stripchat|chaturbate)/i.test(u.hostname)) {
              return "";
            }
            return u.href;
          } catch { return ""; }
        };
        const sourceFamily = rawType => {
          const t = String(rawType || "").trim().toLowerCase();
          if (/cn|sub|中字|字幕/.test(t)) return "cn";
          if (/^(?:uc|u(?:$|[_-])|cracked)/.test(t) || /uc|cracked|無碼|无码/.test(t)) return "uc";
          return "raw";
        };
        const resolutionFromType = rawType => {
          const t = String(rawType || "").trim().toLowerCase();
          if (t.includes("4k") || t.includes("2160")) return {width: 3840, height: 2160, bandwidth: 4500000, label: "4K (2160p)"};
          if (t.includes("1440") || t.includes("2k")) return {width: 2560, height: 1440, bandwidth: 2600000, label: "1440p"};
          if (t.includes("1080") || t.includes("fhd")) return {width: 1920, height: 1080, bandwidth: 1400000, label: "1080p"};
          if (t.includes("720") || /(?:^|[_-])hd(?:$|[_-])/.test(t)) return {width: 1280, height: 720, bandwidth: 850000, label: "720p"};
          if (t.includes("480") || /(?:^|[_-])sd(?:$|[_-])/.test(t)) return {width: 854, height: 480, bandwidth: 450000, label: "480p"};
          if (t.includes("360")) return {width: 640, height: 360, bandwidth: 300000, label: "360p"};
          if (t.includes("240")) return {width: 426, height: 240, bandwidth: 180000, label: "240p"};
          return {width: 0, height: 0, bandwidth: 0, label: "默认"};
        };
        const extractJsonArrayAt = (text, openIdx, rscEscaped) => {
          let depth = 0, inString = false, escaped = false;
          for (let i = openIdx; i < text.length; i++) {
            const ch = text[i];
            if (rscEscaped) {
              if (inString) {
                if (text.startsWith('\\\\\\"', i)) { i += 2; continue; }
                if (text.startsWith("\\\\", i)) { i += 1; continue; }
                if (text.startsWith('\\"', i)) { inString = false; i += 1; continue; }
                if (ch === '"') return null;
                continue;
              }
              if (text.startsWith('\\"', i)) { inString = true; i += 1; continue; }
              if (ch === '"') return null;
              if (ch === "[") depth++;
              else if (ch === "]") { depth--; if (depth === 0) return text.slice(openIdx, i + 1); }
              continue;
            }
            if (inString) {
              if (escaped) escaped = false;
              else if (ch === "\\") escaped = true;
              else if (ch === '"') inString = false;
              continue;
            }
            if (ch === '"') inString = true;
            else if (ch === "[") depth++;
            else if (ch === "]") { depth--; if (depth === 0) return text.slice(openIdx, i + 1); }
          }
          return null;
        };
        const scripts = [...d.querySelectorAll("script")];
        const findArrayStartAfterKey = (content, afterKeyIdx) => {
          let i = afterKeyIdx;
          while (i < content.length && /\s/.test(content[i])) i++;
          if (content[i] !== ":") return -1;
          i++;
          while (i < content.length && /\s/.test(content[i])) i++;
          return content[i] === "[" ? i : -1;
        };
        const parseScriptJsonArray = key => {
          const escKey = `\\"${key}\\"`;
          const rawKey = `"${key}"`;
          for (const s of scripts) {
            const content = s.textContent || "";
            if (!content.includes(key)) continue;
            let searchFrom = 0;
            while (searchFrom < content.length) {
              const escIdx = content.indexOf(escKey, searchFrom);
              if (escIdx < 0) break;
              const afterKey = escIdx + escKey.length;
              const start = findArrayStartAfterKey(content, afterKey);
              if (start >= 0) {
                const slice = extractJsonArrayAt(content, start, true);
                if (slice) {
                  try {
                    const parsed = JSON.parse(JSON.parse('"' + slice + '"'));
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
        };
        const rawSources = parseScriptJsonArray("videoSources");
        if (!rawSources.length) return null;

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
        const sourceLines = [];
        for (const [fam, list] of families.entries()) {
          const byKey = new Map();
          for (const entry of list) {
            const info = resolutionFromType(entry.type);
            const key = info.height > 0 ? `h:${info.height}` : `u:${entry.url}`;
            const prev = byKey.get(key);
            if (!prev || entry.priority > prev._priority || info.bandwidth > prev.bandwidth) {
              byKey.set(key, {
                url: entry.url,
                label: info.label,
                width: info.width,
                height: info.height,
                bandwidth: info.bandwidth,
                _priority: entry.priority
              });
            }
          }
          const variants = [...byKey.values()]
            .sort((a, b) => (b.height - a.height) || (b.bandwidth - a.bandwidth))
            .map(({url: u, label: lbl, width, height, bandwidth}) => ({url: u, label: lbl, width, height, bandwidth}));
          if (!variants.length) continue;
          const has4K = variants.some(v => v.height >= 2160);
          let id = "original", label = "原版";
          if (fam === "uc") { id = "cracked"; label = "无码"; }
          else if (fam === "cn") { id = "subtitle"; label = "中字"; }
          else if (has4K) { id = "4k"; label = "4K 原版"; }
          sourceLines.push({id, label, url: variants[0].url, variants});
        }
        sourceLines.sort((a, b) => (orderPriority[a.id] ?? 99) - (orderPriority[b.id] ?? 99));
        if (!sourceLines.length) return null;

        const subPriority = track => {
          const u = (track.url || "").toLowerCase();
          const lang = (track.lang || "").toLowerCase();
          const label = (track.label || "").toLowerCase();
          if (/\/refined\/zh\.vtt(?:\?|$)/.test(u) || label.includes("精校中字")) return 100;
          if (/\/refined\/zh[-_]?tw\.vtt(?:\?|$)/.test(u) || label.includes("精校繁中")) return 90;
          if (/\/refined\/[^/]+\.vtt(?:\?|$)/.test(u) || label.includes("精校")) return 80;
          if (/\/zh\.vtt(?:\?|$)/.test(u) || lang === "zh" || lang === "zh-cn" || lang === "zh-hans") return 60;
          if (/\/zh[-_]?tw\.vtt(?:\?|$)/.test(u) || lang === "zh-hant" || lang === "zh-tw") return 50;
          return 10;
        };
        const subByUrl = new Map();
        const normalizeSubUrl = (raw, rootRelative = true) => {
          if (!raw || typeof raw !== "string") return "";
          const cleaned = raw.trim().replace(/\\\//g, "/").replace(/\\u0026/gi, "&").replace(/\\u002f/gi, "/");
          if (!cleaned) return "";
          if (!rootRelative || /^https?:\/\//i.test(cleaned) || cleaned.startsWith("/")) return cleaned;
          return "/" + cleaned;
        };
        const addSub = (rawUrl, label, lang, rootRelative = true, resolveBase = null, allowProxy = false) => {
          const u = mediaURL(normalizeSubUrl(rawUrl, rootRelative), resolveBase);
          if (!u || subByUrl.has(u)) return;
          const isVtt = /\.vtt(?:\?|$)/i.test(u);
          const isSameSiteProxy = allowProxy && (() => {
            try {
              const parsed = new URL(u);
              return onSite(parsed) && /^\/api\/subtitle-proxy(?:\/|$)/i.test(parsed.pathname);
            } catch {
              return false;
            }
          })();
          if (!isVtt && !isSameSiteProxy) return;
          const lower = u.toLowerCase();
          const detectedLang = lang || (/\/zh[-_]?tw\.vtt/.test(lower) ? "zh-Hant" : /\/zh\.vtt/.test(lower) ? "zh" : "und");
          const detectedLabel = /\/refined\/zh\.vtt/.test(lower)
            ? "AI 精校中字"
            : /\/refined\/zh[-_]?tw\.vtt/.test(lower)
              ? "AI 精校繁中"
              : (label || (detectedLang.startsWith("zh") ? "中文字幕" : "字幕"));
          subByUrl.set(u, {url: u, label: detectedLabel, lang: detectedLang});
        };
        const rawSubEntries = parseScriptJsonArray("subtitles");
        for (const s of rawSubEntries) {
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
            addSub(candidate, lbl, lang, true, null, true);
          }
        }
        for (const t of d.querySelectorAll("track[src]")) {
          addSub(t.getAttribute("src"), t.getAttribute("label") || "", t.getAttribute("srclang") || "", false, docBase, true);
        }
        const allScriptText = scripts
          .map(s => s.textContent || "")
          .join("\n")
          .replace(/\\\//g, "/")
          .replace(/\\u0026/gi, "&")
          .replace(/\\u002f/gi, "/");
        const vttMatches = allScriptText.match(/https?:\/\/[^"'\\\s]+\.vtt(?:\?[^"'\\\s]*)?/gi) || [];
        for (const raw of vttMatches) addSub(raw, "", "", true, null, false);
        const relVttRe = /["'](\/[^"'\\\s]+\.vtt(?:\?[^"'\\\s]*)?)["']/gi;
        let relMatch;
        while ((relMatch = relVttRe.exec(allScriptText)) !== null) {
          addSub(relMatch[1], "", "", true, null, false);
        }
        const proxyRe = /["'](\/api\/subtitle-proxy[^"'\\\s]*)["']/gi;
        let proxyMatch;
        while ((proxyMatch = proxyRe.exec(allScriptText)) !== null) {
          addSub(proxyMatch[1], "", "", true, null, true);
        }
        const subtitles = [...subByUrl.values()].sort((a, b) => subPriority(b) - subPriority(a)).slice(0, 8);
        const subDiag = subtitles.length ? "" : (() => {
          const first = rawSubEntries[0];
          const rawPath = first && typeof first === "object"
            ? String(first.filePath || first.path || first.url || first.src || "")
            : "";
          const pathKind = !rawPath ? "none" : rawPath.split("?")[0].slice(0, 48);
          return `arr=${rawSubEntries.length} path=${pathKind}`;
        })();

        const primary = sourceLines[0];
        const origins = new Set([new URL(primary.url).origin]);
        const playlists = new Set();
        for (const line of sourceLines) {
          playlists.add(line.url);
          origins.add(new URL(line.url).origin);
          for (const v of line.variants) {
            playlists.add(v.url);
            origins.add(new URL(v.url).origin);
          }
        }
        return {
          url: primary.url,
          page: loc.href,
          userAgent: navigator.userAgent,
          policy: d.querySelector('meta[name="referrer"]')?.content || "strict-origin-when-cross-origin",
          cors: true,
          origins: [...origins],
          playlists: [...playlists],
          subtitles,
          subDiag,
          variants: primary.variants,
          sourceLines
        };
      } catch {
        return null;
      }
    })();
    const isOfflineErrorDoc = (() => {
      if (loc.protocol === "chrome-error:" || loc.protocol === "about:") return true;
      if (d.querySelector("#main-frame-error, .interstitial-wrapper, #error-code")) return true;
      if (hasSiteContent || ssrMedia || actors.size || tags.size || items.size) return false;
      const errPattern = /^(?:you are offline|offline|no internet|webpage not available|web page not available|the internet connection appears to be offline|err_[a-z0-9_]+|您已离线|未连接到互联网|无法访问此网站|网络连接已断开|网页无法打开|无法打开网页)/i;
      const headingText = compact(visibleText(filmHeading));
      const docTitle = compact(d.title);
      return errPattern.test(headingText) || errPattern.test(docTitle);
    })();
    const hasDetailPageChrome = !!d.querySelector('meta[property="og:title"], meta[property="og:image"], header nav, [data-video-id]');
    const recognized = !isOfflineErrorDoc && !!(
      actors.size || tags.size || items.size || ssrMedia ||
      (filmHeading && (hasSiteContent || hasDetailPageChrome)) ||
      root.querySelector("video, iframe, media-player, [data-media-player], .vds-video-layout, #player, [data-player], .plyr")
    );
    if (!isInert && recognized && ![...items.values()].some(f => !!f.cover)) {
      const target = relatedDetails || root.lastElementChild;
      try { target?.scrollIntoView({block: "start"}); } catch {}
    }
    return JSON.stringify({
      films: [...items.values()],
      detail: (recognized || !!ssrMedia) ? {
        title,
        cover: ogImage,
        actors: [...actors.values()],
        tags: [...tags.values()],
        hasRelatedSection: items.size > 0 || !!relatedDetails || headings.some(h => /相似|相关|推荐|猜你喜欢|related|similar/i.test(compact(h.textContent))),
        media: ssrMedia
      } : null
    });
  }

  function extractNavigationGroups() {
    const excludedPath = /(?:^|\/)(?:login|register|account|profile|settings|search|library|games|terms|privacy|dmca|report-abuse|about|faq|contact|feedback|cookie-policy|content-policy|feed\.xml)(?:\/|$)/i;
    const localeRoot = /^\/(?:[a-z]{2,3}(?:-[a-z]{2})?)?$/i;
    const navLabel = el => {
      if (!el) return "";
      let out = "";
      for (const node of el.childNodes) {
        if (node.nodeType === Node.TEXT_NODE) {
          out += node.textContent || "";
        } else if (node.nodeType === Node.ELEMENT_NODE &&
                   !node.matches("svg,img,script,style,template,noscript,.sr-only")) {
          out += navLabel(node);
        }
      }
      return compact(out);
    };
    const navLink = a => {
      if (!a) return null;
      const rawHref = (a.getAttribute("href") || "").trim();
      if (!rawHref || rawHref === "#" || /^javascript:/i.test(rawHref)) return null;
      if (/\bsponsored\b/i.test(a.getAttribute("rel") || "")) return null;
      const u = local(a);
      if (!u || isVideoPath(u)) return null;
      const normalized = listPath(u);
      if (localeRoot.test(normalized) || excludedPath.test(normalized)) return null;
      const name = navLabel(a) || compact(a.title);
      if (!name || name.length > 32) return null;
      u.hash = "";
      return {name, url: u.href, key: normalized + u.search};
    };

    const groups = [];
    const seenGroups = new Set();
    const seenLinks = new Set();
    const pushGroup = (name, directURL, children) => {
      if (!name || name.length > 24 || seenGroups.has(name)) return;
      if (!children.length && !directURL) return;
      seenGroups.add(name);
      groups.push({name, url: children.length ? null : directURL, children});
    };

    const containers = new Set([
      ...d.querySelectorAll("aside"),
      ...d.querySelectorAll("header nav"),
      ...d.querySelectorAll("nav"),
      ...d.querySelectorAll('[role="navigation"]')
    ]);
    for (const nav of containers) {
      if (nav.closest("footer, [role=contentinfo]")) continue;
      // Group headings inside sidebar (e.g. 片库 -> 有码/无码/...)
      for (const h of nav.querySelectorAll("h2,h3,h4,[role=heading]")) {
        const title = navLabel(h);
        if (!title || title.length > 20) continue;
        const list = h.nextElementSibling;
        if (!list) continue;
        const children = [];
        for (const a of list.querySelectorAll("a[href]")) {
          const item = navLink(a);
          if (!item || seenLinks.has(item.key)) continue;
          seenLinks.add(item.key);
          children.push({name: item.name, url: item.url});
        }
        if (children.length) pushGroup(title, null, children);
      }
      for (const a of nav.querySelectorAll("a[href]")) {
        const item = navLink(a);
        if (!item || seenLinks.has(item.key)) continue;
        seenLinks.add(item.key);
        pushGroup(item.name, item.url, []);
      }
    }
    return groups;
  }

  const feeds = new Map();
  for (const a of getLinks()) {
    const u = local(a);
    if (!u || isVideoPath(u)) continue;
    const name = compact(a.textContent);
    if (name && name.length <= 24) {
      u.hash = "";
      feeds.set(u.href, {name, url: u.href});
    }
  }

  const emptyMessage = /^(?:(?:未有|[没沒]有|[暂暫]?[无無])(?:[记記纪紀][录錄]|[资資]料)|(?:没有|沒有|未找到|找不到).{0,24}(?:[结結]果|影片|视频|視頻|作品)|[暂暫]?[无無](?:相[关關]|更多|搜索|符合(?:[条條]件)的?)?(?:[结結]果|影片|视频|視頻|作品)|(?:该演员|該演員|此演员|此演員|当前|當前)?(?:暂未|暫未|尚未|还未|還未)(?:收录|收錄)(?:任何)?(?:作品|影片|视频|視頻)|no (?:search )?(?:results|videos|movies|works|records)(?: found)?|0 results)[。.!！]?$/i;
  const empty = !items.size && hasVisibleEmptyText(root, emptyMessage);
  const params = new URLSearchParams(loc.search);
  const isSearch = mode === "listing" && (/\/search(?:\/|$)/i.test(loc.pathname) || params.has("q") || params.has("keyword"));
  const emptyResults = isSearch && !items.size && !homeBusy && empty;

  const home = mode === "home" ? {
    found: items.size > 0 || headings.some(h => visible(h) && /大家正在看|推荐|热门|最新/i.test(compact(h.textContent))),
    more: !!moreControl,
    busy: homeBusy,
    empty: !items.size && empty
  } : undefined;

  const navigationGroups = mode === "home" ? extractNavigationGroups() : undefined;
  const searchAction = `${loc.origin}/${(loc.pathname.split("/").filter(Boolean)[0] || "zh")}/search`;

  return JSON.stringify({
    films: [...items.values()],
    home,
    feeds: [...feeds.values()],
    navigationGroups,
    empty,
    emptyResults,
    next: nextPage(),
    controls: mode === "listing" ? listingControls() : undefined,
    searchAction,
    searchField: "q"
  });
})
