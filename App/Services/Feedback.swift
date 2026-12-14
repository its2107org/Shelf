import Foundation
import Security

/// What the owner likes: his thumbs on For You picks and the things he saves. Kept on the phone, and,
/// once he connects his private GitHub project, sent there so the daily picker can learn from it.
/// Only titles, links and site names (including the names of sites he subscribes to) ever leave the phone: never article text or logins.
@MainActor
final class Feedback: ObservableObject {
    static let shared = Feedback()

    /// The private GitHub project the daily picker reads.
    static let repository = "its2107org/shelf-feedback"
    private static let path = "feedback.json"
    private static let vault = "shelf.feedback"

    struct Event: Codable, Equatable {
        enum Kind: String, Codable { case like, dislike, save }
        var kind: Kind
        var url: String
        var title: String
        var site: String
        var at: Date
    }

    @Published private(set) var isConnected: Bool
    @Published private(set) var lastSent: Date?

    private var events: [Event]
    private var sending = false
    /// Goes up with every change (and is kept across launches); a send only counts as caught up if
    /// nothing changed while it was on its way.
    private var revision = UserDefaults.standard.integer(forKey: "feedbackRevision")
    private var sentRevision = UserDefaults.standard.integer(forKey: "feedbackSentRevision")
    private var dirty: Bool { revision != sentRevision }

    private init() {
        let stored = UserDefaults.standard.data(forKey: "feedbackEvents")
        events = stored.flatMap { try? JSONDecoder.iso.decode([Event].self, from: $0) } ?? []
        let storedKey = SharedVault.read(service: Feedback.vault, account: "key")
        isConnected = storedKey != nil
        // Once a launch, so Lamplight gets the key even if it was saved before sharing existed.
        if let storedKey { Feedback.shareWithLamplight(storedKey) }
        lastSent = UserDefaults.standard.object(forKey: "feedbackSent") as? Date
    }

    // MARK: Recording

    func record(_ kind: Event.Kind, _ article: Article) {
        guard let url = article.urlString, !Demo.isOn, !SelfTest.isOn else { return }
        // A newer thumb on the same article replaces the older one.
        if kind != .save { events.removeAll { $0.url == url && $0.kind != .save } }
        else if events.contains(where: { $0.url == url && $0.kind == .save }) { return }
        events.append(Event(kind: kind, url: url, title: article.title, site: article.sourceName, at: .now))
        events = Array(events.suffix(400))
        persist()
        Task { await send() }
    }

    func clearRating(_ article: Article) {
        guard let url = article.urlString else { return }
        events.removeAll { $0.url == url && $0.kind != .save }
        persist()
        Task { await send() }
    }

    func updateURL(from old: String, to new: String, title: String, site: String) {
        guard old != new, events.contains(where: { $0.url == old }) else { return }
        for index in events.indices where events[index].url == old {
            events[index].url = new
            if !title.isEmpty { events[index].title = title }
            if !site.isEmpty { events[index].site = site }
        }
        persist()
    }

    private func persist() {
        revision += 1
        UserDefaults.standard.set(revision, forKey: "feedbackRevision")
        if let data = try? JSONEncoder.iso.encode(events) {
            UserDefaults.standard.set(data, forKey: "feedbackEvents")
        }
    }

    // MARK: Connecting

    /// Checks the key works with the private project, then keeps it in the phone's Keychain.
    func connect(key: String) async -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, var request = Self.request("", key: key) else { return false }
        request.httpMethod = "GET"
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
        guard SharedVault.write(Data(key.utf8), service: Self.vault, account: "key") else { return false }
        Self.shareWithLamplight(Data(key.utf8))
        isConnected = true
        revision += 1
        UserDefaults.standard.set(revision, forKey: "feedbackRevision")
        await send()
        queueChanged()
        return true
    }

    func disconnect() {
        SharedVault.delete(service: Self.vault, account: "key")
        Self.stopSharingWithLamplight()
        isConnected = false
    }

    // MARK: Sharing with Lamplight

    /// A second copy of the key that iCloud Keychain carries to the owner's iPad, so Lamplight can read
    /// the reading queue from the same private project. The phone-only copy above stays as it is.
    private static let syncService = "shelf.feedback.sync"

    private static func syncQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: syncService,
            kSecAttrAccount as String: "key",
            kSecAttrSynchronizable as String: true,
            kSecUseDataProtectionKeychain as String: true
        ]
        if let group = SharedVault.accessGroup { query[kSecAttrAccessGroup as String] = group }
        return query
    }

    private static func shareWithLamplight(_ key: Data) {
        let changes: [String: Any] = [
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(syncQuery() as CFDictionary, changes as CFDictionary)
        guard status == errSecItemNotFound else { return }
        let item = syncQuery().merging(changes) { $1 }
        SecItemAdd(item as CFDictionary, nil)
    }

    private static func stopSharingWithLamplight() {
        SecItemDelete(syncQuery() as CFDictionary)
    }

    // MARK: Sending

    /// Writes the whole list to the private project (it's small), replacing the old copy.
    func send() async {
        guard NetworkMonitor.shared.isOnline else { return }
        // His subscribed sites go too (names only), so picks can favour what he can read in full.
        let sites = SubscribedSites.all
        let sitesChanged = sites != (UserDefaults.standard.stringArray(forKey: "feedbackSites") ?? [])
        guard dirty || sitesChanged || lastSent == nil, !sending,
              let keyData = SharedVault.read(service: Self.vault, account: "key") else { return }
        let key = String(decoding: keyData, as: UTF8.self)
        sending = true
        let sendingRevision = revision
        defer {
            sending = false
            // A thumb or save made while this was on its way goes in the next send.
            if revision != sentRevision, sentRevision == sendingRevision { Task { await self.send() } }
        }

        let payload: [String: Any] = ["updatedAt": ISO8601DateFormatter().string(from: .now), "events": events.map { $0.dictionary }, "subscribedSites": sites]
        guard let status = await Self.upload(Self.path, payload: payload, message: "Shelf feedback", key: key) else { return }
        if (200..<300).contains(status) {
            sentRevision = sendingRevision
            UserDefaults.standard.set(sentRevision, forKey: "feedbackSentRevision")
            lastSent = .now
            UserDefaults.standard.set(lastSent, forKey: "feedbackSent")
            UserDefaults.standard.set(sites, forKey: "feedbackSites")
        } else if status == 401 {
            // The key was removed or ran out on GitHub's side.
            disconnect()
        }
    }

    // MARK: Reading queue

    /// What Lamplight, the iPad reader, shows at bedtime: the owner's unread saves, and what he's done with.
    private static let queuePath = "queue.json"
    private var queueTask: Task<Void, Never>?
    private var queueDirty = false
    private var queueSending = false
    /// The lists last sent this launch, so nothing is rewritten when they haven't changed.
    private var queueSent: Data?

    /// Something in the library changed: send the reading queue once things settle, so a burst of
    /// changes makes one write.
    func queueChanged() {
        guard !Demo.isOn, !SelfTest.isOn, !Library.shared.storageFailed else { return }
        queueDirty = true
        queueTask?.cancel()
        queueTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self else { return }
            // Once sending starts, a newer change shouldn't cut it off halfway.
            self.queueTask = nil
            await self.sendQueue()
        }
    }

    func flushQueueIfNeeded() async {
        if queueDirty { await sendQueue() }
    }

    private func sendQueue() async {
        guard NetworkMonitor.shared.isOnline, queueDirty, !queueSending, !Library.shared.storageFailed,
              let keyData = SharedVault.read(service: Self.vault, account: "key") else { return }
        let key = String(decoding: keyData, as: UTF8.self)
        let lists = Library.shared.readingQueue()
        guard let snapshot = try? JSONSerialization.data(withJSONObject: lists, options: [.sortedKeys]) else { return }
        queueDirty = false
        guard snapshot != queueSent else { return }
        queueSending = true
        var payload = lists
        payload["updatedAt"] = ISO8601DateFormatter().string(from: .now)
        let status = await Self.upload(Self.queuePath, payload: payload, message: "Shelf reading queue", key: key)
        queueSending = false
        if let status, (200..<300).contains(status) {
            queueSent = snapshot
            // Changed again while this was on its way.
            if queueDirty { queueChanged() }
        } else {
            // Tried again on the next change.
            queueDirty = true
            if status == 401 { disconnect() }
        }
    }

    /// Replaces one file in the private project with `payload` as JSON. Returns GitHub's answer
    /// code, or nil when the phone couldn't reach it.
    private static func upload(_ path: String, payload: [String: Any], message: String, key: String) async -> Int? {
        var sha: String?
        if let request = Self.request(path, key: key),
           let (data, response) = try? await URLSession.shared.data(for: request),
           (response as? HTTPURLResponse)?.statusCode == 200,
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            sha = existing["sha"] as? String
        }

        guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              var request = Self.request(path, key: key) else { return nil }
        var put: [String: Any] = ["message": message, "content": body.base64EncodedString()]
        if let sha { put["sha"] = sha }
        request.httpMethod = "PUT"
        request.httpBody = try? JSONSerialization.data(withJSONObject: put)
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private static func request(_ path: String, key: String) -> URLRequest? {
        let suffix = path.isEmpty ? "" : "/contents/\(path)"
        guard let url = URL(string: "https://api.github.com/repos/\(repository)\(suffix)") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        return request
    }
}

private extension Feedback.Event {
    var dictionary: [String: Any] {
        ["kind": kind.rawValue, "url": url, "title": title, "site": site, "at": ISO8601DateFormatter().string(from: at)]
    }
}

extension JSONDecoder {
    static let iso: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

extension JSONEncoder {
    static let iso: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
}
