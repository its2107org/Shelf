import Foundation
import SwiftData

/// What was typed in the search box, as separate words.
struct SearchWords: Sendable {
    let words: [String]

    init(_ typed: String) {
        words = Self.plain(typed).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var isEmpty: Bool { words.isEmpty }

    /// Every word is somewhere in the text, whatever its capitals or accents.
    func allIn(_ text: String) -> Bool {
        let text = Self.plain(text)
        return words.allSatisfy { text.range(of: $0, options: Self.loosely) != nil }
    }

    /// A line or so of the text around the first place it has any of the words, or nil if it has none.
    func excerpt(from text: String) -> String? {
        let text = Self.plain(text)
        var first = words.compactMap { text.range(of: $0, options: Self.loosely) }.min { $0.lowerBound < $1.lowerBound }
        // The exact words typed, side by side, beat one of them turning up alone earlier on.
        if let together = text.range(of: words.joined(separator: " "), options: Self.loosely) { first = together }
        guard let first else { return nil }
        var start = text.index(first.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
        if start > text.startIndex, let space = text[start..<first.lowerBound].firstIndex(where: \.isWhitespace) {
            start = text.index(after: space)
        }
        let end = text.index(first.upperBound, offsetBy: 100, limitedBy: text.endIndex) ?? text.endIndex
        let piece = text[start..<end].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return (start > text.startIndex ? "…" : "") + piece + (end < text.endIndex ? "…" : "")
    }

    private static let loosely: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Curly apostrophes and quotes, as articles use, match the straight ones a keyboard types.
    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
    }
}

/// Looks through the text of saved articles, away from the screen so typing stays smooth.
enum ArticleSearch {
    /// Saved articles with all the words between their title, site and text, each with the words around them.
    static func find(_ words: SearchWords, in container: ModelContainer) async -> [UUID: String] {
        let work = Task.detached(priority: .userInitiated) { () -> [UUID: String] in
            let context = ModelContext(container)
            let savedRaw = Article.Origin.saved.rawValue
            let descriptor = FetchDescriptor<Article>(predicate: #Predicate { $0.originRaw == savedRaw })
            var found: [UUID: String] = [:]
            for article in (try? context.fetch(descriptor)) ?? [] {
                if Task.isCancelled { return [:] }
                autoreleasepool {
                    let text = article.blocks.compactMap { $0.t == .image ? $0.caption : $0.text }.joined(separator: "\n")
                    // Between its title, site and text it has every word.
                    if words.allIn([article.title, article.sourceName, text].joined(separator: "\n")),
                       let excerpt = words.excerpt(from: text) { found[article.id] = excerpt }
                }
            }
            return found
        }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }
}
