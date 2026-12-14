import XCTest
@testable import DictationPolicyKit

final class TranscriptChunkJoinerTests: XCTestCase {
    func testMidSentenceChunkLowercasesSpuriousCapital() {
        let joined = TranscriptChunkJoiner.join([
            "Yeah, there were a few bugs in the process. Especially with the license requirement and the car numbering. That probably has something to do with it. As far as I know, all of that is fixed now, so",
            "Feel free to just give him a ring."
        ])
        XCTAssertEqual(
            joined,
            "Yeah, there were a few bugs in the process. Especially with the license requirement and the car numbering. That probably has something to do with it. As far as I know, all of that is fixed now, so feel free to just give him a ring."
        )
    }

    func testSentenceEndPreservesNextCapital() {
        XCTAssertEqual(
            TranscriptChunkJoiner.join(["That fixed the issue.", "Feel free to give him a ring."]),
            "That fixed the issue. Feel free to give him a ring."
        )
        XCTAssertEqual(
            TranscriptChunkJoiner.join(["Did that work?", "Yeah it did."]),
            "Did that work? Yeah it did."
        )
        XCTAssertEqual(
            TranscriptChunkJoiner.join(["He said \"done.\"", "Then left."]),
            "He said \"done.\" Then left."
        )
    }

    func testMidSentencePreservesPronounIAcronymsAndCalendarNames() {
        XCTAssertEqual(
            TranscriptChunkJoiner.join(["as far as", "I know it works"]),
            "as far as I know it works"
        )
        XCTAssertEqual(
            TranscriptChunkJoiner.join(["let me know if", "I'm missing anything"]),
            "let me know if I'm missing anything"
        )
        XCTAssertEqual(
            TranscriptChunkJoiner.join(["check the", "API logs on", "Monday morning"]),
            "check the API logs on Monday morning"
        )
    }

    func testSpeechAccumulatorAppliesMidSentenceJoin() {
        var accumulator = SpeechTranscriptAccumulator()
        accumulator.apply("all of that is fixed now, so", start: 0.0, endsUtterance: true)
        accumulator.apply("Feel free to give him a ring.", start: 12.0, endsUtterance: false)
        XCTAssertEqual(accumulator.text, "all of that is fixed now, so feel free to give him a ring.")
    }
}
