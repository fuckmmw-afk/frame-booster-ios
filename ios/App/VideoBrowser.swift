import SwiftUI
import WebKit
import SmoothCore

struct VideoBrowser: View {
    let url: URL
    let choose: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var scanning = true
    @State private var restartURL: URL?
    @State private var clearData = false
    @State private var placeholder = false
    @State private var found: [URL] = []
    @State private var showing = false
    @State private var host = ""
    @State private var failure: String?
    @State private var controls = BrowserControls()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let failure { Text(failure).font(.footnote).padding(8) }
                if !scanning {
                    Text("Поиск выключен. Пройдите проверку, затем включите поиск. Страница перезагрузится.")
                        .font(.footnote).padding(8)
                }
                BrowserPage(url: restartURL ?? url, controls: controls, scanning: scanning,
                            placeholder: $placeholder, found: $found, host: $host, failure: $failure)
                    .id(scanning)
                HStack(spacing: 24) {
                    Button("Назад", systemImage: "chevron.left") { controls.web?.goBack() }.labelStyle(.iconOnly)
                    Button("Обновить", systemImage: "arrow.clockwise") { controls.web?.reload() }.labelStyle(.iconOnly)
                    Menu {
                        Button(scanning ? "Открыть без поиска видео" : "Включить поиск", action: toggleSearch)
                        Button("Открыть в системном браузере", systemImage: "safari") { openURL(currentURL) }
                        Button("Очистить данные сайтов", role: .destructive) { clearData = true }
                    } label: { Image(systemName: "ellipsis.circle") }
                    .accessibilityLabel("Настройки браузера")
                    Spacer()
                    if scanning {
                        Button("Видео (\(found.count))") { showing = true }.buttonStyle(.borderedProminent).tint(.blue)
                    } else {
                        Button("Включить поиск", action: toggleSearch)
                    }
                }.padding()
            }
            .navigationTitle(host.isEmpty ? (url.host ?? "") : host)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
            .alert("Очистить данные всех сайтов Smooth?", isPresented: $clearData) {
                Button("Отмена", role: .cancel) {}
                Button("Очистить", role: .destructive) {
                    controls.web?.stopLoading()
                    Task { @MainActor in
                        await WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
                        dismiss()
                    }
                }
            } message: { Text("Браузер закроется. Сайты могут снова запросить вход или проверку.") }
            .sheet(isPresented: $showing) {
                NavigationStack {
                    List {
                        Section {
                            if placeholder {
                                Label("Скрыта заглушка плеера stub.mp4 без видео.", systemImage: "info.circle")
                            }
                            Text("Запустите фильм и дождитесь конца рекламы. Проверьте адрес перед загрузкой. Плееры с защитой или авторизацией могут не работать.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(found, id: \.self) { link in
                            Button {
                                showing = false
                                choose(link)
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(link.host ?? "").font(.headline)
                                    Text(link.path).lineLimit(3).truncationMode(.middle).font(.caption)
                                }
                            }
                        }
                    }
                    .navigationTitle(found.isEmpty ? "Пока нет видео" : "Выберите видео")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Назад") { showing = false } } }
                }
            }
        }
    }
}

private extension VideoBrowser {
    var currentURL: URL {
        guard let current = controls.web?.url, current.scheme?.lowercased() == "https" else { return url }
        return current
    }

    func toggleSearch() {
        restartURL = currentURL
        found = []
        placeholder = false
        failure = nil
        scanning.toggle()
    }
}

private final class BrowserControls {
    weak var web: WKWebView?
}

private struct BrowserPage: UIViewRepresentable {
    let url: URL
    let controls: BrowserControls
    let scanning: Bool
    @Binding var placeholder: Bool
    @Binding var found: [URL]
    @Binding var host: String
    @Binding var failure: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        if scanning {
            let controller = config.userContentController
            controller.add(context.coordinator, contentWorld: .defaultClient, name: "video")
            controller.addUserScript(WKUserScript(source: Self.scan, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: false, in: .defaultClient))
        }
        let web = WKWebView(frame: .zero, configuration: config)
        controls.web = web
        web.navigationDelegate = context.coordinator
        web.allowsBackForwardNavigationGestures = true
        web.load(URLRequest(url: url))
        return web
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.stopLoading()
        web.configuration.userContentController.removeAllScriptMessageHandlers()
        web.navigationDelegate = nil
    }

    @MainActor final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let page: BrowserPage
        init(_ page: BrowserPage) { self.page = page }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.securityOrigin.protocol == "https",
                  let raw = message.body as? String, raw.utf8.count <= 8192 else { return }
            let link: URL
            do { link = try VideoLink.parse(raw) }
            catch VideoLink.Problem.placeholder { page.placeholder = true; return }
            catch { return }
            guard !page.found.contains(link) else { return }
            page.found = [link] + Array(page.found.prefix(49))
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = action.request.url?.scheme?.lowercased()
            let allowed = scheme == "https" || (action.targetFrame?.isMainFrame == false && ["about", "blob"].contains(scheme ?? ""))
            if allowed, action.targetFrame == nil, action.navigationType == .linkActivated {
                webView.load(action.request)
            }
            decisionHandler(allowed && action.targetFrame != nil ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            page.placeholder = false
            page.found = []
            page.failure = nil
            page.host = webView.url?.host ?? ""
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            if (error as NSError).code != NSURLErrorCancelled { page.failure = error.localizedDescription }
        }
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    // Isolated world in each frame. Observe DOM and resource URLs without rewriting player requests.
    static let scan = #"""
    (() => {
      const seen = new Set();
      function report(raw, media = false) {
        if (!raw || raw.length > 8192 || seen.size >= 100) return;
        try {
          const u = new URL(raw, document.baseURI);
          if (u.protocol !== 'https:' || seen.has(u.href)) return;
          const manifest = /(?:^|\/)(?:master|playlist|manifest)\.m3u8(?:\/|$)/i.test(u.pathname) ||
            ['format', 'type', 'ext'].some(k => /^(?:m3u8|application\/vnd\.apple\.mpegurl)$/i.test(u.searchParams.get(k)));
          if (!media && !manifest && !/\.(m3u8|mp4|mov|webm|mkv|m4v)$/i.test(u.pathname)) return;
          seen.add(u.href);
          window.webkit.messageHandlers.video.postMessage(u.href);
        } catch {}
      }
      function scan() {
        for (const v of document.querySelectorAll('video,video source')) report(v.currentSrc || v.src, true);
        for (const e of document.querySelectorAll('meta[property^="og:video"]')) report(e.content);
      }
      scan();
      document.addEventListener('loadstart', scan, true);
      document.addEventListener('playing', scan, true);
      setInterval(scan, 2000);
      performance.getEntriesByType('resource').forEach(e => report(e.name));
      new PerformanceObserver(list => list.getEntries().forEach(e => report(e.name)))
        .observe({entryTypes:['resource']});
    })();
    """#
}
