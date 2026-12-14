import Foundation
import SwiftData

/// Fetches Claude's daily picks and adds them to the For You tab.
@MainActor
final class Recommendations: ObservableObject {
    static let shared = Recommendations()

    struct Feed: Decodable {
        struct Item: Decodable {
            var url: String
            var title: String
            var source: String?
            var summary: String?
            var why: String?
            var image: String?
            var minutes: Int?
            var addedAt: Date?
        }
        var generatedAt: Date?
        var items: [Item]
    }

    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    /// The picks list hasn't been updated for weeks (the daily picker may have stopped).
    @Published private(set) var stale = false

    private var feedURL: URL? {
        (Bundle.main.object(forInfoDictionaryKey: "ShelfFeedURL") as? String).flatMap(URL.init(string:))
    }

    func refresh(force: Bool = false) async {
        guard let feedURL, !isLoading, !Demo.isOn, !Library.shared.storageFailed else { return }
        if !force, let lastUpdated, Date.now.timeIntervalSince(lastUpdated) < 30 * 60 { return }
        isLoading = true
        defer { isLoading = false }

        var request = URLRequest(url: feedURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { failed = true; return }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let feed = try decoder.decode(Feed.self, from: data)
            // An old list would add picks only to tidy them straight away: keep the ones already here.
            if let generated = feed.generatedAt, Date.now.timeIntervalSince(generated) > 14 * 24 * 3600 {
                stale = true
                failed = true
                return
            }
            stale = false
            apply(feed)
            lastUpdated = .now
            failed = false
        } catch {
            failed = true
        }
    }

    /// Picks turned down, oldest first (so the newest 500 are the ones kept).
    private var dismissed: [String] {
        get { UserDefaults.standard.stringArray(forKey: "dismissedPicks") ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(500)), forKey: "dismissedPicks") }
    }

    /// "Not for me": hides a pick for good.
    func dismiss(_ article: Article) {
        if let url = article.urlString {
            dismissed = dismissed.filter { $0 != url } + [url]
        }
        Feedback.shared.record(.dislike, article)
        Library.shared.delete(article)
    }

    /// Thumbs up or down on a pick (tapping the same thumb again clears it). Thumbs down hides it.
    func rate(_ article: Article, liked: Bool) {
        let value = liked ? 1 : -1
        if article.rating == value {
            article.rating = 0
            Feedback.shared.clearRating(article)
        } else if liked {
            article.rating = 1
            Feedback.shared.record(.like, article)
        } else {
            article.rating = -1
            dismiss(article)
            return
        }
        try? Library.shared.context.save()
    }

    private func apply(_ feed: Feed) {
        let library = Library.shared
        let stamp = feed.generatedAt ?? .now
        let turnedDown = Set(dismissed)
        for (offset, item) in feed.items.enumerated() {
            guard let url = URL(string: item.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  !turnedDown.contains(item.url) else { continue }
            let added = min(item.addedAt ?? stamp, .now)
            if let existing = library.article(for: url) {
                if existing.origin == .recommended {
                    existing.recommendationReason = item.why
                }
                continue
            }
            let article = Article(url: url, title: item.title, origin: .recommended, createdAt: added.addingTimeInterval(-Double(offset)))
            article.siteName = item.source ?? url.shelfHostName
            article.excerpt = item.summary
            article.leadImage = item.image
            article.recommendationReason = item.why
            article.recommendedAt = added
            if let minutes = item.minutes { article.wordCount = minutes * 230 }
            library.context.insert(article)
        }
        try? library.context.save()
        library.pruneRecommendations()
    }
}
