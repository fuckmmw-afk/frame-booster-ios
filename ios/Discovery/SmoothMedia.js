// One scan for Safari's action, repeated scans for Smooth's isolated WebKit world.
function smoothScan(doc, perf, emit) {
    const host = doc.location.hostname;
    const ok = /(^|\.)(ok\.ru|odnoklassniki\.ru)$/i.test(host);
    const parse = value => {
        if (typeof value !== "string") return value;
        if (value.length > 4000000) return null;
        try { return JSON.parse(value); } catch { return null; }
    };
    function report(raw, label = "", explicit = false) {
        if (!raw || typeof raw !== "string" || raw.length > 8192) return;
        try {
            const url = new URL(raw, doc.baseURI);
            if (url.protocol !== "https:" || url.username || url.password) return;
            const path = url.pathname;
            if (/\.(ts|m4s|aac|mpd|m4a|jpg|webp|png)$/i.test(path)) return;
            const manifest = /\.m3u8(?:\/|$)/i.test(path) ||
                ["format","type","ext"].some(k => /^(m3u8|application\/vnd\.apple\.mpegurl)$/i.test(url.searchParams.get(k)));
            if (!explicit && !manifest && !/\.(mp4|mov|webm|mkv|m4v)$/i.test(path)) return;
            emit(url.href, (label || (manifest ? "HLS" : "")).slice(0, 60));
        } catch {}
    }
    if (ok) {
        const id = doc.location.pathname.match(/\/video(?:embed)?\/(\d+)/)?.[1];
        for (const element of doc.querySelectorAll("[data-options]")) {
            const options = element.getAttribute("data-options");
            if (!options?.includes("flashvars")) continue;
            const meta = parse(parse(options)?.flashvars?.metadata);
            if (!meta || meta.drm || meta.isDrm || meta.provider === "USER_YOUTUBE") continue;
            if (id && meta.movie?.id && String(meta.movie.id) !== id) continue;
            if (Array.isArray(meta.videos)) {
                for (const v of meta.videos) {
                    if (v && !v.drm && !/\/embed\//.test(v.url)) report(v.url, "OK · " + String(v.name || "MP4"), true);
                }
            }
            report(meta.hlsManifestUrl, "OK · HLS", true);
            report(meta.ondemandHls, "OK · HLS", true);
        }
    }
    for (const video of doc.querySelectorAll("video,video source")) {
        if (video.mediaKeys || video.closest("video")?.mediaKeys) continue;
        report(video.currentSrc, "", true);
        report(video.src, "", true);
    }
    for (const e of doc.querySelectorAll('meta[property^="og:video"]')) report(e.content);
    for (const e of perf.getEntriesByType("resource")) {
        report(e.name, "", e.initiatorType === "video" || /^video\/(mp4|webm|quicktime)$/i.test(e.contentType));
    }
}

var ExtensionPreprocessingJS = {
    run: function(args) {
        const items = [], seen = new Set();
        function visit(win, depth) {
            if (depth > 4) return;
            try {
                smoothScan(win.document, win.performance, (url, label) => {
                    if (seen.has(url) || items.length >= 50) return;
                    seen.add(url);
                    items.push({url, label});
                });
                for (const frame of win.document.querySelectorAll("iframe")) {
                    if (frame.src && items.length < 50 && !seen.has(frame.src)) {
                        const src = new URL(frame.src, win.document.baseURI);
                        if (src.protocol === "https:" && src.origin !== win.location.origin &&
                            /videoembed|player|embed|video\//i.test(src.pathname + src.hostname)) {
                            seen.add(frame.src);
                            items.push({url: src.href, label: "Страница плеера"});
                        }
                    }
                    visit(frame.contentWindow, depth + 1);
                }
            } catch {} // Only same-origin frames are accessible from the Safari action.
        }
        visit(window, 0);
        args.completionFunction({items});
    }
};
