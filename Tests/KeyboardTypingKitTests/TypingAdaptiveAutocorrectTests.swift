import XCTest
@testable import KeyboardTypingKit

@MainActor
private final class MemorySpatialStore: TypingSpatialProfileStoring {
    var profile = TypingSpatialProfile()
    func load() -> TypingSpatialProfile { profile }
    func save(_ profile: TypingSpatialProfile) { self.profile = profile }
}

@MainActor
private final class MemoryPersonalLMStore: TypingPersonalLMStoring {
    var data = TypingPersonalLMData()
    func load() -> TypingPersonalLMData { data }
    func save(_ data: TypingPersonalLMData) { self.data = data }
}

@MainActor
final class TypingAdaptiveAutocorrectTests: XCTestCase {
    private func makeCorrector(
        checker: FakeSpellChecker,
        spatial: TypingSpatialModel? = nil,
        personalLM: TypingPersonalLM? = nil
    ) -> TypingAutocorrector {
        TypingAutocorrector(
            checker: { checker },
            languageCandidates: { ["en-US"] },
            traits: { TypingTraits() },
            isEnabled: { true },
            spatialModel: spatial,
            personalLM: personalLM
        )
    }

    // MARK: 1. Uncensored Profanity & Slang

    func testProfanityIsNeverCensoredToDuckOrShot() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["fuck", "fucking", "fucked", "shit", "bullshit", "bitch", "asshole"]
        checker.guessTable = [
            "fuck": ["duck"],
            "fucking": ["ducking"],
            "fucked": ["ducked"],
            "shit": ["shot", "shut"],
            "bullshit": ["bullshot"],
            "bitch": ["batch", "birch"],
            "asshole": ["ashy"],
        ]
        checker.listGuessesAsUsed()
        let corrector = makeCorrector(checker: checker)

        for word in ["fuck", "fucking", "fucked", "shit", "bullshit", "bitch", "asshole"] {
            let plan = corrector.wordCompleted(TypingWordCompletedEvent(
                word: word, boundary: .space, contextBefore: "that is \(word)", documentIdentifier: nil
            ))
            XCTAssertNil(plan, "'\(word)' must never be censored to a sanitized lookalike")
        }
    }

    func testMistypedProfanityCorrectsToIntendedProfanityInsteadOfSanitizedTrap() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["fukc", "fuvk", "fucjing", "shti", "bullshti", "btich"]
        checker.guessTable = [
            "fukc": ["duck"],
            "fuvk": ["duck"],
            "fucjing": ["ducking"],
            "shti": ["shot", "shut"],
            "bullshti": ["bullshot"],
            "btich": ["batch"],
        ]
        checker.listGuessesAsUsed()
        let corrector = makeCorrector(checker: checker)

        let cases: [(String, String)] = [
            ("fukc", "fuck"),
            ("fuvk", "fuck"),
            ("fucjing", "fucking"),
            ("shti", "shit"),
            ("bullshti", "bullshit"),
            ("btich", "bitch"),
        ]
        for (typed, expected) in cases {
            let plan = corrector.wordCompleted(TypingWordCompletedEvent(
                word: typed, boundary: .space, contextBefore: "oh \(typed)", documentIdentifier: nil
            ))
            XCTAssertEqual(plan?.insertText, expected, "Expected '\(typed)' -> '\(expected)'")
        }
    }

    func testContextualDuckingSlipCorrectsAndOneShotRejectionProtectsForever() {
        let checker = FakeSpellChecker()
        // Both "duck" and "ducking" are valid English words (not misspelled).
        let lm = TypingPersonalLM()
        let corrector = makeCorrector(checker: checker, personalLM: lm)

        let plan1 = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "duck", boundary: .space, contextBefore: "what the duck", documentIdentifier: nil
        ))
        XCTAssertEqual(plan1?.insertText, "fuck")

        let plan2 = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "ducking", boundary: .space, contextBefore: "this is so ducking", documentIdentifier: nil
        ))
        XCTAssertEqual(plan2?.insertText, "fucking")

        // If the user actually wanted "duck" and rejects it once, never override "duck" again.
        corrector.replacementWasRejected(TypingReplacementUndo(
            replacedText: "duck ", insertedText: "fuck ", originalWord: "duck"
        ))
        let afterReject = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "duck", boundary: .space, contextBefore: "what the duck", documentIdentifier: nil
        ))
        XCTAssertNil(afterReject)
    }

    func testSwipeDecoderIncludesUncensoredWords() {
        let decoder = TypingSwipeDecoder()
        let path: [TypingSwipePoint] = [
            TypingSwipeDecoder.keyCenters[Int(Character("f").asciiValue! - 97)],
            TypingSwipeDecoder.keyCenters[Int(Character("u").asciiValue! - 97)],
            TypingSwipeDecoder.keyCenters[Int(Character("c").asciiValue! - 97)],
            TypingSwipeDecoder.keyCenters[Int(Character("k").asciiValue! - 97)],
        ]
        let results = decoder.decode(points: path, limit: 3)
        XCTAssertEqual(results.first, "fuck")
    }

    // MARK: 2. Continuous 2D Spatial Model & Online Adaptation

    func testBorderGrazeCostsLessThanDeadCenterTap() {
        let spatial = TypingSpatialModel()
        let dCenter = TypingSpatialModel.canonicalCenters["d"]!
        let fCenter = TypingSpatialModel.canonicalCenters["f"]!
        let borderGraze = TypingTouchPoint(x: (dCenter.x + fCenter.x) * 0.5 + 0.05, y: dCenter.y)
        let weights = TypingEditWeights()

        let grazeCost = spatial.substitutionCost(typed: "d", candidate: "f", touch: borderGraze, weights: weights)
        let deadCenterCost = spatial.substitutionCost(typed: "d", candidate: "f", touch: dCenter, weights: weights)
        XCTAssertLessThan(grazeCost, deadCenterCost)
        XCTAssertLessThan(grazeCost, 0.25)
    }

    func testOnlineSpatialCalibrationAdaptsToSystematicThumbDriftAndPersists() {
        let store = MemorySpatialStore()
        let spatial = TypingSpatialModel(store: store)
        let baseE = TypingSpatialModel.canonicalCenters["e"]!
        let baseR = TypingSpatialModel.canonicalCenters["r"]!
        // User systematically lands +0.30 to the right and +0.15 below keys in the top-left cluster.
        let shiftedTouches = [
            TypingTouchPoint(x: baseE.x + 0.30, y: baseE.y + 0.15),
            TypingTouchPoint(x: baseR.x + 0.30, y: baseR.y + 0.15),
        ]
        for _ in 0..<18 {
            spatial.recordWordTouches(word: "er", touches: shiftedTouches)
        }
        spatial.flush()

        let reloaded = TypingSpatialModel(store: store)
        let adaptedE = reloaded.effectiveCenter(for: "e")!
        XCTAssertGreaterThan(adaptedE.x, baseE.x + 0.20)
        XCTAssertGreaterThan(adaptedE.y, baseE.y + 0.08)

        // Rarely-typed neighbor in the same top-left cluster ('q') immediately inherits cluster drift.
        let baseQ = TypingSpatialModel.canonicalCenters["q"]!
        let adaptedQ = reloaded.effectiveCenter(for: "q")!
        XCTAssertGreaterThan(adaptedQ.x, baseQ.x + 0.15)
    }

    func testSpatialTouchDisambiguatesCloseCandidates() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["tost"]
        // Both "test" (e) and "tist" / "rost" — test two real candidates equidistant in discrete QWERTY:
        // "fast" vs "dast"? Use "fame" vs "dame" for typo "same"? Better: "dame" vs "fame" for "game" -> "g" is next to f, not d.
        // Use "sore" vs "dore"? Even cleaner: "tare" vs "rare" vs "fare" for typo "yare" or "care":
        // Actually "d" and "s" are both neighbors of "a": "bat" vs "sat" vs "cat" — "w" is between q and e, "r" is between e and t.
        // For "tost" -> ["test", "toast"] or "bork" -> ["work", "fork"]? No, use "tame" vs "fame" for "game" where touch lands near 'f' vs 't'!
        checker.misspelled = ["gamez"]
        checker.misspelled = ["hork"]
        checker.guessTable = ["hork": ["work", "fork"]]
        // Better: exact tie in discrete edit cost: "fame" and "tame" are BOTH 1 neighbor sub from "game" ('g' neighbors both 'f' and 't'!)
        checker.misspelled = ["gake"]
        checker.guessTable = ["gake": ["fake", "take"]]
        checker.listGuessesAsUsed()

        let spatial = TypingSpatialModel()
        let corrector = makeCorrector(checker: checker, spatial: spatial)

        let fCenter = TypingSpatialModel.canonicalCenters["f"]!
        let gCenter = TypingSpatialModel.canonicalCenters["g"]!
        let aCenter = TypingSpatialModel.canonicalCenters["a"]!
        let kCenter = TypingSpatialModel.canonicalCenters["k"]!
        let eCenter = TypingSpatialModel.canonicalCenters["e"]!

        // Touch for 'g' grazed toward 'f' -> should pick "fake" decisively.
        let grazeTowardF = TypingTouchPoint(x: (gCenter.x + fCenter.x) * 0.5, y: gCenter.y)
        let plan = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "gake",
            boundary: .space,
            contextBefore: "that is gake",
            documentIdentifier: nil,
            touches: [grazeTowardF, aCenter, kCenter, eCenter]
        ))
        XCTAssertEqual(plan?.insertText, "fake")
    }

    // MARK: 3. Fast Personal LM & Dictation Feed

    func testDictationImmediatelyTrainsPersonalLMForTypingCorrection() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["zergilng", "heelre", "zergling", "heeler"]
        checker.guessTable = ["zergilng": [], "heelre": []]

        let store = MemoryPersonalLMStore()
        let lm = TypingPersonalLM(store: store)
        // User dictates a sentence once through Muesli.
        lm.ingestDictatedText("Check the zergling cluster on heeler right now.")

        let reloadedLM = TypingPersonalLM(store: store)
        let corrector = makeCorrector(checker: checker, personalLM: reloadedLM)

        let plan1 = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "zergilng", boundary: .space, contextBefore: "the zergilng", documentIdentifier: nil
        ))
        XCTAssertEqual(plan1?.insertText, "zergling")

        let plan2 = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "heelre", boundary: .space, contextBefore: "on heelre", documentIdentifier: nil
        ))
        XCTAssertEqual(plan2?.insertText, "heeler")
    }

    func testStripAcceptanceTeachesPersonalTypoPairImmediately() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["omw"]
        let lm = TypingPersonalLM()
        let corrector = makeCorrector(checker: checker, personalLM: lm)

        corrector.suggestionWasAccepted(typed: "tehre", chosen: "there", contextBefore: "over tehre")
        let plan = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "tehre", boundary: .space, contextBefore: "right tehre", documentIdentifier: nil
        ))
        XCTAssertEqual(plan?.insertText, "there")
    }

    // MARK: 4. SwiftKey-Grade Split-Word Recovery

    func testMissedSpaceCompoundsSplitCleanlyWithoutSplittingUnknownSingleWords() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["inthe", "ofthe", "dontknow", "ihave", "whatthefuck", "kubectl"]
        checker.guessTable = [:]
        let corrector = makeCorrector(checker: checker)

        let splits: [(String, String)] = [
            ("inthe", "in the"),
            ("ofthe", "of the"),
            ("dontknow", "don't know"),
            ("ihave", "I have"),
            ("whatthefuck", "what the fuck"),
        ]
        for (typed, expected) in splits {
            let plan = corrector.wordCompleted(TypingWordCompletedEvent(
                word: typed, boundary: .space, contextBefore: "well \(typed)", documentIdentifier: nil
            ))
            XCTAssertEqual(plan?.insertText, expected, "Expected '\(typed)' to split into '\(expected)'")
        }

        let unknownSingle = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "kubectl", boundary: .space, contextBefore: "run kubectl", documentIdentifier: nil
        ))
        XCTAssertNil(unknownSingle, "Unknown technical words must never be falsely split")
    }

    // MARK: 5. Live Dynamic Invisible Hit Targets

    func testLiveSpatialHitTargetBiasesBorderGrazesWithoutOverridingDeadCenterTaps() {
        let spatial = TypingSpatialModel()
        let eCenter = TypingSpatialModel.canonicalCenters["e"]!
        let rCenter = TypingSpatialModel.canonicalCenters["r"]!
        let jCenter = TypingSpatialModel.canonicalCenters["j"]!
        let kCenter = TypingSpatialModel.canonicalCenters["k"]!

        // Border graze slightly on the 'r' side of the e/r boundary after "th" -> snaps live to 'e'.
        let erBorderOnRSide = TypingTouchPoint(x: (eCenter.x + rCenter.x) * 0.5 + 0.04, y: eCenter.y)
        XCTAssertEqual(spatial.resolveLetter(at: erBorderOnRSide, staticLetter: "r", partialPrefix: "th"), "e")

        // Dead-center tap on 'r' after "th" stays 'r' (for "three" / "through").
        XCTAssertEqual(spatial.resolveLetter(at: rCenter, staticLetter: "r", partialPrefix: "th"), "r")

        // Border graze slightly on the 'j' side of the j/k boundary after "fuc" -> snaps live to 'k'.
        let jkBorderOnJSide = TypingTouchPoint(x: (jCenter.x + kCenter.x) * 0.5 - 0.04, y: jCenter.y)
        XCTAssertEqual(spatial.resolveLetter(at: jkBorderOnJSide, staticLetter: "j", partialPrefix: "fuc"), "k")
    }

    func testLiveSpatialHitTargetUsesAdaptedPersonalThumbOffsets() {
        let spatial = TypingSpatialModel()
        let baseD = TypingSpatialModel.canonicalCenters["d"]!
        let baseF = TypingSpatialModel.canonicalCenters["f"]!
        // User consistently lands +0.30 right of 'd' and 'f'.
        for _ in 0..<20 {
            spatial.recordWordTouches(
                word: "df",
                touches: [
                    TypingTouchPoint(x: baseD.x + 0.30, y: baseD.y),
                    TypingTouchPoint(x: baseF.x + 0.30, y: baseF.y),
                ]
            )
        }
        // A tap slightly past the static d/f midpoint (static hit = 'f') is actually closer to the user's
        // personalized 'd' center (+0.30) than their personalized 'f' center (+0.30) -> resolves to 'd'!
        let driftedDTap = TypingTouchPoint(x: baseD.x + 0.55, y: baseD.y)
        XCTAssertEqual(spatial.resolveLetter(at: driftedDTap, staticLetter: "f", partialPrefix: ""), "d")
    }

    // MARK: 6. High-Frequency 3-Letter Neighbor Typos

    func testThreeLetterNeighborTyposFixTbeAndProtectTechAbbreviations() {
        let checker = FakeSpellChecker()
        checker.misspelled = ["tbe", "tge", "ypu", "npm", "sre", "npt", "gpw"]
        checker.guessTable = [
            "tbe": ["the"],
            "tge": ["the"],
            "ypu": ["you"],
            "gpw": ["how"],
            "npm": ["nap"],
            "sre": ["are"],
            "npt": ["not"],
        ]
        checker.listGuessesAsUsed()
        let corrector = makeCorrector(checker: checker)

        let tbePlan = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "tbe", boundary: .space, contextBefore: "in tbe", documentIdentifier: nil
        ))
        XCTAssertEqual(tbePlan?.insertText, "the")

        let ypuPlan = corrector.wordCompleted(TypingWordCompletedEvent(
            word: "ypu", boundary: .space, contextBefore: "for ypu", documentIdentifier: nil
        ))
        XCTAssertEqual(ypuPlan?.insertText, "you")

        // Protected / ambiguous 3-letter technical abbreviations must stay untouched.
        for kept in ["npm", "sre", "npt"] {
            let plan = corrector.wordCompleted(TypingWordCompletedEvent(
                word: kept, boundary: .space, contextBefore: "check \(kept)", documentIdentifier: nil
            ))
            XCTAssertNil(plan, "Expected '\(kept)' to remain uncorrected")
        }
    }
}
