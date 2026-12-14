import Foundation
import UIKit
import WebKit

enum ExtractorError: Error {
    case badResponse
    case timedOut
    case notReadable
}

/// Turns links into clean reading text.
///
/// Pages are parsed by a hidden web view with the page's own scripts switched off and every
/// download blocked, so it's quick and nothing on the page can run. Readability (the engine
/// behind Firefox's Reader View) then picks out the article.
@MainActor
final class Extractor: NSObject {
    static let shared = Extractor()

    enum Priority: Sendable {
        case high
        case normal
    }

    private enum PageFetch {
        case html(String, finalURL: URL)
        case browserFallback(Error)
    }

    nonisolated private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    private lazy var scripts: String = {
        let bundle = Bundle(for: Extractor.self)
        return ["Readability", "ShelfExtract"].compactMap { name in
            bundle.url(forResource: name, withExtension: "js").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }.joined(separator: "\n;\n")
    }()

    private var ruleList: WKContentRuleList?
    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Void, Error>?
    /// The page load being waited for; events from any earlier load are ignored.
    private var currentNavigation: WKNavigation?
    private var loadGeneration = 0
    private var busy = false
    private var highWaiters: [CheckedContinuation<Void, Never>] = []
    private var normalWaiters: [CheckedContinuation<Void, Never>] = []

    /// Set by the app (not the Share card) to read stubborn pages in a full hidden browser.
    static var browser: ((URL, String) async -> (json: String, url: URL)?)?

    /// Optional view to host the hidden web view in (keeps WebKit from pausing it).
    weak var hostView: UIView?

    nonisolated private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        SubscribedSites.loadCookies(into: HTTPCookieStorage.shared)
        config.httpCookieStorage = HTTPCookieStorage.shared
        config.httpShouldSetCookies = true
        config.timeoutIntervalForRequest = 15
        config.httpAdditionalHeaders = [
            "User-Agent": Extractor.userAgent,
            "Accept": "text/html,application/xhtml+xml;q=0.9,*/*;q=0.8",
            "Accept-Language": Locale.preferredLanguages.prefix(3).joined(separator: ",")
        ]
        return URLSession(configuration: config)
    }()

    // MARK: Public

    /// Fetches a link off the main actor and extracts it. Posts on X use X's public embed, which needs no login.
    nonisolated func fetchAndExtract(_ url: URL, priority: Priority = .normal) async throws -> ExtractedArticle {
        if url.isPost {
            return try await extractPost(url, priority: priority)
        }
        // Apple News shares its own short links; read the publisher's original page instead.
        var target = url
        if target.shelfHostName == "apple.news", let original = await Self.originalOfAppleNewsLink(target) {
            target = original
            if target.isPost {
                return try await extractPost(target, priority: priority)
            }
        }
        switch try await Self.fetchPage(target) {
        case .browserFallback(let error):
            // Slow/picky server or sites (like NYT) that turn away non-browsers: try the hidden browser.
            return try await viaBrowser(target, fallbackURL: target, otherwise: error)
        case .html(let html, let finalURL):
            var article = try await extract(html: html, url: finalURL, priority: priority)
            let resolved = URL.resolveCanonical(candidate: article.resolvedURL, finalURL: finalURL, fallback: target)
            article.resolvedURL = resolved.absoluteString
            if article.isComplete(for: resolved) { return article }
            // Only a teaser (or nothing) came through. The full text may need the page's own scripts,
            // or the owner's sign-in, so try the full hidden browser, and keep whichever got more.
            if let fuller = try? await viaBrowser(target, fallbackURL: target, otherwise: ExtractorError.notReadable),
               fuller.wordCount > article.wordCount {
                article = fuller
            }
            // A "checking you're human" screen: the article is there, Shelf just couldn't get past it.
            if article.isBotCheck { throw ExtractorError.badResponse }
            guard article.hasReadableText else { throw ExtractorError.notReadable }
            let checkURL = article.resolvedURL.flatMap(URL.init(string:)) ?? resolved
            article.partial = !article.isComplete(for: checkURL)
            return article
        }
    }

    /// Downloads HTML and decodes it off `@MainActor` so multiple articles can fetch in parallel.
    nonisolated private static func fetchPage(_ url: URL) async throws -> PageFetch {
        // Pages are checked before they're downloaded (a video or a huge file is never pulled in), and
        // stop at 8 MB, so a large share can't run the phone or the Share card out of memory.
        let limit = 8 * 1024 * 1024
        var data = Data()
        let response: URLResponse
        do {
            let (bytes, head) = try await session.bytes(from: url)
            response = head
            guard let http = head as? HTTPURLResponse, (200..<400).contains(http.statusCode) else {
                bytes.task.cancel()
                return .browserFallback(ExtractorError.badResponse)
            }
            if let mime = http.mimeType, !mime.contains("html") && !mime.contains("xml") {
                bytes.task.cancel()
                throw ExtractorError.notReadable
            }
            if head.expectedContentLength > Int64(limit) {
                bytes.task.cancel()
                throw ExtractorError.notReadable
            }
            if head.expectedContentLength > 0 { data.reserveCapacity(Int(head.expectedContentLength)) }
            for try await byte in bytes {
                data.append(byte)
                if data.count > limit {
                    bytes.task.cancel()
                    throw ExtractorError.notReadable
                }
            }
        } catch let error as URLError where error.code == .timedOut || error.code == .networkConnectionLost || error.code == .secureConnectionFailed {
            return .browserFallback(error)
        }
        guard let http = response as? HTTPURLResponse else { return .browserFallback(ExtractorError.badResponse) }
        let html = Self.decode(data, encodingName: http.textEncodingName)
        return .html(html, finalURL: http.url ?? url)
    }

    /// Apple News links lead to a small page that forwards to the publisher's own article.
    nonisolated private static func originalOfAppleNewsLink(_ url: URL) async -> URL? {
        guard let (data, _) = try? await session.data(from: url) else { return nil }
        let html = String(decoding: data, as: UTF8.self)
        let patterns = [#"redirectToUrlAfterTimeout\("(https?://[^"]+)""#, #"<a[^>]+href="(https?://(?!apple\.news)[^"]+)""#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let range = Range(match.range(at: 1), in: html) else { continue }
                let link = html[range].replacingOccurrences(of: "&amp;", with: "&")
                guard let original = URL(string: link) else { continue }
                let host = original.shelfHostName
                if !host.isEmpty, host != "apple.news", host != "apple.com", !host.hasSuffix(".apple.com") { return original }
            }
        }
        return nil
    }

    /// Opens the page in a real, hidden browser (signed in to the owner's subscribed sites) and reads it
    /// once loaded. Slower, so only used when the quick way doesn't work. Not used in the Share card.
    private func viaBrowser(_ url: URL, fallbackURL: URL, otherwise error: Error) async throws -> ExtractedArticle {
        guard let browser = Extractor.browser, let (json, pageURL) = await browser(url, scripts) else { throw error }
        var article = try JSONDecoder().decode(ExtractedArticle.self, from: Data(json.utf8))
        guard article.hasReadableText else { throw error }
        let resolved = URL.resolveCanonical(candidate: article.resolvedURL, finalURL: pageURL, fallback: fallbackURL)
        article.resolvedURL = resolved.absoluteString
        article.partial = !article.isComplete(for: resolved)
        return article
    }

    /// The extraction scripts, for pages the owner opens inside Shelf.
    var pageScripts: String { scripts }

    /// Extracts an already-downloaded page (for example, one captured from Safari).
    func extract(html: String, url: URL, priority: Priority = .normal) async throws -> ExtractedArticle {
        let json = try await runInPage(
            html: html,
            baseURL: url,
            expression: "shelfExtract(document, \(Self.jsString(url.absoluteString)))",
            priority: priority
        )
        return try JSONDecoder().decode(ExtractedArticle.self, from: Data(json.utf8))
    }

    // MARK: Posts on X

    private struct OEmbed: Decodable {
        var author_name: String?
        var html: String
    }

    nonisolated private func extractPost(_ url: URL, priority: Priority) async throws -> ExtractedArticle {
        var components = URLComponents(string: "https://publish.twitter.com/oembed")!
        components.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "omit_script", value: "true"),
            URLQueryItem(name: "dnt", value: "true")
        ]
        let (data, response) = try await Self.session.data(from: components.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ExtractorError.badResponse }
        let embed = try JSONDecoder().decode(OEmbed.self, from: data)
        let author = embed.author_name ?? "X"
        var article = try await parsePost(html: embed.html, author: author, priority: priority)
        article.resolvedURL = url.strippingTrackingParameters.absoluteString
        return article
    }

    private func parsePost(html: String, author: String, priority: Priority) async throws -> ExtractedArticle {
        let json = try await runInPage(
            html: "<html><body></body></html>",
            baseURL: URL(string: "https://x.com/")!,
            expression: "shelfPost(\(Self.jsString(html)), \(Self.jsString(author)))",
            priority: priority
        )
        return try JSONDecoder().decode(ExtractedArticle.self, from: Data(json.utf8))
    }

    // MARK: Web view plumbing

    private func runInPage(html: String, baseURL: URL, expression: String, priority: Priority) async throws -> String {
        await acquire(priority: priority)
        defer { release() }

        do {
            return try await load(html: html, baseURL: baseURL, expression: expression)
        } catch ExtractorError.timedOut {
            // A page that got stuck: start again with a fresh, empty viewer so nothing from it
            // can leak into the next article.
            discardWebView()
            return try await load(html: html, baseURL: baseURL, expression: expression)
        }
    }

    private func load(html: String, baseURL: URL, expression: String) async throws -> String {
        let webView = try await makeWebViewIfNeeded()
        loadGeneration += 1
        let generation = loadGeneration
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.loadContinuation = continuation
                self.currentNavigation = webView.loadHTMLString(html, baseURL: baseURL)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard let self, self.loadGeneration == generation, self.loadContinuation != nil else { return }
                    self.finishLoad(ExtractorError.timedOut)
                }
            }
        } catch {
            discardWebView()
            throw error
        }
        let result = try await webView.evaluateJavaScript(expression, in: nil, contentWorld: .defaultClient)
        guard let json = result as? String else { throw ExtractorError.notReadable }
        return json
    }

    private func discardWebView() {
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        currentNavigation = nil
    }

    private func makeWebViewIfNeeded() async throws -> WKWebView {
        if let webView { return webView }
        if ruleList == nil {
            let rules = """
            [{"trigger":{"url-filter":".*","resource-type":["image","style-sheet","script","font","media","raw","svg-document","popup","fetch","websocket","other","ping"]},"action":{"type":"block"}}]
            """
            ruleList = try? await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "ShelfBlockAll", encodedContentRuleList: rules)
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.suppressesIncrementalRendering = true
        if let ruleList { config.userContentController.add(ruleList) }
        // Attach Readability + ShelfExtract once so each article only evaluates the 1-line extract call.
        let userScript = WKUserScript(source: scripts, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
        config.userContentController.addUserScript(userScript)
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 600), configuration: config)
        view.navigationDelegate = self
        view.isUserInteractionEnabled = false
        view.alpha = 0.01
        if let host = hostView {
            view.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
            host.addSubview(view)
        }
        webView = view
        return view
    }

    private func acquire(priority: Priority) async {
        if !busy { busy = true; return }
        await withCheckedContinuation { continuation in
            switch priority {
            case .high: highWaiters.append(continuation)
            case .normal: normalWaiters.append(continuation)
            }
        }
    }

    private func release() {
        if !highWaiters.isEmpty {
            highWaiters.removeFirst().resume()
        } else if !normalWaiters.isEmpty {
            normalWaiters.removeFirst().resume()
        } else {
            busy = false
        }
    }

    private func finishLoad(_ error: Error?) {
        guard let continuation = loadContinuation else { return }
        loadContinuation = nil
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    // MARK: Helpers

    nonisolated static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    nonisolated static func decode(_ data: Data, encodingName: String?) -> String {
        if let name = encodingName {
            let cf = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cf != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }
}

extension Extractor: WKNavigationDelegate {
    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated {
            guard webView === self.webView, currentNavigation == nil || navigation === currentNavigation else { return }
            finishLoad(nil)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            guard webView === self.webView, currentNavigation == nil || navigation === currentNavigation else { return }
            finishLoad(error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        MainActor.assumeIsolated {
            guard webView === self.webView, currentNavigation == nil || navigation === currentNavigation else { return }
            finishLoad(error)
        }
    }

    nonisolated func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // Only the page itself; no frames, pop-ups or redirects to elsewhere.
        let allow = MainActor.assumeIsolated { navigationAction.targetFrame?.isMainFrame == true && navigationAction.navigationType == .other }
        decisionHandler(allow ? .allow : .cancel)
    }
}

