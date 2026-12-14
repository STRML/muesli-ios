import Foundation

/// The host text field, as the engine sees it. The keyboard wraps `UITextDocumentProxy`; tests use a fake.
@MainActor
protocol TypingDocument: AnyObject {
    var contextBefore: String? { get }
    var contextAfter: String? { get }
    var documentIdentifier: UUID? { get }
    /// The selected text, if any. A typed space replaces a selection, so nothing is corrected then.
    var selectedText: String? { get }
    func insert(_ text: String)
    func deleteBackward()
}

enum TypingBoundary: Sendable, Equatable {
    case space
    case punctuation(String)
    case returnKey

    /// The kind of boundary for the diagnostics log: never the mark itself.
    var name: String {
        switch self {
        case .space: "space"
        case .punctuation: "punctuation"
        case .returnKey: "return"
        }
    }
}

/// A word just ended: the word, what ended it, and the document it is in. Autocorrect decides on it.
struct TypingWordCompletedEvent: Sendable, Equatable {
    let word: String
    let boundary: TypingBoundary
    let contextBefore: String?
    let documentIdentifier: UUID?
    /// Normalized 2D touch coordinates (`0...10 × 0...3`) for each letter in `word`, when available.
    let touches: [TypingTouchPoint?]

    init(
        word: String,
        boundary: TypingBoundary,
        contextBefore: String?,
        documentIdentifier: UUID?,
        touches: [TypingTouchPoint?] = []
    ) {
        self.word = word
        self.boundary = boundary
        self.contextBefore = contextBefore
        self.documentIdentifier = documentIdentifier
        self.touches = touches
    }
}

@MainActor
protocol TypingWordCompletionHandling: AnyObject {
    /// Return a plan to replace the word before the boundary is typed, or nil to leave it alone. A plan that
    /// carries `undo` is taken back by the next backspace.
    func wordCompleted(_ event: TypingWordCompletedEvent) -> TypingEditPlan?
    /// Read-only preview of what Space will replace `word` with, so the strip's highlighted pill matches Space.
    func previewCorrection(forPartial word: String, contextBefore: String?, touches: [TypingTouchPoint?]) -> String?
    /// The user took a replacement back (backspace, or a tap on the original in the strip).
    func replacementWasRejected(_ undo: TypingReplacementUndo)
    /// The user explicitly accepted a suggested replacement or completion from the strip.
    func suggestionWasAccepted(typed: String, chosen: String, contextBefore: String?)
    /// A word was inserted via swipe gesture (feeds personal LM & bigrams).
    func swipedWordInserted(_ word: String, contextBefore: String?)
    /// False when the handler would not look at a word right now (the setting is off, or the field forbids
    /// it), so the engine does not report a word it could not have corrected. Defaults to true.
    var isCorrecting: Bool { get }
}

extension TypingWordCompletionHandling {
    var isCorrecting: Bool { true }
    func previewCorrection(forPartial word: String, contextBefore: String?, touches: [TypingTouchPoint?]) -> String? { nil }
    func replacementWasRejected(_ undo: TypingReplacementUndo) {}
    func suggestionWasAccepted(typed: String, chosen: String, contextBefore: String?) {}
    func swipedWordInserted(_ word: String, contextBefore: String?) {}
}

struct TypingState: Sendable, Equatable {
    var page: TypingPage = .letters
    var shift: TypingShiftState = .off
    var traits = TypingTraits()
    var suggestions: [TypingSuggestion] = []
    /// The `TypingSuggestion.id` that pressing Space will automatically accept right now, or nil when Space will
    /// keep the typed word as-is.
    var autoAcceptSuggestionID: String?
    /// Dimmed, never disabled: a host that hides its text from us must still be able to send.
    var isReturnEnabled = true

    /// What the letter keys show: shifted, caps-locked, or a field that wants every character capitalized.
    var isUppercase: Bool { shift != .off || traits.autocapitalization == .allCharacters }
}

/// Turns key taps into edits on the host document and keeps the shift state, page and suggestion strip current.
/// It reads the document only through `TypingDocument`, never reads a secure field, and reports each finished
/// word to `completionHandler`, which is where autocorrect runs.
@MainActor
final class TypingEngine {
    private let document: TypingDocument
    private let suggestionSource: TypingSuggestionSource
    private let now: @MainActor () -> TimeInterval

    private(set) var state = TypingState()
    /// What `onChange` last heard. `state` is edited in place before a refresh, so change detection compares
    /// against this, not against `state`.
    private var published = TypingState()
    var onChange: (@MainActor (TypingState) -> Void)?
    var completionHandler: TypingWordCompletionHandling?
    /// A finished word was replaced (autocorrect, a shortcut, or a tapped alternative). The keyboard confirms it
    /// with a soft haptic; the engine itself stays UIKit-free.
    var onCorrectionApplied: (@MainActor () -> Void)?
    /// Where autocorrect declines that happen here (a proxy that disagrees, a field that forbids it) are noted.
    var diagnostics: TypingAutocorrectDiagnostics?

    /// Maximum gap between two space taps to convert the trailing space into `". "`.
    static let doubleSpacePeriodWindow: TimeInterval = 0.50

    private var machine = TypingShiftMachine()
    private var hasAppliedTraits = false
    private var suggestionsSuspended = false
    private var pendingUndo: TypingReplacementUndo?
    /// The text after the cursor when the correction was made; the undo is only valid while it still matches.
    private var undoContextAfter = ""
    /// The letters currently being typed in the active word (for live spatial hit-target bias).
    var currentTypedWord: String { typedWord }

    /// The letters typed through `type` since the last boundary. A finished word is only reported when it is
    /// exactly this, so text Muesli inserted (a dictation), text pasted, a word the cursor was merely placed
    /// after, and a keystroke the proxy has not shown yet are never corrected.
    private var typedWord = ""
    /// Normalized 2D touch samples matching each character in `typedWord`, for continuous spatial scoring.
    private var typedWordTouches: [TypingTouchPoint?] = []
    /// The host's `contextBefore` right before the first letter of `typedWord` was typed, so delayed host echoes
    /// from earlier keystrokes during fast typing never wipe `typedWord`.
    private var typedWordStartContext: String?
    /// How many characters of `typedWord` the host has already echoed back.
    private var typedWordSyncedLength = 0
    /// Timestamp and eligibility of the last single space tap, for the double-space period shortcut.
    private var lastSpaceAt: TimeInterval?
    private var canDoubleSpacePeriod = false
    private var lastAutocapKey: AutocapKey?
    private var knownDocumentID: UUID?
    private var hasReadDocumentIdentity = false
    private struct NotedGate: Equatable {
        let traits: TypingTraits
        let documentIdentifier: UUID?
    }
    private var lastNotedGate: NotedGate?
    private var snapshot: SuggestionSnapshot?
    /// The word the user finished by typing a space, punctuation or return, until the next keystroke or edit
    /// changes the context. The strip offers alternatives for it while the cursor is still right after it.
    private var completedWord: CompletedWord?
    /// The word just inserted by a swipe gesture: one backspace deletes the whole swiped word (and any
    /// auto-prepended space), and tapping an alternative in the strip swaps it in place.
    private var swipedWord: SwipedWordState?

    private struct AutocapKey: Equatable {
        let mode: TypingAutocapitalization
        let before: String
    }

    private struct CompletedWord: Equatable {
        let word: String
        /// What ended it: a space, one punctuation mark or a line break.
        let boundary: String
        var text: String { word + boundary }
    }

    private struct SwipedWordState: Equatable {
        let insertedText: String
        let leadingSpace: String
        let word: String
        let alternatives: [String]
        let contextAfter: String
    }

    private struct SuggestionSnapshot {
        enum Target {
            case partial(String)
            case completed(CompletedWord)
            case swiped(SwipedWordState)
        }

        let target: Target
        let documentIdentifier: UUID?
    }

    /// The host's text around the cursor, read once per host update and shared by the sync and the refresh.
    private struct HostContext {
        let before: String?
        let after: String?
    }

    /// Everything a refresh reads. The host echoes the same traits and context after a keystroke it already
    /// delivered; with this key the second refresh publishes nothing and asks the suggestion source nothing.
    private struct RefreshKey: Equatable {
        let before: String?
        let after: String?
        let page: TypingPage
        let traits: TypingTraits
        let shift: TypingShiftState
        let pendingUndo: TypingReplacementUndo?
        let completedWord: CompletedWord?
        let swipedWord: SwipedWordState?
        /// Only read while a finished word's alternatives are in play; a selection silences them.
        let hasSelection: Bool?
        let suggestionsSuspended: Bool
        let documentIdentifier: UUID?
        let sourceGeneration: UInt64
        let isCorrecting: Bool
        let typedWord: String
    }

    private var lastRefreshKey: RefreshKey?

    init(
        document: TypingDocument,
        suggestionSource: TypingSuggestionSource,
        now: @escaping @MainActor () -> TimeInterval
    ) {
        self.document = document
        self.suggestionSource = suggestionSource
        self.now = now
    }

    // MARK: Inputs from the host

    /// Traits are re-read whenever the host's text changes, and can arrive late; this is safe to call at any time.
    func apply(traits: TypingTraits) {
        let changed = !hasAppliedTraits || state.traits != traits
        let variantChanged = !hasAppliedTraits || state.traits.variant != traits.variant
        hasAppliedTraits = true
        state.traits = traits
        if variantChanged { state.page = traits.initialPage }
        // The host echoes the same traits after every keystroke; only a real change re-evaluates auto-capitalize.
        if changed {
            lastAutocapKey = nil
            noteTraitsGate(traits)
        }
        noteDocumentIdentity()
        let context = readHostContext()
        syncWithHost(context)
        refresh(context)
    }

    /// The host's text or selection changed (the user moved the cursor, a dictation was inserted, a paste).
    func documentDidChange() {
        lastRefreshKey = nil
        noteDocumentIdentity()
        let context = readHostContext()
        syncWithHost(context)
        refresh(context)
    }

    /// Nil in a secure field, where the engine must not read the host at all.
    private func readHostContext() -> HostContext? {
        guard !state.traits.isSecure else { return nil }
        return HostContext(before: document.contextBefore, after: document.contextAfter)
    }

    /// While a dictation owns the strip, no suggestion is computed or tappable.
    func setSuggestionsSuspended(_ suspended: Bool) {
        suggestionsSuspended = suspended
        if suspended {
            pendingUndo = nil
            swipedWord = nil
        }
        refresh()
    }

    /// Muesli itself put text in the field (a dictation, a rewrite, an Undo edit). Nothing typed before it is
    /// a pending correction, and nothing in it is ever corrected.
    func noteExternalInsertion() {
        pendingUndo = nil
        completedWord = nil
        swipedWord = nil
        resetTypedWord()
        clearDoubleSpacePeriod()
        refresh()
    }

    // MARK: Key taps

    func type(_ text: String, at touch: TypingTouchPoint? = nil) {
        pendingUndo = nil
        completedWord = nil
        swipedWord = nil
        clearDoubleSpacePeriod()
        if let character = text.first, text.count == 1, TypingWordExtractor.endsWord(character) {
            rememberCompletedWord(boundary: text)
            completeWord(boundary: .punctuation(text))
            resetTypedWord()
        } else if text.count == 1 {
            if typedWord.isEmpty, !state.traits.isSecure {
                // Reuse the last observed host context so starting a word costs zero extra proxy reads.
                typedWordStartContext = lastRefreshKey?.before ?? ""
                typedWordSyncedLength = 0
            }
            typedWord += text
            typedWordTouches.append(touch)
        } else {
            resetTypedWord()
        }
        document.insert(text)
        machine.didInsertCharacter()
        refresh()
    }

    func tapSpace() {
        let timestamp = now()
        swipedWord = nil
        if shouldInsertDoubleSpacePeriod(at: timestamp) {
            pendingUndo = nil
            completedWord = nil
            swipedWord = nil
            resetTypedWord()
            clearDoubleSpacePeriod()
            document.deleteBackward()
            document.insert(". ")
            machine.didInsertCharacter()
            returnToLettersAfterSpaceIfNeeded()
            refresh()
            return
        }
        pendingUndo = nil
        let isSecure = state.traits.isSecure
        let hasSelection = !(document.selectedText ?? "").isEmpty
        let beforeSpace = isSecure ? nil : document.contextBefore
        let afterSpace = isSecure ? nil : document.contextAfter
        rememberCompletedWord(boundary: " ")
        let appliedInsert = completeWord(
            boundary: .space,
            hasSelection: hasSelection,
            before: beforeSpace,
            after: afterSpace
        )
        let eligibleForPeriod = !isSecure
            && state.traits.variant == .standard
            && !suggestionsSuspended
            && !hasSelection
            && Self.characterAllowsDoubleSpacePeriod(
                before: appliedInsert.flatMap { $0.isEmpty ? nil : $0 } ?? beforeSpace,
                fallbackWord: typedWord
            )
        resetTypedWord()
        document.insert(" ")
        machine.didInsertCharacter()
        returnToLettersAfterSpaceIfNeeded()
        if eligibleForPeriod {
            canDoubleSpacePeriod = true
            lastSpaceAt = timestamp
        } else {
            clearDoubleSpacePeriod()
        }
        refresh()
    }

    /// Native iOS behavior: hitting Space on the numbers or symbols page returns to letters automatically
    /// (except in numeric-only fields whose home page is numbers).
    private func returnToLettersAfterSpaceIfNeeded() {
        guard state.page != .letters, state.traits.variant != .numeric else { return }
        state.page = .letters
        lastAutocapKey = nil
    }

    func tapReturn() {
        pendingUndo = nil
        swipedWord = nil
        clearDoubleSpacePeriod()
        rememberCompletedWord(boundary: "\n")
        completeWord(boundary: .returnKey)
        resetTypedWord()
        document.insert("\n")
        machine.didInsertCharacter()
        refresh()
    }

    func tapBackspace() {
        clearDoubleSpacePeriod()
        let hasSelection = !(document.selectedText ?? "").isEmpty
        if let undo = pendingUndo, !hasSelection, isUndoLive(undo) {
            restore(undo)
            refresh()
            return
        }
        if let swiped = swipedWord,
           !hasSelection,
           !state.traits.isSecure,
           document.contextBefore?.hasSuffix(swiped.insertedText) == true,
           (document.contextAfter ?? "") == swiped.contextAfter {
            swipedWord = nil
            pendingUndo = nil
            completedWord = nil
            resetTypedWord()
            for _ in 0..<swiped.insertedText.count { document.deleteBackward() }
            refresh()
            return
        }
        pendingUndo = nil
        completedWord = nil
        swipedWord = nil
        if hasSelection {
            resetTypedWord()
        } else if !typedWord.isEmpty {
            typedWord.removeLast()
            if !typedWordTouches.isEmpty { typedWordTouches.removeLast() }
            typedWordSyncedLength = min(typedWordSyncedLength, typedWord.count)
            if typedWord.isEmpty { typedWordStartContext = nil }
        }
        // Always forwarded, even when the context looks empty: some hosts never show their text to a keyboard.
        document.deleteBackward()
        refresh()
    }

    func tapShift() {
        guard state.traits.autocapitalization != .allCharacters else { return }
        machine.tapShift(at: now())
        refresh()
    }

    func switchPage(_ page: TypingPage) {
        pendingUndo = nil
        swipedWord = nil
        clearDoubleSpacePeriod()
        state.page = page
        lastAutocapKey = nil
        refresh()
    }

    /// Inserts the top decoded swipe word with native auto-spacing, shift casing, one-tap whole-word
    /// backspace undo, and strip alternatives.
    func insertSwipedWord(_ rawCandidates: [String]) {
        guard let first = rawCandidates.first, !first.isEmpty else { return }
        pendingUndo = nil
        completedWord = nil
        swipedWord = nil
        resetTypedWord()
        clearDoubleSpacePeriod()

        let cased = rawCandidates.map { applyActiveCasing(to: $0) }
        let primary = cased[0]
        let before = state.traits.isSecure ? nil : document.contextBefore
        let after = state.traits.isSecure ? nil : document.contextAfter
        let hasSelection = !(document.selectedText ?? "").isEmpty
        let leadingSpace: String
        if !state.traits.isSecure, !hasSelection, let last = before?.last, Self.needsLeadingSpaceBeforeSwipe(after: last) {
            leadingSpace = " "
        } else {
            leadingSpace = ""
        }
        let inserted = leadingSpace + primary
        document.insert(inserted)
        machine.didInsertCharacter()

        if !state.traits.isSecure {
            completionHandler?.swipedWordInserted(primary, contextBefore: before)
            let alternatives = Array(cased.dropFirst().prefix(2))
            swipedWord = SwipedWordState(
                insertedText: inserted,
                leadingSpace: leadingSpace,
                word: primary,
                alternatives: alternatives,
                contextAfter: after ?? ""
            )
        }
        refresh()
    }

    /// Replace the partial word with a tapped suggestion, only if the document is still exactly what the
    /// suggestion was computed for.
    @discardableResult
    func accept(_ suggestion: TypingSuggestion) -> Bool {
        if suggestion.kind == .original { return acceptOriginal(suggestion) }
        guard !suggestionsSuspended, state.traits.allowsSuggestions,
              let snapshot, state.suggestions.contains(suggestion),
              snapshot.documentIdentifier == document.documentIdentifier
        else { return false }
        switch snapshot.target {
        case .partial(let partial): return acceptCompletion(suggestion, partial: partial)
        case .completed(let completed): return acceptCorrection(suggestion, for: completed)
        case .swiped(let swiped): return acceptSwipedAlternative(suggestion, for: swiped)
        }
    }

    private func acceptSwipedAlternative(_ suggestion: TypingSuggestion, for swiped: SwipedWordState) -> Bool {
        if suggestion.text == swiped.word {
            swipedWord = nil
            refresh()
            return true
        }
        let before = document.contextBefore
        let plan = TypingEditPlan(
            deleteCount: swiped.word.count,
            insertText: suggestion.text,
            expectedSuffix: swiped.word,
            undo: nil
        )
        guard (document.selectedText ?? "").isEmpty,
              plan.isApplicable(toContextBefore: before),
              (document.contextAfter ?? "") == swiped.contextAfter
        else {
            swipedWord = nil
            refresh()
            return false
        }
        pendingUndo = nil
        completedWord = nil
        resetTypedWord()
        clearDoubleSpacePeriod()
        apply(plan)
        let remaining = ([swiped.word] + swiped.alternatives).filter { $0 != suggestion.text }
        swipedWord = SwipedWordState(
            insertedText: swiped.leadingSpace + suggestion.text,
            leadingSpace: swiped.leadingSpace,
            word: suggestion.text,
            alternatives: Array(remaining.prefix(2)),
            contextAfter: swiped.contextAfter
        )
        onCorrectionApplied?()
        refresh()
        return true
    }

    private func acceptCompletion(_ suggestion: TypingSuggestion, partial: String) -> Bool {
        let before = document.contextBefore
        let after = document.contextAfter
        guard case .partial(let current) = TypingWordExtractor.word(before: before, after: after),
              current == partial
        else {
            refresh()
            return false
        }
        let plan = TypingEditPlan.replaceWord(partial: current, with: suggestion.text, contextAfter: after)
        guard plan.isApplicable(toContextBefore: before) else {
            refresh()
            return false
        }
        pendingUndo = nil
        completedWord = nil
        resetTypedWord()
        clearDoubleSpacePeriod()
        apply(plan)
        if suggestion.kind == .correction || suggestion.kind == .completion {
            completionHandler?.suggestionWasAccepted(typed: current, chosen: suggestion.text, contextBefore: before)
        }
        refresh()
        return true
    }

    /// An alternative for the word just finished: swap it in, keep the space or punctuation after it, and make it
    /// the same one-backspace undo an autocorrect is.
    private func acceptCorrection(_ suggestion: TypingSuggestion, for completed: CompletedWord) -> Bool {
        let before = document.contextBefore
        let replacement = suggestion.text + completed.boundary
        let plan = TypingEditPlan(
            deleteCount: completed.text.count,
            insertText: replacement,
            expectedSuffix: completed.text,
            undo: TypingReplacementUndo(
                replacedText: completed.text, insertedText: replacement, originalWord: completed.word
            )
        )
        guard (document.selectedText ?? "").isEmpty, plan.isApplicable(toContextBefore: before) else {
            refresh()
            return false
        }
        undoContextAfter = document.contextAfter ?? ""
        completedWord = nil
        resetTypedWord()
        clearDoubleSpacePeriod()
        apply(plan)
        pendingUndo = plan.undo
        completionHandler?.suggestionWasAccepted(typed: completed.word, chosen: suggestion.text, contextBefore: before)
        onCorrectionApplied?()
        refresh()
        return true
    }

    /// The quoted original in the strip, right after a correction: puts back what the user typed, the same as a
    /// backspace would, only if the document still ends with the correction.
    private func acceptOriginal(_ suggestion: TypingSuggestion) -> Bool {
        guard !suggestionsSuspended, state.traits.allowsSuggestions,
              let undo = pendingUndo, undo.originalWord == suggestion.text, isUndoLive(undo)
        else {
            refresh()
            return false
        }
        restore(undo)
        refresh()
        return true
    }

    // MARK: Internals

    private func restore(_ undo: TypingReplacementUndo) {
        pendingUndo = nil
        // The user insisted on the word as typed; the strip does not argue.
        completedWord = nil
        resetTypedWord()
        clearDoubleSpacePeriod()
        for _ in 0..<undo.insertedText.count { document.deleteBackward() }
        document.insert(undo.replacedText)
        completionHandler?.replacementWasRejected(undo)
    }

    private func resetTypedWord() {
        typedWord = ""
        typedWordTouches.removeAll(keepingCapacity: true)
        typedWordStartContext = nil
        typedWordSyncedLength = 0
    }

    private func touchesForWord(_ word: String) -> [TypingTouchPoint?] {
        guard typedWordTouches.count == typedWord.count, !word.isEmpty else { return [] }
        let leadingTrimmed = typedWord.count - word.count
        guard leadingTrimmed >= 0, leadingTrimmed + word.count <= typedWordTouches.count else { return [] }
        return Array(typedWordTouches[leadingTrimmed..<(leadingTrimmed + word.count)])
    }

    private func clearDoubleSpacePeriod() {
        canDoubleSpacePeriod = false
        lastSpaceAt = nil
    }

    private static let periodEligibleClosers: Set<Character> = [
        ")", "]", "}", "\"", "'", "\u{201D}", "\u{2019}", "\u{00BB}"
    ]

    private static let swipeSpaceAfterMarks: Set<Character> = [
        ".", ",", "!", "?", ";", ":", ")", "]", "}", "\"", "\u{201D}", "\u{00BB}"
    ]

    private static func needsLeadingSpaceBeforeSwipe(after character: Character) -> Bool {
        character.isLetter || character.isNumber || swipeSpaceAfterMarks.contains(character)
    }

    private func applyActiveCasing(to word: String) -> String {
        if state.shift == .locked || state.traits.autocapitalization == .allCharacters {
            return word.uppercased()
        }
        if state.shift == .once, let first = word.first {
            return first.uppercased() + word.dropFirst()
        }
        return word
    }

    private static func isPeriodEligibleCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || periodEligibleClosers.contains(character)
    }

    private static func characterAllowsDoubleSpacePeriod(before: String?, fallbackWord: String) -> Bool {
        if let last = before?.last {
            return isPeriodEligibleCharacter(last)
        }
        if let last = fallbackWord.last {
            return isPeriodEligibleCharacter(last)
        }
        return false
    }

    private func shouldInsertDoubleSpacePeriod(at timestamp: TimeInterval) -> Bool {
        guard canDoubleSpacePeriod,
              let last = lastSpaceAt,
              timestamp - last <= Self.doubleSpacePeriodWindow,
              !state.traits.isSecure,
              state.traits.variant == .standard,
              !suggestionsSuspended,
              (document.selectedText ?? "").isEmpty,
              let before = document.contextBefore,
              before.hasSuffix(" "),
              before.count >= 2
        else { return false }
        let preceding = before[before.index(before.endIndex, offsetBy: -2)]
        return Self.isPeriodEligibleCharacter(preceding)
    }

    /// The correction is still the last thing in the document, with the same text after the cursor. Anything
    /// else (the cursor moved, the host changed the text, the proxy has not caught up) retires the undo, which
    /// errs on the side of a plain backspace.
    private func isUndoLive(_ undo: TypingReplacementUndo) -> Bool {
        isUndoLive(undo, before: document.contextBefore, after: document.contextAfter)
    }

    private func isUndoLive(_ undo: TypingReplacementUndo, before: String?, after: String?) -> Bool {
        guard before?.hasSuffix(undo.insertedText) == true else { return false }
        return (after ?? "") == undoContextAfter
    }

    /// Called when the host reports a change. The shadow of what was typed has to agree with the proxy, and a
    /// pending undo has to still be where it was. The context was read once and is shared with the refresh.
    private func syncWithHost(_ context: HostContext?) {
        guard let context else {
            // A secure field is never read.
            resetTypedWord()
            clearDoubleSpacePeriod()
            completedWord = nil
            swipedWord = nil
            pendingUndo = nil
            return
        }
        let expected = TypingWordExtractor.withoutLeadingJoiners(typedWord)
        let currentWord = TypingWordExtractor.word(before: context.before, after: context.after)
        if case .partial(let word) = currentWord {
            if word == expected {
                typedWordSyncedLength = expected.count
            } else if !expected.isEmpty,
                      expected.hasPrefix(word),
                      word.count >= typedWordSyncedLength,
                      contextMatchesTypedWordPrefix(before: context.before, prefix: word) {
                // Delayed cross-process host echo catching up to fast keystrokes: keep `typedWord`.
                typedWordSyncedLength = word.count
            } else {
                resetTypedWord()
            }
        } else if !expected.isEmpty,
                  case .none = currentWord,
                  typedWordSyncedLength == 0,
                  let start = typedWordStartContext,
                  (context.before ?? "") == start {
            // Delayed echo from just before the first letter of this word arrived: keep `typedWord`.
        } else {
            resetTypedWord()
        }
        if canDoubleSpacePeriod, context.before?.hasSuffix(" ") != true {
            clearDoubleSpacePeriod()
        }
        if let swiped = swipedWord,
           context.before?.hasSuffix(swiped.insertedText) != true || (context.after ?? "") != swiped.contextAfter {
            swipedWord = nil
        }
        if let undo = pendingUndo, !isUndoLive(undo, before: context.before, after: context.after) {
            pendingUndo = nil
        }
    }

    private func contextMatchesTypedWordPrefix(before: String?, prefix: String) -> Bool {
        guard let start = typedWordStartContext else { return true }
        let rawBefore = before ?? ""
        guard rawBefore.count >= prefix.count else { return false }
        let leading = String(rawBefore.dropLast(prefix.count))
        return leading == start
    }

    private func apply(_ plan: TypingEditPlan) {
        for _ in 0..<plan.deleteCount { document.deleteBackward() }
        if !plan.insertText.isEmpty { document.insert(plan.insertText) }
    }

    /// Reports the word that ends at the cursor, and applies the handler's replacement if it is still valid.
    @discardableResult
    private func completeWord(
        boundary: TypingBoundary,
        hasSelection: Bool? = nil,
        before providedBefore: String?? = nil,
        after providedAfter: String?? = nil
    ) -> String? {
        let selectionActive = hasSelection ?? !(document.selectedText ?? "").isEmpty
        guard let completionHandler, state.traits.allowsSuggestions, !suggestionsSuspended, !selectionActive
        else { return nil }
        let before = providedBefore ?? document.contextBefore
        let after = providedAfter ?? document.contextAfter
        // Only a word typed here, and seen by the proxy exactly as typed.
        guard case .partial(let word) = TypingWordExtractor.word(before: before, after: after), word == TypingWordExtractor.withoutLeadingJoiners(typedWord) else {
            noteProxyMismatch(boundary: boundary)
            return nil
        }
        let event = TypingWordCompletedEvent(
            word: word,
            boundary: boundary,
            contextBefore: before,
            documentIdentifier: document.documentIdentifier,
            touches: touchesForWord(word)
        )
        guard let plan = completionHandler.wordCompleted(event),
              plan.isApplicable(toContextBefore: document.contextBefore)
        else { return nil }
        undoContextAfter = after ?? ""
        apply(plan)
        pendingUndo = plan.undo
        if plan.undo != nil { onCorrectionApplied?() }
        return plan.insertText
    }

    /// A word was typed here and the proxy does not end with it, so autocorrect cannot act. Nothing typed
    /// (a second space, punctuation after punctuation) is not a mismatch.
    private func noteProxyMismatch(boundary: TypingBoundary) {
        let typed = TypingWordExtractor.withoutLeadingJoiners(typedWord)
        guard let diagnostics, !typed.isEmpty, completionHandler?.isCorrecting == true else { return }
        diagnostics.note(TypingAutocorrectDiagnostic(
            reason: .proxyMismatch, boundary: boundary.name,
            wordLength: typed.count, completionsEmpty: nil, traits: state.traits
        ))
    }

    /// Autocorrect is off for this field. Noted once per field and per change of its traits, not per keystroke:
    /// a second call for the same traits in the same document (the host echoing them, or the traits and the
    /// document changing in one update) is skipped.
    private func noteTraitsGate(_ traits: TypingTraits) {
        guard let diagnostics else { return }
        guard !traits.allowsSuggestions || traits.variant != .standard else {
            lastNotedGate = nil
            return
        }
        let gate = NotedGate(traits: traits, documentIdentifier: document.documentIdentifier)
        guard gate != lastNotedGate else { return }
        lastNotedGate = gate
        diagnostics.note(TypingAutocorrectDiagnostic(
            reason: .traitsGate, boundary: nil, wordLength: nil, completionsEmpty: nil, traits: traits
        ))
    }

    /// Notes the word typed here that a boundary is about to end, for the strip. Whether the document really
    /// ends with it is checked when the strip is built, so a proxy that lags only delays the alternatives.
    private func rememberCompletedWord(boundary: String) {
        completedWord = nil
        let word = TypingWordExtractor.withoutLeadingJoiners(typedWord)
        guard TypingTokenContext.isSuggestibleShape(word) else { return }
        completedWord = CompletedWord(word: word, boundary: boundary)
    }

    /// The finished word the cursor is still right after, if the strip may judge it: typed here, the whole token,
    /// and not a name in the middle of a sentence.
    private func completedWordBeforeCursor(before: String?, hasSelection: Bool) -> CompletedWord? {
        guard let completed = completedWord, !hasSelection,
              let before, before.hasSuffix(completed.text)
        else { return nil }
        let wordEnd = String(before.dropLast(completed.boundary.count))
        guard TypingTokenContext.isStandaloneWord(completed.word, contextBefore: wordEnd) else { return nil }
        if completed.word.first?.isUppercase == true,
           !TypingTokenContext.startsSentence(word: completed.word, contextBefore: wordEnd) { return nil }
        return completed
    }

    private func refresh(_ context: HostContext? = nil) {
        // A keyboard can type before its first host update; learn the document once so the first real field change
        // is recognized as one.
        if !hasReadDocumentIdentity { noteDocumentIdentity() }
        let traits = state.traits
        guard !traits.isSecure else {
            // A secure field is never read. iOS shows the system keyboard there; this only guards late traits.
            snapshot = nil
            lastRefreshKey = nil
            publish(suggestions: [], autoAcceptSuggestionID: nil, isReturnEnabled: true)
            return
        }

        let host = context ?? HostContext(before: document.contextBefore, after: document.contextAfter)
        updateAutocapitalization(before: host.before)
        let hasSelection = completedWord.map { _ in !(document.selectedText ?? "").isEmpty }
        let isCorrecting = completionHandler?.isCorrecting ?? false
        let key = RefreshKey(
            before: host.before, after: host.after, page: state.page, traits: traits,
            shift: machine.state, pendingUndo: pendingUndo, completedWord: completedWord,
            swipedWord: swipedWord,
            hasSelection: hasSelection, suggestionsSuspended: suggestionsSuspended,
            documentIdentifier: knownDocumentID,
            sourceGeneration: suggestionSource.sourceGeneration,
            isCorrecting: isCorrecting,
            typedWord: typedWord
        )
        // The host echoes the context it already gave us after a keystroke; the strip is current already.
        guard key != lastRefreshKey else { return }
        lastRefreshKey = key

        var suggestions: [TypingSuggestion] = []
        var autoAcceptID: String?
        snapshot = nil
        if traits.allowsSuggestions, !suggestionsSuspended, let undo = pendingUndo {
            // Right after a correction there is no partial word; the strip offers the original, in quotes.
            suggestions = [TypingSuggestion(text: undo.originalWord, kind: .original)]
        } else if traits.allowsSuggestions, !suggestionsSuspended,
                  let swiped = swipedWord,
                  !swiped.alternatives.isEmpty,
                  host.before?.hasSuffix(swiped.insertedText) == true,
                  (host.after ?? "") == swiped.contextAfter {
            suggestions = ([swiped.word] + swiped.alternatives).prefix(3).enumerated().map { index, text in
                TypingSuggestion(text: text, kind: index == 0 ? .completion : .correction)
            }
            snapshot = SuggestionSnapshot(target: .swiped(swiped), documentIdentifier: document.documentIdentifier)
        } else if traits.allowsSuggestions, !suggestionsSuspended {
            let word = TypingWordExtractor.word(before: host.before, after: host.after)
            if case .partial(let partial) = word {
                suggestions = suggestionSource.suggestions(forPartial: partial)
                if !suggestions.isEmpty,
                   isCorrecting,
                   partial == TypingWordExtractor.withoutLeadingJoiners(typedWord),
                   let predicted = completionHandler?.previewCorrection(
                       forPartial: partial,
                       contextBefore: host.before,
                       touches: touchesForWord(partial)
                   ) {
                    let merged = Self.applyingAutoAccept(predicted, to: suggestions, partial: partial)
                    suggestions = merged.suggestions
                    autoAcceptID = merged.autoAcceptID
                }
                snapshot = SuggestionSnapshot(target: .partial(partial), documentIdentifier: document.documentIdentifier)
            } else if let completed = completedWordBeforeCursor(before: host.before, hasSelection: hasSelection == true) {
                suggestions = suggestionSource.corrections(forCompletedWord: completed.word)
                if !suggestions.isEmpty {
                    snapshot = SuggestionSnapshot(target: .completed(completed), documentIdentifier: document.documentIdentifier)
                }
            }
        }
        publish(
            suggestions: suggestions,
            autoAcceptSuggestionID: autoAcceptID,
            isReturnEnabled: returnIsEnabled(before: host.before, after: host.after)
        )
    }

    /// Ensures the exact Space-bar correction appears in the strip alongside `"partial"` verbatim and returns its id.
    private static func applyingAutoAccept(
        _ predicted: String,
        to suggestions: [TypingSuggestion],
        partial: String
    ) -> (suggestions: [TypingSuggestion], autoAcceptID: String) {
        let predictedLower = predicted.lowercased()
        let verbatim = suggestions.first(where: { $0.kind == .verbatim })
            ?? TypingSuggestion(text: partial, kind: .verbatim)
        let primary: TypingSuggestion
        if let existing = suggestions.first(where: { $0.kind != .verbatim && $0.text == predicted }) {
            primary = existing
        } else if let existing = suggestions.first(where: { $0.kind != .verbatim && $0.text.lowercased() == predictedLower }) {
            primary = TypingSuggestion(text: predicted, kind: existing.kind)
        } else {
            primary = TypingSuggestion(text: predicted, kind: .correction)
        }
        let others = suggestions.filter {
            $0.kind != .verbatim && $0.text.lowercased() != predictedLower
        }
        var arranged: [TypingSuggestion] = [verbatim, primary]
        if let third = others.first {
            arranged.append(third)
        }
        return (arranged, primary.id)
    }

    private func noteDocumentIdentity() {
        hasReadDocumentIdentity = true
        let identifier = document.documentIdentifier
        if let known = knownDocumentID, known != identifier {
            suggestionSource.documentDidChange()
            pendingUndo = nil
            completedWord = nil
            swipedWord = nil
            resetTypedWord()
            clearDoubleSpacePeriod()
            lastAutocapKey = nil
            noteTraitsGate(state.traits)
        }
        knownDocumentID = identifier
    }

    /// Only when the text before the cursor (or the field's mode) changed, so a shift the user cancelled is not
    /// re-armed by the host echoing the same text back.
    private func updateAutocapitalization(before: String?) {
        let mode = state.traits.autocapitalization
        let key = AutocapKey(mode: mode, before: before ?? "")
        guard key != lastAutocapKey else { return }
        lastAutocapKey = key
        guard mode != .allCharacters else { return }
        machine.autoCapitalize(TypingAutocapitalizationPolicy.capitalizesNext(mode: mode, before: before))
    }

    private func returnIsEnabled(before: String?, after: String?) -> Bool {
        guard state.traits.enablesReturnKeyAutomatically else { return true }
        if let before, !before.isEmpty { return true }
        return !(after ?? "").isEmpty
    }

    private func publish(suggestions: [TypingSuggestion], autoAcceptSuggestionID: String?, isReturnEnabled: Bool) {
        var next = state
        next.shift = machine.state
        next.suggestions = suggestions
        next.autoAcceptSuggestionID = autoAcceptSuggestionID
        next.isReturnEnabled = isReturnEnabled
        state = next
        guard next != published else { return }
        published = next
        onChange?(next)
    }
}
