import SwiftUI
import WebKit
import SmoothCore

struct VideoBrowser: View {
    let url: URL
    let choose: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var found: [URL] = []
    @State private var showing = false
    @State private var host = ""
    @State private var failure: String?
    @State private var controls = BrowserControls()

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let failure { Text(failure).font(.footnote).padding(8) }
                BrowserPage(url: url, controls: controls, found: $found, host: $host, failure: $failure)
                HStack(spacing: 24) {
                    Button("Назад", systemImage: "chevron.left") { controls.web?.goBack() }.labelStyle(.iconOnly)
                    Button("Обновить", systemImage: "arrow.clockwise") { controls.web?.reload() }.labelStyle(.iconOnly)
                    Spacer()
                    Button("Видео (\(found.count))") { showing = true }.buttonStyle(.borderedProminent).tint(.blue)
                }.padding()
            }
            .navigationTitle(host.isEmpty ? (url.host ?? "") : host)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Закрыть") { dismiss() } } }
            .sheet(isPresented: $showing) {
                NavigationStack {
                    List {
                        Section {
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

private final class BrowserControls {
    weak var web: WKWebView?
}

private struct BrowserPage: UIViewRepresentable {
    let url: URL
    let controls: BrowserControls
    @Binding var found: [URL]
    @Binding var host: String
    @Binding var failure: String?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        let controller = config.userContentController
        controller.add(context.coordinator, contentWorld: .defaultClient, name: "video")
        controller.addUserScript(WKUserScript(source: Self.scan, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: false, in: .defaultClient))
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
                  let raw = message.body as? String, raw.utf8.count <= 8192,
                  let link = try? VideoLink.parse(raw), !page.found.contains(link) else { return }
            page.found = [link] + Array(page.found.prefix(49))
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let scheme = action.request.url?.scheme?.lowercased()
            let allowed = scheme == "https" || (action.targetFrame?.isMainFrame == false && ["about", "blob"].contains(scheme ?? ""))
            decisionHandler(allowed && action.targetFrame != nil ? .allow : .cancel)
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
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
          if (!media && !/\.(m3u8|mp4|mov|webm|mkv|m4v)$/i.test(u.pathname)) return;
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
