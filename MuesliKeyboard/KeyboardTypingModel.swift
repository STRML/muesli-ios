import Foundation
import Observation
import UIKit

/// The host field as the typing engine reads and edits it. Reads come from the text document proxy; edits go
/// through the controller so typing keeps retiring an Undo edit and the inserted-count bookkeeping.
@MainActor
final class KeyboardTypingDocument: TypingDocument {
    var beforeReader: @MainActor () -> String? = { nil }
    var afterReader: @MainActor () -> String? = { nil }
    var identifierReader: @MainActor () -> UUID? = { nil }
    var selectionReader: @MainActor () -> String? = { nil }
    var inserter: @MainActor (String) -> Void = { _ in }
    var backspacer: @MainActor () -> Void = {}

    var contextBefore: String? { beforeReader() }
    var contextAfter: String? { afterReader() }
    var documentIdentifier: UUID? { identifierReader() }
    var selectedText: String? { selectionReader() }
    func insert(_ text: String) { inserter(text) }
    func deleteBackward() { backspacer() }
}

@MainActor
private final class TypingLanguageSource {
    var documentLanguage: String?
    private let preferred = Locale.preferredLanguages

    var candidates: [String] {
        guard let documentLanguage else { return preferred }
        return [documentLanguage] + preferred
    }
}

@MainActor
private final class AutocorrectSwitch {
    var isOn = true
}

/// The subset of `TypingState` that affects the 4 key rows. Observed separately from `suggestions` so typing
/// letters never invalidates or re-diffs the 30+ key views when only the suggestion strip updates.
struct TypingKeyGridState: Sendable, Equatable {
    var page: TypingPage = .letters
    var shift: TypingShiftState = .off
    var variant: TypingKeyboardVariant = .standard
    var returnKey: TypingReturnKey = .default
    var autocapitalization: TypingAutocapitalization = .sentences
    var isReturnEnabled = true

    var isUppercase: Bool { shift != .off || autocapitalization == .allCharacters }

    init(state: TypingState = TypingState()) {
        page = state.page
        shift = state.shift
        variant = state.traits.variant
        returnKey = state.traits.returnKey
        autocapitalization = state.traits.autocapitalization
        isReturnEnabled = state.isReturnEnabled
    }
}

/// What the Type page shows and does. A thin Observable shell over `TypingEngine`, which holds the logic.
@MainActor
@Observable
final class KeyboardTypingModel {
    private(set) var state = TypingState()
    private(set) var keyGridState = TypingKeyGridState()
    private(set) var suggestions: [TypingSuggestion] = []
    private(set) var autoAcceptSuggestionID: String?
    /// Our globe key, shown only when `needsInputModeSwitchKey` says the system draws none. Hidden until the
    /// view controller has read it.
    private(set) var showsGlobe = false
    /// The view controller's `needsInputModeSwitchKey`, read once the view is in a window and again when it can
    /// change. Returns whether the globe appeared or went away.
    @discardableResult
    func setNeedsInputModeSwitchKey(_ value: Bool?) -> Bool {
        let shown = TypingGlobeKey.isShown(needsInputModeSwitchKey: value)
        guard shown != showsGlobe else { return false }
        showsGlobe = shown
        return true
    }
    /// The Autocorrect switch in Settings, as the shared store last said. On until told otherwise.
    var autocorrectEnabled: Bool {
        get { autocorrectSwitch.isOn }
        set { autocorrectSwitch.isOn = newValue }
    }

    @ObservationIgnored let document = KeyboardTypingDocument()
    @ObservationIgnored private let builder: TypingSuggestionBuilder
    @ObservationIgnored private let autocorrector: TypingAutocorrector
    @ObservationIgnored private let spatialModel: TypingSpatialModel
    @ObservationIgnored private let personalLM: TypingPersonalLM
    @ObservationIgnored private(set) var engine: TypingEngine!
    @ObservationIgnored private var hasRequestedLexicon = false
    @ObservationIgnored private let languageSource = TypingLanguageSource()
    @ObservationIgnored private let autocorrectSwitch = AutocorrectSwitch()
    @ObservationIgnored private let swipeDecoder = TypingSwipeDecoder.shared

    init(
        learnedWords: TypingLearnedWordsStoring = TypingLearnedWordsDefaults(),
        spatialProfile: TypingSpatialProfileStoring = TypingSpatialProfileDefaults(),
        personalLMStore: TypingPersonalLMStoring = TypingPersonalLMDefaults()
    ) {
        let languages = languageSource
        let autocorrectSwitch = autocorrectSwitch
        let spatial = TypingSpatialModel(store: spatialProfile)
        let lm = TypingPersonalLM(store: personalLMStore)
        self.spatialModel = spatial
        self.personalLM = lm
        builder = TypingSuggestionBuilder(
            makeChecker: { UITextCheckerAdapter() },
            languageCandidates: { languages.candidates },
            personalLM: lm
        )
        let builder = builder
        // Why a word was left alone goes to the diagnostics log: reasons, lengths and flags, never the text.
        let diagnostics = TypingAutocorrectDiagnostics { KeyboardDiagnosticsLog.record($0, $1) }
        let engine = TypingEngine(
            document: document,
            suggestionSource: builder,
            now: { ProcessInfo.processInfo.systemUptime }
        )
        autocorrector = TypingAutocorrector(
            checker: { builder.currentChecker() },
            languageCandidates: { languages.candidates },
            traits: { [weak engine] in engine?.state.traits ?? TypingTraits() },
            isEnabled: { autocorrectSwitch.isOn },
            ignoreWord: { builder.ignore($0) },
            // The keyboard's own defaults: they outlive a launch and need no Full Access.
            learnedWords: learnedWords,
            learnWord: { UITextChecker.learnWord($0) },
            diagnostics: diagnostics,
            spatialModel: spatial,
            personalLM: lm
        )
        engine.completionHandler = autocorrector
        engine.diagnostics = diagnostics
        engine.onChange = { [weak self] next in
            guard let self else { return }
            self.state = next
            let nextGrid = TypingKeyGridState(state: next)
            if self.keyGridState != nextGrid { self.keyGridState = nextGrid }
            if self.suggestions != next.suggestions { self.suggestions = next.suggestions }
            if self.autoAcceptSuggestionID != next.autoAcceptSuggestionID {
                self.autoAcceptSuggestionID = next.autoAcceptSuggestionID
            }
        }
        // A correction landing is the one edit worth feeling: a soft tap confirms the word changed under the thumb.
        engine.onCorrectionApplied = { MuesliHaptics.dictationLiveCorrected() }
        self.engine = engine
        state = engine.state
        keyGridState = TypingKeyGridState(state: engine.state)
        suggestions = engine.state.suggestions
        autoAcceptSuggestionID = engine.state.autoAcceptSuggestionID
    }

    /// The document's input mode when the host exposes one (the keyboard's own language, in practice), then the
    /// user's preferred languages. A language the checker has no dictionary for gives an empty strip.
    func setDocumentLanguage(_ language: String?) {
        languageSource.documentLanguage = language
    }

    /// Re-read the host's traits and refresh the engine. Called when the keyboard appears and whenever the host's
    /// text or selection changes, because traits can arrive late or change when focus moves to another field.
    func hostDidChange(traits: UITextInputTraits) {
        engine.apply(traits: TypingTraits(traits))
    }

    /// Contacts and the user's text replacements. Apple documents this as available to every custom keyboard,
    /// Full Access or not; if it returns nothing the strip simply has no lexicon entries.
    func loadLexicon(from controller: UIInputViewController) {
        guard !hasRequestedLexicon else { return }
        hasRequestedLexicon = true
        // UIKit does not say which queue calls this back. `@Sendable` keeps the closure from inheriting this
        // type's main-actor isolation, which Swift 6 would enforce at runtime with a trap on any other queue.
        controller.requestSupplementaryLexicon { @Sendable [weak self] lexicon in
            let entries = lexicon.entries.map {
                TypingLexiconEntry(userInput: $0.userInput, documentText: $0.documentText)
            }
            Task { @MainActor in
                self?.setLexicon(entries)
            }
        }
    }

    /// The strip gets a capped copy; the autocorrector keeps every entry so no contact is ever "corrected".
    func setLexicon(_ entries: [TypingLexiconEntry]) {
        builder.setLexicon(entries)
        autocorrector.setLexicon(entries)
        swipeDecoder.setCustomWords(entries.map(\.documentText))
        engine.documentDidChange()
    }

    /// Drop the checker and lexicon when the keyboard goes away or memory is tight.
    func releaseMemory() {
        builder.documentDidChange()
        builder.setLexicon([])
        autocorrector.setLexicon([])
        hasRequestedLexicon = false
    }

    // MARK: Taps from the key views

    func perform(_ action: TypingKeyAction, at touch: TypingTouchPoint? = nil) {
        switch action {
        case .character(let text):
            // Sync letter case to live shift state so two-thumb rollover right after Shift/autocap
            // never inherits stale uppercase `rows` before SwiftUI's next frame runs `updateUIView`.
            let normalized: String
            if touch != nil, engine.state.page == .letters, text.count == 1, text.first?.isLetter == true {
                normalized = engine.state.isUppercase ? text.uppercased() : text.lowercased()
            } else {
                normalized = text
            }
            engine.type(normalized, at: touch)
        case .space: engine.tapSpace()
        case .returnKey: engine.tapReturn()
        case .backspace: engine.tapBackspace()
        case .shift: engine.tapShift()
        case .switchPage(let page): engine.switchPage(page)
        case .globe, .record, .spacer: break
        }
    }

    /// Feeds committed Muesli voice dictations into the personal LM so spoken vocabulary & phrases immediately
    /// improve typing autocorrect and swipe decoding.
    func ingestDictatedText(_ text: String) {
        personalLM.ingestDictatedText(text)
    }

    /// Flushes any batched spatial-offset or personal-LM updates to disk (e.g. when the keyboard dismisses).
    func flushAdaptiveState() {
        spatialModel.flush()
        personalLM.flush()
    }

    func accept(_ suggestion: TypingSuggestion) {
        engine.accept(suggestion)
    }

    /// Live dynamic invisible hit-target resolution combining personalized thumb offsets + prefix bias.
    func resolveSpatialLetter(at touch: TypingTouchPoint, staticLetter: Character) -> Character {
        spatialModel.resolveLetter(
            at: touch,
            staticLetter: staticLetter,
            partialPrefix: engine.currentTypedWord
        )
    }

    /// Returns true if a swipe word was decoded and inserted; false lets the touch plane fall back to a tap.
    @discardableResult
    func performSwipe(_ points: [TypingSwipePoint]) -> Bool {
        let candidates = swipeDecoder.decode(points: points, limit: 3)
        guard !candidates.isEmpty else { return false }
        MuesliHaptics.play(.suggestion)
        engine.insertSwipedWord(candidates)
        return true
    }

    func setSuggestionsSuspended(_ suspended: Bool) {
        engine.setSuggestionsSuspended(suspended)
    }
}
