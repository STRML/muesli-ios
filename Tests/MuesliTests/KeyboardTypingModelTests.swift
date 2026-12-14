import UIKit
import XCTest
@testable import Muesli

private final class FakeTraits: NSObject, UITextInputTraits {
    var autocapitalizationType: UITextAutocapitalizationType = .sentences
    var autocorrectionType: UITextAutocorrectionType = .default
    var spellCheckingType: UITextSpellCheckingType = .default
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .default
    var returnKeyType: UIReturnKeyType = .default
    var enablesReturnKeyAutomatically = false
    var isSecureTextEntry = false
}

/// A proxy with no document yet. `NoDocumentYetProxy` in TypingDocumentIdentityTests, repeated here as private.
private final class NoDocumentYetProxy: NSObject {
    @objc(documentIdentifier) var identifier: NSUUID? { nil }
}

/// The keyboard-target half of the typing work: the controller wiring, the UIKit trait mapping and the real
/// `UITextChecker`. The pure logic is covered by KeyboardTypingKitTests on the Mac.
@MainActor
final class KeyboardTypingModelTests: XCTestCase {
    private var directory: URL!
    private var store: SharedStore!
    private var controller: KeyboardController!
    private var inserted: [String] = []
    private var deletes = 0
    private var switches = 0
    private var before = ""

    override func setUp() async throws {
        try await super.setUp()
        // The model keeps taken-back words in the app's defaults across launches; start each test with none.
        UserDefaults.standard.removeObject(forKey: TypingLearnedWordsDefaults.defaultKey)
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("kb-typing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let bus = StubEventBus()
        store = LiveAppFixture.store(directory: directory, bus: bus)
        controller = KeyboardController(store: store, eventBus: bus)
        inserted = []
        deletes = 0
        switches = 0
        before = ""
        controller.textInserter = { [weak self] in self?.inserted.append($0); self?.before += $0 }
        controller.textDeleter = { [weak self] count in
            self?.deletes += count
            if let self { self.before = String(self.before.dropLast(count)) }
        }
        controller.inputModeSwitcher = { [weak self] in self?.switches += 1 }
        controller.typing.document.beforeReader = { [weak self] in
            (self?.before.isEmpty ?? true) ? nil : self?.before
        }
        controller.typing.document.afterReader = { nil }
        controller.typing.document.identifierReader = { nil }
        controller.typing.setDocumentLanguage("en-US")
    }

    override func tearDown() async throws {
        controller = nil
        store = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    private func startListening() throws {
        let request = DictationRequest()
        try store.claimRequest(request)
        try store.saveKeyboardRuntimeStatus(KeyboardRuntimeStatus(
            isActive: true, activeRequestID: request.id, phase: .recording, message: "x",
            supportsBackgroundStart: true, inputLevel: 0.5))
        try store.saveKeyboardHandoffState(.init(requestID: request.id, phase: .recordingStarted))
        controller.prepareInitialPresentationState()
    }

    // MARK: Startup

    /// The startup crash of builds 19 and 20: applying the saved handoff state at launch changes the dictation
    /// phase, which refreshes the typing engine, which read the proxy's document identifier before the host had a
    /// document. The real read is `TypingDocumentIdentity.read`; this drives that path with a proxy that has none.
    func testApplyingAHandoffStateAtStartupWithNoDocumentYetDoesNotTrap() throws {
        let proxy = NoDocumentYetProxy()
        controller.typing.document.identifierReader = { TypingDocumentIdentity.read(from: proxy) }
        try startListening()
        XCTAssertEqual(controller.dictationPhase, .recording)
        controller.typing.hostDidChange(traits: FakeTraits())
        XCTAssertNil(controller.typing.document.documentIdentifier)
    }

    // MARK: Pages and dictation

    /// Matrix row: switching pages mid-dictation keeps the recording and shows it on both. The Full keyboard shows
    /// the Dictate page for a dictation; ABC takes the Type page back for it.
    func testSwitchingPagesMidDictationKeepsTheRecording() throws {
        try store.saveKeyboardTypingSettings(KeyboardTypingSettings(autocorrect: true, showsDictatePanelWhileRecording: true))
        controller.loadTypingSettings()
        try startListening()
        XCTAssertEqual(controller.dictationPhase, .recording)
        XCTAssertEqual(controller.surface, .dictate)
        XCTAssertTrue(controller.showsActiveWaveform)
        controller.showTypePage()
        XCTAssertEqual(controller.surface, .type)
        XCTAssertEqual(controller.dictationPhase, .recording)
        XCTAssertTrue(controller.showsActiveWaveform)
        controller.selectedSurface = .dictate
        XCTAssertEqual(controller.surface, .dictate)
        XCTAssertEqual(controller.dictationPhase, .recording)
    }

    func testTheTypePageIsTheDefault() {
        XCTAssertEqual(controller.selectedSurface, .type)
        XCTAssertEqual(controller.surface, .type)
    }

    /// Matrix row: setup verification pending forces the Dictate page, where the Verify row lives.
    func testPendingSetupVerificationShowsTheDictatePage() {
        let now = Date()
        controller.setupVerificationChallenge = KeyboardSetupVerificationChallenge(
            id: UUID(), createdAt: now, expiresAt: now.addingTimeInterval(60))
        XCTAssertTrue(controller.hasPendingSetupVerification)
        XCTAssertEqual(controller.surface, .dictate)
    }

    /// Matrix row: Record while the mic session is not running opens Muesli, like the Start pill.
    func testRecordOpensMuesliWhenTheMicSessionIsNotRunning() {
        controller.prepareLaunchRequestIfNeeded()
        XCTAssertNotNil(controller.launchURL)
        XCTAssertEqual(controller.opensMuesliFromPrimaryButton, controller.recordKeyMode == .openMuesli)
        XCTAssertEqual(controller.recordKeyMode, .openMuesli, "no runtime status yet, so the app must be opened")
    }

    /// Matrix row: suggestions while recording or transcribing.
    func testSuggestionsStopWhileADictationRuns() throws {
        before = "I will see you tomorrow at the offi"
        controller.typing.hostDidChange(traits: FakeTraits())
        XCTAssertFalse(controller.typing.state.suggestions.isEmpty, "the real checker should complete \"offi\"")
        let suggestion = try XCTUnwrap(controller.typing.state.suggestions.first)

        try startListening()
        XCTAssertEqual(controller.typing.state.suggestions, [])
        controller.typing.accept(suggestion)
        XCTAssertEqual(before, "I will see you tomorrow at the offi", "a suggestion cannot edit while dictating")
    }

    func testTheGlobeKeyCallsTheInputModeSwitch() {
        controller.switchInputMode()
        XCTAssertEqual(switches, 1)
    }

    // MARK: Typing through the controller

    func testTypingRetiresAnUndoEditButLeavesTheStatusAlone() throws {
        controller.typing.perform(.character("a"))
        XCTAssertEqual(inserted, ["a"])
        let status = controller.statusText
        controller.typing.perform(.backspace)
        XCTAssertEqual(deletes, 1)
        XCTAssertEqual(controller.statusText, status, "typing must not rewrite the dictation status text")
        XCTAssertFalse(controller.canUndoRewrite)
    }

    func testBackspaceAtTheStartOfTheFieldDoesNotCrash() {
        controller.typing.perform(.backspace)
        controller.typing.perform(.backspace)
        XCTAssertEqual(deletes, 2)
    }

    func testTappingASuggestionReplacesThePartialWordThroughTheController() throws {
        before = "I will see you tomorrow at the offi"
        controller.typing.hostDidChange(traits: FakeTraits())
        let suggestion = try XCTUnwrap(controller.typing.state.suggestions.first { $0.kind == .completion })
        controller.typing.accept(suggestion)
        XCTAssertEqual(before, "I will see you tomorrow at the \(suggestion.text) ")
        XCTAssertEqual(deletes, 4)
    }

    // MARK: Traits

    /// Matrix row: secure fields. iOS forces the system keyboard, but late traits must not crash or read text.
    func testASecureFieldNeverShowsSuggestions() {
        before = "hunter"
        let traits = FakeTraits()
        traits.isSecureTextEntry = true
        controller.typing.hostDidChange(traits: traits)
        XCTAssertEqual(controller.typing.state.suggestions, [])
    }

    func testTraitMappingCoversEveryReturnKeyAndKeyboardType() {
        let returnKeys: [UIReturnKeyType] = [
            .default, .go, .google, .join, .next, .route, .search, .send, .yahoo, .done, .emergencyCall, .continue,
        ]
        XCTAssertEqual(
            returnKeys.map { TypingTraits.returnKey($0) },
            [.default, .go, .google, .join, .next, .route, .search, .send, .yahoo, .done, .emergencyCall, .continue]
        )
        XCTAssertEqual(TypingTraits.variant(.emailAddress), .email)
        XCTAssertEqual(TypingTraits.variant(.URL), .url)
        XCTAssertEqual(TypingTraits.variant(.webSearch), .url)
        for numeric in [UIKeyboardType.phonePad, .numberPad, .decimalPad, .numbersAndPunctuation] {
            XCTAssertEqual(TypingTraits.variant(numeric), .numeric)
        }
        XCTAssertEqual(TypingTraits.variant(.default), .standard)
        XCTAssertEqual(TypingTraits.variant(nil), .standard)
        XCTAssertEqual(TypingTraits.autocapitalization(.some(.none)), TypingAutocapitalization.none)
        XCTAssertEqual(TypingTraits.autocapitalization(.words), .words)
        XCTAssertEqual(TypingTraits.autocapitalization(.allCharacters), .allCharacters)
        XCTAssertEqual(TypingTraits.autocapitalization(nil), .sentences)
        XCTAssertEqual(TypingTraits.appearance(.dark), .dark)
        XCTAssertEqual(TypingTraits.appearance(.light), .light)
        XCTAssertEqual(TypingTraits.appearance(.default), .unspecified)
    }

    func testTraitsFromAFieldThatTurnedAutocorrectOff() {
        let traits = FakeTraits()
        traits.autocorrectionType = .no
        XCTAssertTrue(TypingTraits(traits).suggestionsDisabled)
        XCTAssertFalse(TypingTraits(FakeTraits()).suggestionsDisabled)
    }

    // MARK: The real UITextChecker

    func testTheRealCheckerCompletesCorrectsAndSkipsUnsupportedLanguages() {
        let checker = UITextCheckerAdapter()
        XCTAssertTrue(checker.availableLanguages.contains { $0.hasPrefix("en") })
        XCTAssertTrue(checker.isMisspelled("teh", language: "en_US"))
        XCTAssertFalse(checker.isMisspelled("the", language: "en_US"))
        XCTAssertTrue(checker.guesses(forWord: "teh", language: "en_US").contains("the"))
        XCTAssertTrue(checker.completions(forPartial: "offi", language: "en_US").contains("office"))
        XCTAssertNil(TypingLanguageResolver.resolve(candidates: ["xx-YY"], available: checker.availableLanguages))
    }

    /// Simulator figures, not a device ceiling: the cost of the first checker and of one lookup. Run with
    /// MUESLI_MEASURE_CHECKER=1 to print them.
    func testMeasureCheckerCost() throws {
        guard ProcessInfo.processInfo.environment["MUESLI_MEASURE_CHECKER"] != nil
                || FileManager.default.fileExists(atPath: "/tmp/muesli-measure-checker") else {
            throw XCTSkip("set MUESLI_MEASURE_CHECKER=1 to measure")
        }
        func footprint() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            _ = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return Double(info.phys_footprint) / 1_048_576
        }
        let base = footprint()
        let clock = ContinuousClock()
        var checker: UITextCheckerAdapter?
        let create = clock.measure { checker = UITextCheckerAdapter() }
        let first = clock.measure { _ = checker?.completions(forPartial: "offi", language: "en_US") }
        let afterFirst = footprint()
        let warm = clock.measure { for word in ["hel", "tomor", "mee", "calend", "sche"] { _ = checker?.completions(forPartial: word, language: "en_US") } }
        let guess = clock.measure { _ = checker?.guesses(forWord: "teh", language: "en_US") }
        let afterAll = footprint()
        print("MEASURE checker create=\(create) firstCompletions=\(first) fiveWarmCompletions=\(warm) guesses=\(guess)")
        print("MEASURE footprintMB base=\(base) afterFirstLookup=\(afterFirst) afterWarm=\(afterAll)")
        checker = nil
    }

    // MARK: Autocorrect (phase 2), through the controller and the real UITextChecker

    private func typeKeys(_ text: String) {
        for character in text {
            switch character {
            case " ": controller.typing.perform(.space)
            case "\n": controller.typing.perform(.returnKey)
            default: controller.typing.perform(.character(String(character)))
            }
        }
    }

    // Matrix row M1: the real checker, wired through the controller, fixes a typo on space.
    func testTypingATypoAndSpaceCorrectsItWithTheRealChecker() {
        typeKeys("I think teh ")
        XCTAssertEqual(before, "I think the ")
    }

    // M2: one backspace takes it back, and the same word is left alone afterwards.
    func testBackspaceUndoesTheCorrectionAndTheWordIsNotCorrectedAgain() {
        typeKeys("I think teh ")
        controller.typing.perform(.backspace)
        XCTAssertEqual(before, "I think teh ")
        controller.typing.perform(.backspace)
        typeKeys(" and teh ")
        XCTAssertEqual(before, "I think teh and teh ")
    }

    // M3: Autocorrect off in Settings.
    func testTheSettingOffInTheSharedStoreStopsAutocorrect() throws {
        try store.saveKeyboardTypingSettings(KeyboardTypingSettings(autocorrect: false))
        controller.loadTypingSettings()
        typeKeys("I think teh ")
        XCTAssertEqual(before, "I think teh ")
        try store.saveKeyboardTypingSettings(KeyboardTypingSettings(autocorrect: true))
        controller.loadTypingSettings()
        typeKeys("and teh ")
        XCTAssertEqual(before, "I think teh and the ")
    }

    // M4: nothing published, or the store unreadable (Full Access off): on.
    func testWithNoPublishedSettingAutocorrectIsOn() {
        controller.loadTypingSettings()
        typeKeys("I think teh ")
        XCTAssertEqual(before, "I think the ")
    }

    // M5: text Muesli inserted is never corrected; typing after it is.
    func testDictatedTextIsNeverCorrectedButTypingAfterItIs() throws {
        controller.insertDictatedText("I said recieve")
        typeKeys(" ")
        XCTAssertEqual(before, "I said recieve ")
        typeKeys("teh ")
        XCTAssertEqual(before, "I said recieve the ")
    }

    // M6: the lexicon from Full Access reaches the autocorrector (a text replacement).
    func testTheLexiconReachesTheAutocorrector() {
        controller.typing.setLexicon([TypingLexiconEntry(userInput: "omw", documentText: "On my way!")])
        typeKeys("ok omw ")
        XCTAssertEqual(before, "ok On my way! ")
    }

    // M7: email and URL fields.
    func testAnEmailFieldIsNeverCorrected() {
        let traits = FakeTraits()
        traits.keyboardType = .emailAddress
        controller.typing.hostDidChange(traits: traits)
        typeKeys("teh ")
        XCTAssertEqual(before, "teh ")
    }

    // M8: the strip shows the quoted original right after a correction.
    func testTheStripOffersTheOriginalAfterACorrection() {
        typeKeys("I think teh ")
        XCTAssertEqual(controller.typing.state.suggestions.first?.kind, .original)
        XCTAssertEqual(controller.typing.state.suggestions.first?.text, "teh")
    }

    // M9: with Autocorrect off a typo stays, and the strip offers the real checker's alternatives for it.
    func testAfterASpaceTheStripOffersTheRealCheckersAlternativesForATypo() throws {
        try store.saveKeyboardTypingSettings(KeyboardTypingSettings(autocorrect: false))
        controller.loadTypingSettings()
        typeKeys("I think teh ")
        let corrections = controller.typing.state.suggestions
        XCTAssertTrue(corrections.contains { $0.text == "the" && $0.kind == .correction }, "\(corrections)")
        controller.typing.accept(try XCTUnwrap(corrections.first { $0.text == "the" }))
        XCTAssertEqual(before, "I think the ")
        controller.typing.perform(.backspace)
        XCTAssertEqual(before, "I think teh ")
    }

    // M10: a correct word leaves the strip empty after its space.
    func testAfterASpaceACorrectWordLeavesTheStripEmpty() {
        typeKeys("Hey is just gets stuck ")
        XCTAssertEqual(controller.typing.state.suggestions, [])
    }

    func testTouchPlaneCapturesBottomMarginBelowSpaceAndPassesThroughDictateSurface() {
        let rowHeight = CGFloat(TypingMetrics.keyHeight + TypingMetrics.rowSpacing)
        let plane = KeyboardTouchPlaneView(frame: CGRect(x: 0, y: 0, width: 393, height: 4 * rowHeight))
        var active = true
        plane.isActiveProvider = { active }
        plane.rowsProvider = {
            TypingLayout.rows(page: .letters, uppercase: false, traits: TypingTraits(), showsGlobe: true)
        }

        // Bottom margin slightly below Spacebar still hits the touch plane (direct UIKit sibling, no SwiftUI clip).
        let belowSpace = CGPoint(x: 200, y: plane.bounds.height + 12)
        XCTAssertTrue(plane.point(inside: belowSpace, with: nil))
        XCTAssertTrue(plane.hitTest(belowSpace, with: nil) === plane)

        // Globe and Record keys pass straight through to SwiftUI/UIKit controls underneath.
        let globePoint = CGPoint(x: 393 * 0.16, y: plane.bounds.height - 20)
        XCTAssertNil(plane.hitTest(globePoint, with: nil))
        let recordPoint = CGPoint(x: 393 * 0.25, y: plane.bounds.height - 20)
        XCTAssertNil(plane.hitTest(recordPoint, with: nil))

        // On the Dictate surface, the touch plane passes every hit through.
        active = false
        XCTAssertNil(plane.hitTest(CGPoint(x: 200, y: plane.bounds.height - 20), with: nil))
    }

    // MARK: Multi-Touch Plane & Key Bashing

    private final class SyntheticTouch: UITouch {
        var syntheticPoint: CGPoint
        var syntheticTimestamp: TimeInterval
        var syntheticPhase: UITouch.Phase
        weak var syntheticView: UIView?

        init(point: CGPoint, timestamp: TimeInterval, phase: UITouch.Phase = .began, view: UIView? = nil) {
            self.syntheticPoint = point
            self.syntheticTimestamp = timestamp
            self.syntheticPhase = phase
            self.syntheticView = view
            super.init()
        }

        override func location(in view: UIView?) -> CGPoint { syntheticPoint }
        override var timestamp: TimeInterval { syntheticTimestamp }
        override var phase: UITouch.Phase { syntheticPhase }
        override var view: UIView? { syntheticView }
    }

    private final class SyntheticEvent: UIEvent {
        var syntheticTouches: Set<UITouch>
        init(touches: Set<UITouch>) {
            self.syntheticTouches = touches
            super.init()
        }
        override var allTouches: Set<UITouch>? { syntheticTouches }
    }

    private func makeTouchPlaneHarness() -> (
        plane: KeyboardTouchPlaneView,
        recognizer: KeyboardTouchGestureRecognizer,
        rows: [[TypingKey]],
        actions: () -> [TypingKeyAction]
    ) {
        let rowHeight = CGFloat(TypingMetrics.keyHeight + TypingMetrics.rowSpacing)
        let plane = KeyboardTouchPlaneView(frame: CGRect(x: 0, y: 0, width: 393, height: 4 * rowHeight))
        var shift: TypingShiftState = .off
        var page: TypingPage = .letters
        var recorded: [TypingKeyAction] = []
        let buildRows: @MainActor () -> [[TypingKey]] = {
            TypingLayout.rows(
                page: page,
                uppercase: shift != .off,
                traits: TypingTraits(),
                showsGlobe: true
            )
        }
        plane.isActiveProvider = { true }
        plane.rowsProvider = buildRows
        plane.isSwipeEnabledProvider = { page == .letters }
        plane.onAction = { action, _ in
            recorded.append(action)
            switch action {
            case .shift:
                shift = (shift == .off) ? .once : .off
            case .switchPage(let next):
                page = next
            case .character:
                if shift == .once { shift = .off }
            case .space:
                if page != .letters { page = .letters }
            default:
                break
            }
        }
        let recognizer = plane.gestureRecognizers!.compactMap { $0 as? KeyboardTouchGestureRecognizer }.first!
        return (plane, recognizer, buildRows(), { recorded })
    }

    private func keyCenter(for action: TypingKeyAction, in plane: KeyboardTouchPlaneView, rows: [[TypingKey]]) -> CGPoint {
        for (rowIndex, row) in rows.enumerated() {
            for (index, key) in row.enumerated() where key.action == action {
                let rect = TypingKeyPlaneGeometry.cellRect(row: rowIndex, index: index, in: plane.bounds.size, rows: rows)
                return CGPoint(x: rect.midX, y: rect.midY)
            }
        }
        XCTFail("Key \(action) not found")
        return .zero
    }

    /// Regression test for the Build 44 `pruneStaleTouches()` bug: when finger 1 lifts (`phase == .ended`) and
    /// finger 2 lands (`phase == .began`) in the same UIKit `UIEvent`, `touchesBegan` runs BEFORE `touchesEnded`
    /// and MUST NOT drop finger 1's keystroke.
    func testSameFrameLiftAndLandDoesNotDropLiftingKey() {
        let (plane, recognizer, rows, actions) = makeTouchPlaneHarness()
        let fPoint = keyCenter(for: .character("f"), in: plane, rows: rows)
        let jPoint = keyCenter(for: .character("j"), in: plane, rows: rows)

        let t1 = SyntheticTouch(point: fPoint, timestamp: 1.000, phase: .began, view: plane)
        recognizer.touchesBegan([t1], with: SyntheticEvent(touches: [t1]))
        XCTAssertEqual(recognizer.state, .began)

        // Same UIEvent: t1 is ALREADY .ended while t2 is .began; UIKit dispatches touchesBegan first.
        t1.syntheticPhase = .ended
        t1.syntheticTimestamp = 1.040
        let t2 = SyntheticTouch(point: jPoint, timestamp: 1.040, phase: .began, view: plane)
        let sharedEvent = SyntheticEvent(touches: [t1, t2])
        recognizer.touchesBegan([t2], with: sharedEvent)
        XCTAssertEqual(recognizer.state, .changed)
        recognizer.touchesEnded([t1], with: sharedEvent)
        XCTAssertTrue(plane.hasActiveTouches, "t2 is still down")
        XCTAssertEqual(recognizer.state, .changed, "recognizer must not end while t2 is still active")

        t2.syntheticPhase = .ended
        t2.syntheticTimestamp = 1.080
        recognizer.touchesEnded([t2], with: SyntheticEvent(touches: [t2]))
        XCTAssertFalse(plane.hasActiveTouches)
        XCTAssertEqual(recognizer.state, .ended)

        XCTAssertEqual(actions(), [.character("f"), .character("j")])
    }

    /// Simulates rapid 2-, 3-, and 4-finger key bashing with overlapping holds, simultaneous touch-downs,
    /// same-frame lift+land pairs, and interleaved spaces: every single keystroke must land in exact order.
    func testRapidMultiFingerKeyBashingDropsZeroKeys() {
        let (plane, recognizer, rows, actions) = makeTouchPlaneHarness()
        let sequence: [TypingKeyAction] = [
            .character("a"), .character("l"), .character("s"), .character("k"), .space,
            .character("d"), .character("j"), .character("f"), .character("h"), .space,
            .character("q"), .character("p"), .character("w"), .character("o"), .space,
            .character("e"), .character("i"), .character("r"), .character("u"), .space,
            .character("t"), .character("y"), .character("g"), .character("v"), .space,
            .character("c"), .character("m"), .character("x"), .character("n"), .space,
            .character("z"), .character("b"), .character("a"), .character("s"), .character("d"),
            .character("f"), .character("j"), .character("k"), .character("l"), .space,
        ]

        var live: [SyntheticTouch] = []
        var time: TimeInterval = 10.0

        // 1. 4-finger rolling bash (up to 3 fingers held down simultaneously while a 4th lands and oldest lifts).
        for (idx, action) in sequence.enumerated() {
            time += 0.018
            let pt = keyCenter(for: action, in: plane, rows: rows)
            let incoming = SyntheticTouch(point: pt, timestamp: time, phase: .began, view: plane)

            // Every 3rd key, lift the oldest finger in the exact same UIEvent as the new touch-down.
            var liftedInSameFrame: SyntheticTouch?
            if idx % 3 == 2, !live.isEmpty {
                let oldest = live.removeFirst()
                oldest.syntheticPhase = .ended
                oldest.syntheticTimestamp = time
                liftedInSameFrame = oldest
            }

            live.append(incoming)
            let eventTouches: Set<UITouch> = Set(live + (liftedInSameFrame.map { [$0] } ?? []))
            let event = SyntheticEvent(touches: eventTouches)

            recognizer.touchesBegan([incoming], with: event)
            if let lifted = liftedInSameFrame {
                recognizer.touchesEnded([lifted], with: event)
            }

            // Cap concurrent resting fingers at 4 by lifting oldest between presses.
            if live.count >= 4 {
                time += 0.008
                let oldest = live.removeFirst()
                oldest.syntheticPhase = .ended
                oldest.syntheticTimestamp = time
                recognizer.touchesEnded([oldest], with: SyntheticEvent(touches: Set(live + [oldest])))
            }
        }

        // Lift all remaining fingers in scrambled reverse order.
        for remaining in live.reversed() {
            time += 0.012
            remaining.syntheticPhase = .ended
            remaining.syntheticTimestamp = time
            live.removeAll { $0 === remaining }
            recognizer.touchesEnded([remaining], with: SyntheticEvent(touches: Set(live + [remaining])))
        }

        XCTAssertFalse(plane.hasActiveTouches)
        XCTAssertEqual(actions(), sequence)
    }

    func testSimultaneousShiftAndLetterChordDoesNotEmitPhantomKeyOnDrift() {
        let (plane, recognizer, rows, actions) = makeTouchPlaneHarness()
        let shiftPoint = keyCenter(for: .shift, in: plane, rows: rows)
        let aPoint = keyCenter(for: .character("a"), in: plane, rows: rows)
        let zPoint = keyCenter(for: .character("z"), in: plane, rows: rows)

        let shiftTouch = SyntheticTouch(point: shiftPoint, timestamp: 2.000, phase: .began, view: plane)
        recognizer.touchesBegan([shiftTouch], with: SyntheticEvent(touches: [shiftTouch]))

        let aTouch = SyntheticTouch(point: aPoint, timestamp: 2.025, phase: .began, view: plane)
        recognizer.touchesBegan([aTouch], with: SyntheticEvent(touches: [shiftTouch, aTouch]))

        // Thumb holding Shift drifts slightly onto Z while chording A.
        shiftTouch.syntheticPoint = zPoint
        shiftTouch.syntheticPhase = .moved
        shiftTouch.syntheticTimestamp = 2.040
        recognizer.touchesMoved([shiftTouch], with: SyntheticEvent(touches: [shiftTouch, aTouch]))

        aTouch.syntheticPhase = .ended
        aTouch.syntheticTimestamp = 2.055
        recognizer.touchesEnded([aTouch], with: SyntheticEvent(touches: [shiftTouch, aTouch]))

        shiftTouch.syntheticPhase = .ended
        shiftTouch.syntheticTimestamp = 2.075
        recognizer.touchesEnded([shiftTouch], with: SyntheticEvent(touches: [shiftTouch]))

        XCTAssertEqual(actions(), [.shift, .character("A")])
    }

    func testTouchPlaneConfiguresMultiTouchAncestorsAndRecognizer() {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.isMultipleTouchEnabled = false
        let container = UIView(frame: window.bounds)
        container.isMultipleTouchEnabled = false
        container.isExclusiveTouch = true
        window.addSubview(container)

        let (plane, recognizer, _, _) = makeTouchPlaneHarness()
        container.addSubview(plane)

        XCTAssertTrue(plane.isMultipleTouchEnabled)
        XCTAssertFalse(plane.isExclusiveTouch)
        XCTAssertEqual(plane.editingInteractionConfiguration, .none)
        XCTAssertTrue(container.isMultipleTouchEnabled)
        XCTAssertFalse(container.isExclusiveTouch)
        XCTAssertTrue(window.isMultipleTouchEnabled)
        XCTAssertFalse(window.isExclusiveTouch)
        XCTAssertFalse(recognizer.delaysTouchesBegan)
        XCTAssertFalse(recognizer.delaysTouchesEnded)
        XCTAssertFalse(recognizer.cancelsTouchesInView)
    }
}
