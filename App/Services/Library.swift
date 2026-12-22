import Foundation
import SwiftData
import WidgetKit
import CoreSpotlight
import UniformTypeIdentifiers
import UIKit
import Security

/// Keeps the saved list up to date: brings in things shared from other apps, prepares their
/// text, and tells the widgets and Spotlight.
@MainActor
final class Library: ObservableObject {
    static let shared = Library()

    let container: ModelContainer
    var context: ModelContext { container.mainContext }

    @Published private(set) var isWorking = false
    /// The saved list couldn't be opened, so Shelf is running on a temporary list that is lost when it
    /// closes. Shares stay safely in the Share button's inbox until the real list opens again.
    @Published private(set) var storageFailed = false
    private var processing = false
    /// Asked to process again while already busy (say, the connection came back mid-batch).
    private var rerunRequested = false
    private var inFlight = Set<UUID>()

    private init() {
        let schema = Schema([Article.self])
        let config = ModelConfiguration("Shelf", schema: schema)
        if let opened = try? ModelContainer(for: schema, configurations: [config]) {
            container = opened
        } else if let retried = try? ModelContainer(for: schema, configurations: [config]) {
            container = retried
        } else {
            // Never open on an empty list as if it were real, and never touch the saved file: run on a
            // temporary list, say so on screen, and leave new shares waiting in the inbox.
            storageFailed = true
            do {
                container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
            } catch {
                fatalError("Shelf couldn't open even a temporary list: \(error)")
            }
        }
        for pair in UserDefaults.standard.array(forKey: Self.mergedKey) as? [[String]] ?? [] where pair.count == 2 {
            if let from = UUID(uuidString: pair[0]), let to = UUID(uuidString: pair[1]) {
                mergedIDs[from] = to
                mergedOrder.append(from)
            }
        }
    }

    private static let mergedKey = "mergedShareIDs"

    // MARK: Saving

    /// Nil when the saved list isn't open (it would only go into the temporary one and be lost).
    @discardableResult
    func save(url: URL, title: String? = nil, origin: Article.Origin = .saved) -> Article? {
        guard !storageFailed else { return nil }
        if let existing = article(for: url) {
            if origin == .saved && existing.origin == .recommended {
                existing.origin = .saved
                existing.createdAt = .now
            }
            if origin == .saved && existing.isRead {
                // Saved again after reading: back to the top of the unread list.
                existing.readAt = nil
                existing.progressIndex = 0
                existing.createdAt = .now
            }
            try? context.save()
            refreshOutside()
            return existing
        }
        let article = Article(url: url, title: title, origin: origin)
        context.insert(article)
        try? context.save()
        refreshOutside()
        return article
    }

    func article(for url: URL) -> Article? {
        let target = url.absoluteString
        var descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.urlString == target })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    func article(id: UUID) -> Article? {
        var descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    func delete(_ article: Article) {
        if Speaker.shared.speakingID == article.id { Speaker.shared.stop() }
        rememberDeleted(article.id)
        CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: [article.id.uuidString])
        context.delete(article)
        try? context.save()
        refreshOutside()
    }

    func setRead(_ article: Article, _ read: Bool) {
        article.readAt = read ? .now : nil
        if !read { article.progressIndex = 0 }
        try? context.save()
        refreshOutside()
    }

    func toggleFavorite(_ article: Article) {
        article.isFavorite.toggle()
        try? context.save()
        refreshOutside()
    }

    // MARK: Bringing things in and preparing them

    /// Imports anything saved from the Share button, then prepares any article still waiting.
    func sync() async {
        // On the temporary list nothing is sent out (it would tell the widget and Spotlight that
        // everything is gone).
        guard !storageFailed else { return }
        recheckSaved()
        importInbox()
        retireForYou()
        await processPending()
    }

    /// Tidies articles saved by older versions: strips page clutter and spots subscriber previews
    /// that were saved as if complete, so they offer to load the full article.
    func recheckSaved() {
        let key = "recheckedSavedV1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        let readyRaw = Article.Status.ready.rawValue
        let descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.statusRaw == readyRaw })
        for article in (try? context.fetch(descriptor)) ?? [] {
            let blocks = article.blocks
            let probe = ExtractedArticle(title: nil, byline: nil, siteName: nil, excerpt: nil, leadImage: nil, blocks: blocks)
            if probe.isPaywallTeaser { article.isPartial = true }
            let cleaned = blocks.filter { !ExtractedArticle.isClutter($0) }
            if cleaned.count != blocks.count {
                article.blocksData = try? JSONEncoder().encode(cleaned)
                article.blockCount = cleaned.count
            }
        }
        try? context.save()
        UserDefaults.standard.set(true, forKey: key)
    }

    func importInbox() {
        // Not into a temporary list: the shares would be lost when Shelf closes.
        guard !storageFailed else { return }
        let records = Inbox.records()
        let items = records.map(\.item)
        guard !items.isEmpty else { return }
        let deleted = Set(UserDefaults.standard.stringArray(forKey: Self.deletedKey) ?? [])
        for item in items {
            if deleted.contains(item.id.uuidString) { continue }
            // The Share card finished getting the text after this share was already brought in: add it.
            if let same = article(id: item.id) {
                let complete = item.extracted.flatMap { e in item.url.flatMap(URL.init(string:)).map { e.isComplete(for: $0) } } ?? true
                let haveWhole = same.status == .ready && !same.isPartial && same.blockCount > 0
                if let extracted = item.extracted, extracted.hasReadableText, complete || !haveWhole,
                   same.blockCount == 0 || extracted.wordCount > same.wordCount {
                    same.apply(extracted)
                    if !complete { same.isPartial = true; same.status = .pending }
                }
                continue
            }
            let url = item.url.flatMap(URL.init(string:))
            if article(id: item.id) == nil, url.map({ article(for: $0) == nil }) ?? true {
                let article = Article(id: item.id, url: url, title: item.title, createdAt: item.createdAt)
                if let extracted = item.extracted, extracted.hasReadableText, url.map({ extracted.isComplete(for: $0) }) ?? true {
                    article.apply(extracted)
                } else if let extracted = item.extracted, extracted.hasReadableText {
                    // Only a teaser came through the Share button; show it, but keep trying for the rest.
                    article.apply(extracted)
                    article.isPartial = true
                    article.status = .pending
                } else if url == nil, let text = item.sharedText {
                    // Plain text shared on its own becomes a note, kept word for word.
                    article.applyNote(text, title: item.title)
                } else {
                    article.sharedText = item.sharedText
                }
                context.insert(article)
            } else if let url, let existing = article(for: url), existing.id != item.id {
                // Shared again: bring it to the top, and if it never came through in full, try again
                // (the owner may have logged in since).
                mergedIDs[item.id] = existing.id
                mergedOrder.removeAll { $0 == item.id }
                mergedOrder.append(item.id)
                saveMergedIDs()
                existing.createdAt = item.createdAt
                existing.readAt = nil
                if existing.origin == .recommended { existing.origin = .saved }
                if let extracted = item.extracted, extracted.isComplete(for: url),
                   existing.blockCount == 0 || existing.isPartial || extracted.wordCount > existing.wordCount {
                    existing.apply(extracted)
                } else if existing.status != .ready || existing.isPartial {
                    existing.attempts = 0
                    existing.status = .pending
                }
            }
        }
        // Only once the list is safely saved are the shares taken out of the inbox; if saving fails they
        // stay there and come in next time (each keeps its own ID, so nothing is added twice).
        do {
            try context.save()
            // Only the records brought in: a fuller version the Share card writes meanwhile is a record of
            // its own, so it stays for next time.
            for record in records { Inbox.remove(account: record.account) }
        } catch {
            context.rollback()
        }
        refreshOutside()
    }

    private static let deletedKey = "deletedShareIDs"

    /// IDs of articles deleted lately, so a share still finishing in the background can't bring one back.
    private func rememberDeleted(_ id: UUID) {
        var ids = UserDefaults.standard.stringArray(forKey: Self.deletedKey) ?? []
        ids.append(id.uuidString)
        UserDefaults.standard.set(Array(ids.suffix(200)), forKey: Self.deletedKey)
    }

    /// Oldest first, so only the newest 300 are kept.
    private var mergedOrder: [UUID] = []

    private func saveMergedIDs() {
        if mergedOrder.count > 300 {
            for old in mergedOrder.prefix(mergedOrder.count - 300) { mergedIDs[old] = nil }
            mergedOrder.removeFirst(mergedOrder.count - 300)
        }
        let pairs = mergedOrder.compactMap { from in mergedIDs[from].map { [from.uuidString, $0.uuidString] } }
        UserDefaults.standard.set(pairs, forKey: Self.mergedKey)
    }

    func processPending() async {
        guard NetworkMonitor.shared.isOnline else { return }
        guard !processing else { rerunRequested = true; return }
        processing = true
        isWorking = true
        defer {
            processing = false
            isWorking = false
            if rerunRequested {
                rerunRequested = false
                Task { await self.processPending() }
            }
        }

        let pendingRaw = Article.Status.pending.rawValue
        let failedRaw = Article.Status.failed.rawValue
        let savedRaw = Article.Origin.saved.rawValue
        let descriptor = FetchDescriptor<Article>(
            predicate: #Predicate { ($0.statusRaw == pendingRaw || $0.statusRaw == failedRaw) && $0.attempts < 3 && $0.originRaw == savedRaw },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        let waiting = (try? context.fetch(descriptor)) ?? []
        guard !waiting.isEmpty else { return }

        let maxConcurrent = 5
        var nextIndex = 0
        await withTaskGroup(of: Void.self) { group in
            func enqueueNext() {
                while nextIndex < waiting.count {
                    let article = waiting[nextIndex]
                    nextIndex += 1
                    guard article.modelContext != nil,
                          article.status == .pending || article.status == .failed else { continue }
                    let id = article.id
                    group.addTask { @MainActor [weak self] in
                        guard let self, let current = self.article(id: id) else { return }
                        await self.prepare(current, priority: .normal)
                    }
                    return
                }
            }
            for _ in 0..<min(maxConcurrent, waiting.count) {
                enqueueNext()
            }
            while await group.next() != nil {
                guard NetworkMonitor.shared.isOnline else { break }
                enqueueNext()
            }
        }
    }

    private static func isOfflineError(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return urlError.code == .notConnectedToInternet
            || urlError.code == .networkConnectionLost
            || urlError.code == .dataNotAllowed
    }

    func prepare(_ article: Article, priority: Extractor.Priority = .normal) async {
        guard NetworkMonitor.shared.isOnline else { return }
        let articleID = article.id
        guard let url = article.url, inFlight.insert(articleID).inserted else { return }
        defer { inFlight.remove(articleID) }
        do {
            let extracted = try await Extractor.shared.fetchAndExtract(url, priority: priority)
            guard article.modelContext != nil else { return }
            article.attempts += 1
            // Picked up in full from the page meanwhile: keep that.
            if article.status == .ready && !article.isPartial {
                try? context.save()
                refreshOutside()
                return
            }
            // Already holding more text (say, from Safari) than this fetch got: keep it.
            if article.blockCount > 0 && extracted.wordCount < article.wordCount {
                // A teaser keeps trying (up to three goes) in case the full text turns up later.
                article.status = article.isPartial && article.attempts < 3 ? .pending : .ready
                try? context.save()
                refreshOutside()
                return
            }
            article.apply(extracted)
            if article.status == .linkOnly, let text = article.sharedText, !text.isEmpty {
                article.blocksData = try? JSONEncoder().encode([Block(t: .paragraph, text: text)])
                article.blockCount = 1
            }
            ImageCache.shared.prefetch(([extracted.leadImage] + extracted.blocks.map(\.src)).compactMap { $0 }.prefix(12).compactMap(URL.init(string:)))
        } catch ExtractorError.notReadable where article.blockCount == 0 && !url.isPaywalledSite {
            guard article.modelContext != nil else { return }
            article.attempts += 1
            article.status = .linkOnly
        } catch {
            guard article.modelContext != nil, !(article.status == .ready && !article.isPartial) else { return }
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            if Self.isOfflineError(error) {
                // Offline: never count against retry limit or mark failed; keep waiting for connection.
                if article.blockCount == 0 {
                    article.status = .pending
                    article.attempts = min(article.attempts, 2)
                    try? context.save()
                }
                return
            }
            article.attempts += 1
            // Keep a teaser readable rather than hiding it behind an error (and keep trying for the rest).
            if article.blockCount > 0 {
                article.status = article.isPartial && article.attempts < 3 ? .pending : .ready
            } else {
                article.status = .failed
            }
        }
        try? context.save()
        refreshOutside()
    }

    /// Stores the article text picked up from the page the owner opened inside Shelf, and remembers the
    /// site's login so future articles from it come through in full by themselves.
    func applyCaptured(_ extracted: ExtractedArticle, to article: Article, from url: URL) async {
        article.apply(extracted)
        article.isPartial = false
        article.status = .ready
        try? context.save()
        refreshOutside()
        ImageCache.shared.prefetch(([extracted.leadImage] + extracted.blocks.map(\.src)).compactMap { $0 }.prefix(12).compactMap(URL.init(string:)))
        if url.isPaywalledSite { SubscribedSites.add(url.shelfHostName) }
        await SignInWebView.shareCookies()
    }

    func retry(_ article: Article) async {
        article.attempts = 0
        if article.blockCount == 0 { article.status = .pending }
        await prepare(article, priority: .high)
    }

    // MARK: Widgets and Spotlight

    private var refreshTask: Task<Void, Never>?
    private struct SpotlightKey: Equatable {
        let id: UUID, title: String, source: String, excerpt: String?, url: String?
    }
    /// Nil until the first update after launch, which always checks what Spotlight holds.
    private var lastIndexed: [SpotlightKey]?
    private var spotlightClearing = false
    private var spotlightWaiting: (ids: Set<String>, items: [CSSearchableItem])?
    /// Shares of a link that was already saved are folded into the saved article: new ID → saved ID.
    private(set) var mergedIDs: [UUID: UUID] = [:]

    /// Updates widgets and Spotlight shortly after a change; several changes in a row (say, a batch of
    /// shares being prepared) only do it once.
    func refreshOutside() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.refreshOutsideNow()
        }
    }

    /// Writes a waiting widget/Spotlight update now (before reading the widget's data, or before iOS
    /// suspends Shelf). Does nothing if nothing changed.
    func flushRefreshOutside() {
        guard refreshTask != nil else { return }
        refreshOutsideNow()
    }

    func refreshOutsideNow() {
        guard !storageFailed else { return }
        refreshTask?.cancel()
        refreshTask = nil
        let savedRaw = Article.Origin.saved.rawValue
        var descriptor = FetchDescriptor<Article>(
            predicate: #Predicate { $0.readAt == nil && $0.originRaw == savedRaw },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        )
        let unread = (try? context.fetch(descriptor)) ?? []
        let next = unread.first.map {
            WidgetSnapshot.Next(id: $0.id, title: $0.title, source: $0.sourceName, minutes: $0.minutes)
        }
        SnapshotStore.write(WidgetSnapshot(unreadCount: unread.count, next: next, updatedAt: .now))
        WidgetCenter.shared.reloadAllTimelines()
        index(unread)
    }

    private static let spotlightKey = "spotlightIDs"

    private func index(_ articles: [Article]) {
        // Only tell Spotlight again when the list it knows about has actually changed.
        let signature = articles.prefix(500).map {
            SpotlightKey(id: $0.id, title: $0.title, source: $0.sourceName, excerpt: $0.excerpt, url: $0.url?.absoluteString)
        }
        guard signature != lastIndexed else { return }
        lastIndexed = signature
        let defaults = UserDefaults.standard
        let current = Set(signature.map(\.id.uuidString))
        let items = Array(articles.prefix(500).map(Self.searchItem))

        // While the one-time clear is running, only the newest list is kept; it's indexed once the clear is done.
        if spotlightClearing {
            spotlightWaiting = (current, items)
            return
        }
        guard let stored = defaults.stringArray(forKey: Self.spotlightKey) else {
            // First time with this version: Shelf doesn't know what's in Spotlight, so clear its entries once.
            // What Spotlight holds is only recorded after the clear succeeds (so an interrupted clear is redone).
            spotlightClearing = true
            spotlightWaiting = (current, items)
            CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: ["articles"]) { error in
                Task { @MainActor in
                    let library = Library.shared
                    library.spotlightClearing = false
                    let latest = library.spotlightWaiting
                    library.spotlightWaiting = nil
                    guard error == nil, let latest else {
                        library.lastIndexed = nil
                        return
                    }
                    defaults.set(Array(latest.ids), forKey: Self.spotlightKey)
                    CSSearchableIndex.default().indexSearchableItems(latest.items) { error in
                        if error != nil { Task { @MainActor in Library.shared.lastIndexed = nil } }
                    }
                }
            }
            return
        }
        // Articles read, deleted or no longer among the newest 500 come out of Spotlight. They stay on the
        // list of what Spotlight holds until it confirms they're gone, so a failed removal is tried again.
        let gone = Set(stored).subtracting(current)
        defaults.set(Array(current.union(gone)), forKey: Self.spotlightKey)
        if !gone.isEmpty {
            CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: Array(gone)) { error in
                Task { @MainActor in
                    if error == nil {
                        let now = Set(defaults.stringArray(forKey: Self.spotlightKey) ?? [])
                        defaults.set(Array(now.subtracting(gone.subtracting(Library.shared.lastIndexed.map { Set($0.map(\.id.uuidString)) } ?? []))), forKey: Self.spotlightKey)
                    } else {
                        Library.shared.lastIndexed = nil
                    }
                }
            }
        }
        CSSearchableIndex.default().indexSearchableItems(items) { error in
            // Try again next time if Spotlight didn't take them.
            if error != nil { Task { @MainActor in Library.shared.lastIndexed = nil } }
        }
    }

    private static func searchItem(_ article: Article) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = article.title
        attributes.contentDescription = [article.sourceName, article.excerpt].compactMap { $0 }.joined(separator: " · ")
        attributes.url = article.url
        return CSSearchableItem(uniqueIdentifier: article.id.uuidString, domainIdentifier: "articles", attributeSet: attributes)
    }

    // MARK: Housekeeping

    /// For You is gone. Its last picks were never saved by the owner, so they go on the same terms as
    /// before (three weeks after they arrived), and the lists it kept go with it. The GitHub key it used
    /// comes off the phone and out of iCloud Keychain, since nothing needs it any more.
    private func retireForYou() {
        let recRaw = Article.Origin.recommended.rawValue
        let cutoff = Date.now.addingTimeInterval(-21 * 24 * 3600)
        let descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.originRaw == recRaw })
        for article in (try? context.fetch(descriptor)) ?? [] {
            // A starred one is a keeper: it belongs with the saved articles.
            if article.isFavorite { article.origin = .saved } else if article.createdAt < cutoff { context.delete(article) }
        }
        if context.hasChanges {
            try? context.save()
            refreshOutside()
        }

        let key = "retiredForYou"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        for name in ["dismissedPicks", "feedbackEvents", "feedbackRevision", "feedbackSentRevision", "feedbackSent", "feedbackSites", "queueDone"] {
            UserDefaults.standard.removeObject(forKey: name)
        }
        let localGone = SharedVault.delete(service: "shelf.feedback", account: "key")
        var synced: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "shelf.feedback.sync",
            kSecAttrAccount as String: "key",
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true
        ]
        if let group = SharedVault.accessGroup { synced[kSecAttrAccessGroup as String] = group }
        let status = SecItemDelete(synced as CFDictionary)
        // Tried again next time if the keychain was locked.
        if localGone, [errSecSuccess, errSecItemNotFound, errSecMissingEntitlement].contains(status) {
            UserDefaults.standard.set(true, forKey: key)
        }
    }
}
