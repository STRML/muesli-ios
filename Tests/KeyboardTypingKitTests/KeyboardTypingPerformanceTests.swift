import XCTest
@testable import KeyboardTypingKit

/// Throughput contracts for the typing path: cached key rows, keystroke throughput, and host-echo deduplication.
@MainActor
final class KeyboardTypingPerformanceTests: XCTestCase {
    func testLayoutRowsComeFromTheCache() {
        let traits = TypingTraits()
        _ = TypingLayout.rows(page: .letters, uppercase: false, traits: traits, showsGlobe: true)
        let clock = ContinuousClock()
        var rowCount = 0
        let elapsed = clock.measure {
            for _ in 0..<2_000 {
                rowCount += TypingLayout.rows(
                    page: .letters, uppercase: false, traits: traits, showsGlobe: true
                ).count
            }
        }
        XCTAssertEqual(rowCount, 8_000)
        XCTAssertLessThan(elapsed, .milliseconds(10))
    }

    func testAThousandKeystrokesStayUnderTheCeiling() {
        let document = FakeDocument()
        let source = FakeSuggestionSource()
        let engine = TypingEngine(document: document, suggestionSource: source, now: { 0 })
        engine.documentDidChange()
        let text = String(repeating: "the quick brown fox jumps over the lazy dog ", count: 23)

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for character in text {
                if character == " " {
                    engine.tapSpace()
                } else {
                    engine.type(String(character))
                }
            }
        }
        XCTAssertEqual(document.before, text)
        XCTAssertLessThan(elapsed, .milliseconds(500))
    }

    /// The host echoes the same traits after every keystroke. With the context unchanged the engine must not ask the
    /// suggestion source again: the strip already shows that partial's suggestions.
    func testTheHostEchoAfterAKeystrokeRecomputesNothing() {
        let document = FakeDocument()
        let source = FakeSuggestionSource()
        let engine = TypingEngine(document: document, suggestionSource: source, now: { 0 })
        engine.documentDidChange()
        engine.type("a")
        let requests = source.requested.count
        engine.apply(traits: engine.state.traits)
        XCTAssertEqual(source.requested.count, requests)
    }

    /// The host echo reuses the context it read for the sync instead of reading the proxy again for the refresh.
    func testTheHostEchoReadsTheContextOnce() {
        let document = FakeDocument()
        let source = FakeSuggestionSource()
        let engine = TypingEngine(document: document, suggestionSource: source, now: { 0 })
        engine.documentDidChange()
        engine.type("a")
        let beforeReads = document.beforeReads
        let afterReads = document.afterReads
        engine.apply(traits: engine.state.traits)
        XCTAssertEqual(document.beforeReads - beforeReads, 1)
        XCTAssertEqual(document.afterReads - afterReads, 1)
    }

    /// One typed letter reads the host's context once before and once after, never twice for the same refresh.
    func testTypingOneLetterReadsTheHostContextOnce() {
        let document = FakeDocument()
        let source = FakeSuggestionSource()
        let engine = TypingEngine(document: document, suggestionSource: source, now: { 0 })
        engine.documentDidChange()
        let beforeReads = document.beforeReads
        let afterReads = document.afterReads
        engine.type("a")
        XCTAssertEqual(document.beforeReads - beforeReads, 1)
        XCTAssertEqual(document.afterReads - afterReads, 1)
    }

    /// Loading the supplementary lexicon updates the strip even when host context and traits did not change.
    func testLexiconUpdateRefreshesSuggestionsWithoutHostChange() {
        let document = FakeDocument()
        let checker = FakeSpellChecker()
        checker.completionTable["th"] = ["the", "this"]
        let builder = TypingSuggestionBuilder(
            makeChecker: { checker },
            languageCandidates: { ["en-US"] }
        )
        let engine = TypingEngine(document: document, suggestionSource: builder, now: { 0 })
        engine.documentDidChange()
        engine.type("t")
        engine.type("h")
        XCTAssertEqual(engine.state.suggestions.first?.text, "the")

        builder.setLexicon([TypingLexiconEntry(userInput: "th", documentText: "Thanks!")])
        // Even a plain traits echo (which does not clear lastRefreshKey) must see the new sourceGeneration.
        engine.apply(traits: engine.state.traits)
        XCTAssertEqual(engine.state.suggestions.first?.text, "Thanks!")
    }
}
