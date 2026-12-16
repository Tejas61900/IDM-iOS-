import Foundation
import WebKit
import SwiftUI

struct PendingDownloadPrompt: Identifiable {
    let id = UUID()
    let url: URL
    let suggestedFilename: String
    let referer: String?
}

@MainActor
final class BrowserViewModel: NSObject, ObservableObject {
    @Published var urlText: String = AppSettings.shared.homepageURL
    @Published var pageTitle: String = "Browser"
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var isLoading: Bool = false
    @Published var estimatedProgress: Double = 0
    @Published var detectedMedia: [DetectedMedia] = []
    @Published var pendingPrompt: PendingDownloadPrompt?
    @Published var showMediaSheet: Bool = false

    let webView: WKWebView
    private var observations: [NSKeyValueObservation] = []
    private var compiledRuleList: WKContentRuleList?

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let userContent = WKUserContentController()
        let script = WKUserScript(
            source: MediaSnifferScript.source,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        userContent.addUserScript(script)
        config.userContentController = userContent

        self.webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        userContent.add(self, name: "mediaSniffer")
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        applyUserAgent()
        setupObservers()
        compileAdBlocker()

        if let initialURL = URL(string: AppSettings.shared.homepageURL) {
            webView.load(URLRequest(url: initialURL))
        }
    }

    func navigate(to input: String) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let url = URL(string: trimmed), url.scheme == "http" || url.scheme == "https" {
            webView.load(URLRequest(url: url))
            return
        }

        if trimmed.contains(".") && !trimmed.contains(" "),
           let url = URL(string: "https://\(trimmed)") {
            webView.load(URLRequest(url: url))
            return
        }

        let query = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed
        if let searchURL = URL(string: "https://www.google.com/search?q=\(query)") {
            webView.load(URLRequest(url: searchURL))
        }
    }

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reloadOrStop() {
        if isLoading {
            webView.stopLoading()
        } else {
            webView.reload()
        }
    }

    func applyUserAgent() {
        if AppSettings.shared.desktopModeEnabled {
            webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
        } else {
            webView.customUserAgent = nil
        }
    }

    func refreshAdBlockerState() {
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if AppSettings.shared.adBlockerEnabled, let list = compiledRuleList {
            controller.add(list)
        }
    }

    private func compileAdBlocker() {
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "IDMiOSAdBlock",
            encodedContentRuleList: AdBlockRules.jsonString
        ) { [weak self] list, _ in
            Task { @MainActor in
                guard let self, let list else { return }
                self.compiledRuleList = list
                if AppSettings.shared.adBlockerEnabled {
                    self.webView.configuration.userContentController.add(list)
                }
            }
        }
    }

    private func setupObservers() {
        observations = [
            webView.observe(\.url, options: .new) { [weak self] view, _ in
                Task { @MainActor in
                    if let url = view.url {
                        self?.urlText = url.absoluteString
                    }
                }
            },
            webView.observe(\.title, options: .new) { [weak self] view, _ in
                Task { @MainActor in
                    self?.pageTitle = view.title?.isEmpty == false ? view.title! : "Browser"
                }
            },
            webView.observe(\.canGoBack, options: .new) { [weak self] view, _ in
                Task { @MainActor in self?.canGoBack = view.canGoBack }
            },
            webView.observe(\.canGoForward, options: .new) { [weak self] view, _ in
                Task { @MainActor in self?.canGoForward = view.canGoForward }
            },
            webView.observe(\.isLoading, options: .new) { [weak self] view, _ in
                Task { @MainActor in self?.isLoading = view.isLoading }
            },
            webView.observe(\.estimatedProgress, options: .new) { [weak self] view, _ in
                Task { @MainActor in self?.estimatedProgress = view.estimatedProgress }
            }
        ]
    }
}

extension BrowserViewModel: WKScriptMessageHandler {
    nonisolated func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "mediaSniffer",
              let body = message.body as? [String: Any],
              let urlStr = body["url"] as? String,
              let url = URL(string: urlStr) else {
            return
        }
        let title = (body["title"] as? String) ?? ""
        let mime = (body["mime"] as? String) ?? ""
        let isHLS = urlStr.lowercased().contains(".m3u8") || mime.lowercased().contains("mpegurl")

        Task { @MainActor in
            if !self.detectedMedia.contains(where: { $0.url == url }) {
                let fallbackTitle = url.lastPathComponent.isEmpty ? "Media Stream" : url.lastPathComponent
                let media = DetectedMedia(
                    url: url,
                    title: title.isEmpty ? fallbackTitle : "\(title) - \(fallbackTitle)",
                    mimeType: mime,
                    isHLS: isHLS,
                    pageURL: self.webView.url
                )
                self.detectedMedia.insert(media, at: 0)
            }
        }
    }
}

extension BrowserViewModel: WKNavigationDelegate, WKUIDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        didStartProvisionalNavigation navigation: WKNavigation!
    ) {
        Task { @MainActor in
            self.detectedMedia.removeAll()
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard let url = navigationResponse.response.url else {
            decisionHandler(.allow)
            return
        }

        let mime = (navigationResponse.response.mimeType ?? "").lowercased()
        let ext = url.pathExtension.lowercased()
        let downloadableExts: Set<String> = ["zip", "rar", "7z", "tar", "gz", "ipa", "apk", "iso", "dmg", "exe", "mp4", "mkv", "mov", "mp3", "m4a", "pdf", "epub"]

        var isAttachment = false
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disposition.contains("attachment") {
            isAttachment = true
        }

        let isDownloadable = isAttachment
            || downloadableExts.contains(ext)
            || (!navigationResponse.canShowMIMEType && !mime.contains("html"))

        if isDownloadable {
            let suggested = navigationResponse.response.suggestedFilename ?? url.lastPathComponent
            Task { @MainActor in
                self.pendingPrompt = PendingDownloadPrompt(
                    url: url,
                    suggestedFilename: suggested,
                    referer: self.webView.url?.absoluteString
                )
            }
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }
}
