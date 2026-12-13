import UIKit

/// `UITextChecker` behind the package's protocol. One instance per document (the suggestion builder drops it when
/// the document changes) and none until a word is on screen.
///
/// Bounded per-document lookup caches eliminate redundant XPC round-trips when the suggestion bar, live
/// autocorrect preview, and Space-bar completion all inspect the same word and common prefixes back-to-back.
@MainActor
final class UITextCheckerAdapter: TypingSpellChecking {
    private struct CacheKey: Hashable {
        let text: String
        let language: String
    }

    private static let cacheLimit = 256

    private let checker = UITextChecker()
    private var misspelledCache: [CacheKey: Bool] = [:]
    private var completionsCache: [CacheKey: [String]] = [:]
    private var guessesCache: [CacheKey: [String]] = [:]

    var availableLanguages: [String] { UITextChecker.availableLanguages }

    func isMisspelled(_ word: String, language: String) -> Bool {
        let key = CacheKey(text: word, language: language)
        if let cached = misspelledCache[key] { return cached }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let found = checker.rangeOfMisspelledWord(in: word, range: range, startingAt: 0, wrap: false, language: language)
        let result = found.location != NSNotFound
        if misspelledCache.count >= Self.cacheLimit { misspelledCache.removeAll(keepingCapacity: true) }
        misspelledCache[key] = result
        return result
    }

    func completions(forPartial partial: String, language: String) -> [String] {
        let key = CacheKey(text: partial, language: language)
        if let cached = completionsCache[key] { return cached }
        let range = NSRange(location: 0, length: (partial as NSString).length)
        let result = checker.completions(forPartialWordRange: range, in: partial, language: language) ?? []
        if completionsCache.count >= Self.cacheLimit { completionsCache.removeAll(keepingCapacity: true) }
        completionsCache[key] = result
        return result
    }

    func ignore(_ word: String) {
        checker.ignoreWord(word)
        misspelledCache.removeAll(keepingCapacity: true)
        guessesCache.removeAll(keepingCapacity: true)
    }

    func guesses(forWord word: String, language: String) -> [String] {
        let key = CacheKey(text: word, language: language)
        if let cached = guessesCache[key] { return cached }
        let range = NSRange(location: 0, length: (word as NSString).length)
        let result = checker.guesses(forWordRange: range, in: word, language: language) ?? []
        if guessesCache.count >= Self.cacheLimit { guessesCache.removeAll(keepingCapacity: true) }
        guessesCache[key] = result
        return result
    }
}
