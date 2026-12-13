import XCTest
@testable import KeyboardTypingKit

/// Throughput contracts for the typing path: the key rows the page draws on every body pass, a thousand keystrokes
/// through the engine, and the host echo after each of them. These are ceilings with headroom, not simulator figures.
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
        print("PERF layout 2000 rows: \(elapsed)")
        XCTAssertEqual(rowCount, 8_000)
        XCTAssertLessThan(elapsed, .milliseconds(200))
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
        print("PERF engine \(text.count) keystrokes: \(elapsed), suggestion requests \(source.requested.count)")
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

    /// Repeated partials are served from the builder's cache: the checker is not asked twice for the same word.
    func testTheSuggestionBuilderCachesRepeatedPartials() {
        let checker = FakeSpellChecker()
        checker.completionTable["the"] = ["the", "then", "there"]
        let builder = TypingSuggestionBuilder(
            makeChecker: { checker },
            languageCandidates: { ["en-US"] }
        )
        let first = builder.suggestions(forPartial: "the")
        let calls = checker.calls.count
        for _ in 0..<1_000 {
            XCTAssertEqual(builder.suggestions(forPartial: "the"), first)
        }
        XCTAssertEqual(checker.calls.count, calls, "cached lookups must not touch the checker")
    }
}
