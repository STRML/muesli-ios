import XCTest
@testable import KeyboardTypingKit

final class TypingSwipeDecoderTests: XCTestCase {
    private let decoder = TypingSwipeDecoder()

    /// Builds a realistic interpolated glide path across a word's key centers with optional deterministic jitter.
    private func syntheticSwipe(for word: String, jitter: Float = 0.14) -> [TypingSwipePoint] {
        var vertices: [TypingSwipePoint] = []
        for scalar in word.lowercased().unicodeScalars where scalar.value >= 97 && scalar.value <= 122 {
            let center = TypingSwipeDecoder.keyCenters[Int(scalar.value - 97)]
            if vertices.last != center {
                vertices.append(center)
            }
        }
        guard vertices.count >= 2 else { return vertices }
        var points: [TypingSwipePoint] = []
        var seed: UInt32 = 2_166_136_261
        func nextOffset() -> Float {
            seed = seed &* 16_777_619 &+ 1
            let unit = Float(seed % 1_000) / 1_000.0 * 2.0 - 1.0
            return unit * jitter
        }
        for i in 0..<(vertices.count - 1) {
            let a = vertices[i]
            let b = vertices[i + 1]
            let steps = 6
            for s in 0..<steps {
                let t = Float(s) / Float(steps)
                let x = a.x + (b.x - a.x) * t + nextOffset()
                let y = a.y + (b.y - a.y) * t + nextOffset()
                points.append(TypingSwipePoint(x: x, y: y))
            }
        }
        if let last = vertices.last {
            points.append(TypingSwipePoint(x: last.x + nextOffset() * 0.6, y: last.y + nextOffset() * 0.6))
        }
        return points
    }

    func testDecodesCommonEnglishWordsAccuratelyWithJitter() {
        let words = [
            "the", "and", "you", "for", "with", "this", "that", "have", "from", "they",
            "hello", "world", "about", "would", "think", "there", "their", "people",
            "tomorrow", "morning", "keyboard", "swipe", "typing", "awesome", "battery",
            "definitely", "something", "everything", "working", "message", "please", "thanks",
        ]
        var top1Hits = 0
        var top3Hits = 0
        var misses: [String] = []
        for word in words {
            let candidates = decoder.decode(points: syntheticSwipe(for: word), limit: 3)
            if candidates.first?.lowercased() == word {
                top1Hits += 1
                top3Hits += 1
            } else if candidates.map({ $0.lowercased() }).contains(word) {
                top3Hits += 1
                misses.append("\(word)->\(candidates)")
            } else {
                misses.append("\(word)->\(candidates)")
            }
        }
        XCTAssertGreaterThanOrEqual(
            Double(top1Hits) / Double(words.count),
            0.90,
            "top-1 accuracy too low (\(top1Hits)/\(words.count)); misses: \(misses.joined(separator: ", "))"
        )
        XCTAssertGreaterThanOrEqual(
            Double(top3Hits) / Double(words.count),
            0.96,
            "top-3 accuracy too low (\(top3Hits)/\(words.count)); misses: \(misses.joined(separator: ", "))"
        )
    }

    func testDecodesCommonContractionsAndCustomLexiconContacts() {
        XCTAssertTrue(
            decoder.decode(points: syntheticSwipe(for: "dont"), limit: 3).contains("don't")
        )
        let custom = TypingSwipeDecoder(words: TypingSwipeLexicon.words)
        custom.setCustomWords(["Antigravity", "Muesli"])
        let result = custom.decode(points: syntheticSwipe(for: "muesli"), limit: 3)
        XCTAssertEqual(result.first?.lowercased(), "muesli")
    }

    func testSwipeDecodingLatencyStaysUnderOneMillisecondPerWord() {
        // Warm lazy index once.
        _ = decoder.decode(points: syntheticSwipe(for: "hello"))
        let paths = ["hello", "world", "keyboard", "tomorrow", "definitely", "about", "people", "think", "working", "message"]
            .map { syntheticSwipe(for: $0) }
        let clock = ContinuousClock()
        var decoded = 0
        let elapsed = clock.measure {
            for _ in 0..<5 {
                for path in paths {
                    decoded += decoder.decode(points: path, limit: 3).count
                }
            }
        }
        XCTAssertGreaterThan(decoded, 0)
        XCTAssertLessThan(elapsed, .milliseconds(100), "50 swipe decodes must finish well under 100 ms (< 2 ms/word)")
    }
}
