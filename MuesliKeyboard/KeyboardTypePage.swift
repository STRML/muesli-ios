import SwiftUI

/// The typing page: the strip on top (suggestions, or the dictation status while one runs, with Cancel while one
/// runs and Quill at its ends) and four rows of keys. Holding the Record key for three seconds opens the Dictate
/// page. Everything it shows about dictation is read from the controller.
struct KeyboardTypePage: View {
    /// The keys' tap areas run to the screen edge; their painted faces are inset by `KeyboardTypeKey.faceInset`.
    static let sideBleed: CGFloat = 5

    @Bindable var controller: KeyboardController

    private var typing: KeyboardTypingModel { controller.typing }
    private var isActive: Bool { controller.showsActiveWaveform }

    var body: some View {
        VStack(spacing: CGFloat(TypingMetrics.stripGap)) {
            strip
                .frame(height: CGFloat(TypingMetrics.stripHeight))
                .padding(.horizontal, Self.sideBleed)
            keyRows
        }
    }

    // MARK: Strip

    private var stripKind: TypingStripContent {
        TypingStripContent.resolve(
            isDictationActive: isActive,
            canUndoRewrite: controller.canUndoRewrite,
            suggestions: typing.state.suggestions
        )
    }

    private var strip: some View {
        HStack(spacing: 6) {
            if isActive {
                cancelSlot
                    .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
            } else if stripKind.offersSettingsAndStart, let settingsURL = controller.settingsURL {
                settingsSlot(settingsURL)
                    .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
            }
            stripContent
                .frame(maxWidth: .infinity)
                .frame(height: CGFloat(TypingMetrics.stripHeight))
            trailingSlot
                .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
        }
    }

    /// Settings, at the strip's left while it has nothing to suggest.
    private func settingsSlot(_ url: URL) -> some View {
        Link(destination: url) {
            stripGlyph(Image(systemName: "gearshape").font(.system(size: 18, weight: .regular)), tint: MuesliTheme.textSecondary)
        }
        .buttonStyle(KeyboardPressStyle())
        .accessibilityLabel("Muesli settings")
        .accessibilityIdentifier("keyboard.settings")
    }

    /// Start, in the middle of an empty strip. It is the Record key's twin and does what the key does.
    private var startPill: some View {
        KeyboardPrimaryActionControl(controller: controller) {
            HStack(spacing: 7) {
                Image(systemName: controller.primaryButtonIcon)
                    .font(.system(size: 13, weight: .semibold))
                Text("Start")
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(controller.isPrimaryButtonDisabled ? MuesliTheme.textTertiary : Color.white)
            .padding(.horizontal, 18)
            .frame(minHeight: 30)
            .keyboardPrimarySurface(muted: controller.isPrimaryButtonDisabled)
            .contentShape(Capsule())
        }
        .accessibilityLabel("Start dictation")
        .accessibilityIdentifier("keyboard.startPill")
    }

    /// Cancel, in the slot it has on the Dictate page. Only while a dictation runs; otherwise the strip starts at
    /// the left edge.
    private var cancelSlot: some View {
        Button(action: controller.cancelActiveDictation) {
            stripGlyph(Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)), tint: MuesliTheme.textPrimary)
        }
        .buttonStyle(KeyboardPressStyle())
        .opacity(controller.canCancelActiveDictation ? 1 : 0.4)
        .disabled(!controller.canCancelActiveDictation)
        .accessibilityLabel("Cancel recording")
        .accessibilityIdentifier("keyboard.cancel")
    }

    /// Quill. While a dictation runs it only reports the mode, as it does on the Dictate page.
    @ViewBuilder
    private var trailingSlot: some View {
        if isActive {
            let editing = controller.activeRewrite != nil
            stripGlyph(quillImage, tint: editing ? .white : MuesliTheme.textTertiary)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(editing ? MuesliTheme.accent : Color.clear)
                )
                .opacity(editing ? 1 : 0.55)
                .allowsHitTesting(false)
                .accessibilityLabel(editing ? "Editing by voice" : "Quill unavailable while dictating")
        } else {
            Button {
                controller.startRewrite()
            } label: {
                stripGlyph(quillImage, tint: controller.canRewrite ? MuesliTheme.accent : MuesliTheme.textTertiary)
            }
            .buttonStyle(KeyboardPressStyle())
            .accessibilityLabel("Quill")
            .accessibilityHint("Say what to change in the selected text, or the text before the cursor")
            .accessibilityIdentifier("keyboard.quill")
        }
    }

    private var quillImage: some View {
        Image("QuillIcon").resizable().scaledToFit().frame(width: 22, height: 22)
    }

    private func stripGlyph(_ glyph: some View, tint: Color) -> some View {
        glyph
            .foregroundStyle(tint)
            .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var stripContent: some View {
        switch stripKind {
        case .dictationStatus:
            KeyboardDictationStatusView(controller: controller)
        case .undoEdit:
            KeyboardUndoEditButton(controller: controller).clipped()
        case .suggestions(let suggestions):
            KeyboardSuggestionStrip(suggestions: suggestions) { typing.accept($0) }.clipped()
        case .empty:
            if controller.readinessPresentation.needsAttention {
                KeyboardReadinessBadge(controller: controller)
            } else {
                startPill
            }
        }
    }

    // MARK: Keys

    private var keyRows: some View {
        let state = typing.state
        let rows = TypingLayout.rows(
            page: state.page,
            uppercase: state.isUppercase,
            traits: state.traits,
            showsGlobe: typing.showsGlobe
        )
        let rowHeight = CGFloat(TypingMetrics.keyHeight + TypingMetrics.rowSpacing)
        return VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                TypingKeyRow(keys: row) { key in
                    KeyboardTypeKey(key: key, controller: controller)
                }
                .frame(height: rowHeight)
            }
        }
        // Each row is a full row plus a gap tall so no tap lands between keys; the first and last overhang the
        // strip gap and bottom inset by half a gap.
        .frame(height: CGFloat(TypingMetrics.rowCount) * CGFloat(TypingMetrics.keyHeight)
               + CGFloat(TypingMetrics.rowCount - 1) * CGFloat(TypingMetrics.rowSpacing))
    }
}

// MARK: Suggestion strip

struct KeyboardSuggestionStrip: View {
    let suggestions: [TypingSuggestion]
    let onTap: (TypingSuggestion) -> Void

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(suggestions.enumerated()), id: \.element.id) { index, suggestion in
                if index > 0 {
                    Rectangle()
                        .fill(MuesliTheme.surfaceBorder)
                        .frame(width: 1, height: 22)
                }
                let isPrimaryCorrection = isPrimaryAutocorrect(suggestion, at: index)
                Button {
                    onTap(suggestion)
                } label: {
                    Text(display(suggestion))
                        .font(.system(size: 17, weight: isPrimaryCorrection ? .semibold : (isQuoted(suggestion) ? .regular : .medium)))
                        .foregroundStyle(isQuoted(suggestion) ? MuesliTheme.textSecondary : MuesliTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background {
                            if isPrimaryCorrection {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(MuesliTheme.textPrimary.opacity(0.09))
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(suggestion.text)
                .accessibilityIdentifier("keyboard.suggestion.\(index)")
            }
        }
    }

    /// The word as typed is shown in quotes, the way the system strip marks it.
    private func display(_ suggestion: TypingSuggestion) -> String {
        isQuoted(suggestion) ? "\u{201C}\(suggestion.text)\u{201D}" : suggestion.text
    }

    /// What was typed (before a fix, or after one) is shown in quotes, as the system keyboard does.
    private func isQuoted(_ suggestion: TypingSuggestion) -> Bool {
        suggestion.kind == .verbatim || suggestion.kind == .original
    }

    /// Highlights the active autocorrect target (just like native iOS QuickType's pill) so the user sees
    /// what Space will accept.
    private func isPrimaryAutocorrect(_ suggestion: TypingSuggestion, at index: Int) -> Bool {
        guard suggestion.kind == .correction || suggestion.kind == .lexicon else { return false }
        return suggestions.firstIndex(where: { $0.kind == .correction || $0.kind == .lexicon }) == index
    }
}

// MARK: Keys

/// Lays a row's keys out in proportion to their weights.
private struct TypingKeyRowLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0, height: proposal.height ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let total = subviews.reduce(0) { $0 + $1[TypingKeyWeight.self] }
        guard total > 0 else { return }
        var x = bounds.minX
        for subview in subviews {
            let width = bounds.width * subview[TypingKeyWeight.self] / total
            subview.place(
                at: CGPoint(x: x, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: bounds.height)
            )
            x += width
        }
    }
}

private struct TypingKeyWeight: LayoutValueKey {
    static let defaultValue: Double = 1
}

private struct TypingKeyRow<Content: View>: View {
    let keys: [TypingKey]
    @ViewBuilder let content: (TypingKey) -> Content

    var body: some View {
        TypingKeyRowLayout {
            ForEach(keys) { key in
                content(key).layoutValue(key: TypingKeyWeight.self, value: key.weight)
            }
        }
    }
}

private enum TypingKeyPalette {
    static let letterFill = Color.adaptive(dark: 0x3A3F4A, light: 0xFFFFFF)
    static let specialFill = Color.adaptive(dark: 0x23272F, light: 0xD3DAE6)
    static let faceShadow = Color.adaptiveAlpha(dark: .black, darkAlpha: 0.45, light: .black, lightAlpha: 0.22)
}

/// The Record key: the primary action on a tap, and on a three-second hold the way back to the Dictate page. The
/// hold does not start a recording: the page switch removes the key from under the finger, so no tap follows, and
/// the tap handlers also check that a hold has not already acted.
private struct TypingRecordKeyControl<Label: View>: View {
    let controller: KeyboardController
    @ViewBuilder let label: () -> Label

    @State private var hold = TypingRecordHold()
    @State private var holdTimer: Task<Void, Never>?

    var body: some View {
        KeyboardPrimaryActionControl(controller: controller, isTapSuppressed: { hold.hasFired }, label: label)
            // A hold is only offered while no dictation runs: then a tap on this key means stop.
            .simultaneousGesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in pressChanged(value.location) }
                    .onEnded { _ in pressEnded() }
            )
            .onDisappear { holdTimer?.cancel() }
    }

    private func pressChanged(_ location: CGPoint) {
        guard !controller.showsActiveWaveform else { return }
        if !hold.isPressed {
            hold.begin(at: ProcessInfo.processInfo.systemUptime, x: location.x, y: location.y)
            holdTimer = Task { @MainActor in
                try? await Task.sleep(for: .seconds(TypingRecordHold.duration))
                guard !Task.isCancelled else { return }
                holdElapsed()
            }
        } else {
            hold.move(x: location.x, y: location.y)
        }
    }

    private func holdElapsed() {
        guard hold.timerFired(at: ProcessInfo.processInfo.systemUptime) else { return }
        MuesliHaptics.dictationStop()
        controller.selectedSurface = .dictate
    }

    private func pressEnded() {
        holdTimer?.cancel()
        holdTimer = nil
        // The tap handlers run on release, after this; they see `hasFired` before it is cleared.
        DispatchQueue.main.async { _ = hold.end() }
    }
}

/// A key's touch surface. The highlight and the haptic land on touch-down, and the action fires on a release that
/// stays near the key: a fast thumb that drifts a few points still types, while a deliberate slide away cancels.
/// Delete repeats from the touch-down while the finger stays put.
private enum KeyboardKeyTouch {
    /// How far the finger may drift from where it landed and still count as a tap, in points.
    /// Generous enough that rapid thumb rolling never silently drops letters.
    static let slop: CGFloat = 28
}

private struct KeyboardTypeKeyControl<Label: View>: View {
    let feedback: MuesliHaptics.KeyFeedback
    let repeats: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @State private var isDown = false
    @State private var isCancelled = false
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        label()
            .scaleEffect(isDown ? 0.96 : 1)
            .brightness(isDown ? -0.06 : 0)
            .animation(.easeOut(duration: 0.09), value: isDown)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isDown, !isCancelled {
                            isDown = true
                            MuesliHaptics.play(feedback)
                            if repeats { startRepeating() }
                        } else if isDown, !isNearStart(value) {
                            cancel()
                        }
                    }
                    .onEnded { value in
                        let fires = !isCancelled && isNearStart(value)
                        // A repeat key already acted on touch-down; only a tap that skipped the change fires here.
                        let needsReleaseTap = repeats && !isDown
                        isDown = false
                        isCancelled = false
                        stopRepeat()
                        if fires, !repeats || needsReleaseTap { action() }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
            .onDisappear { reset() }
    }

    private func isNearStart(_ value: DragGesture.Value) -> Bool {
        value.translation.width * value.translation.width + value.translation.height * value.translation.height
            <= KeyboardKeyTouch.slop * KeyboardKeyTouch.slop
    }

    /// Delete acts at once, then again after a pause and at a steady rate until release.
    private func startRepeating() {
        action()
        repeatTask = Task { @MainActor in
            try? await Task.sleep(for: KeyboardKeyRepeat.delay)
            while !Task.isCancelled {
                action()
                try? await Task.sleep(for: KeyboardKeyRepeat.interval)
            }
        }
    }

    private func cancel() {
        isDown = false
        isCancelled = true
        stopRepeat()
    }

    private func reset() {
        isDown = false
        isCancelled = false
        stopRepeat()
    }

    private func stopRepeat() {
        repeatTask?.cancel()
        repeatTask = nil
    }
}

private struct KeyboardTypeKey: View {
    static let faceInset: CGFloat = 3

    let key: TypingKey
    let controller: KeyboardController

    private var typing: KeyboardTypingModel { controller.typing }

    var body: some View {
        switch key.action {
        case .spacer:
            Color.clear
        case .record:
            TypingRecordKeyControl(controller: controller) { face(recordFace, fill: MuesliTheme.accent) }
                .accessibilityLabel(recordLabel)
                .accessibilityIdentifier("keyboard.record")
        case .backspace:
            keyControl(fill: TypingKeyPalette.specialFill, feedback: .tap, repeats: true, action: { typing.perform(.backspace) }) {
                Image(systemName: "delete.left").font(.system(size: 19, weight: .medium))
            }
            .accessibilityLabel("Delete")
        case .globe:
            face(Image(systemName: "globe").font(.system(size: 19, weight: .medium)), fill: TypingKeyPalette.specialFill)
                .overlay(KeyboardGlobeTouchOverlay(controller: controller))
        case .shift:
            keyControl(
                fill: typing.state.shift == .off ? TypingKeyPalette.specialFill : TypingKeyPalette.letterFill,
                feedback: .modifier,
                action: { typing.perform(.shift) }
            ) {
                Image(systemName: shiftSymbol).font(.system(size: 19, weight: .medium))
            }
            .accessibilityLabel("Shift")
            .accessibilityValue(shiftValue)
        case .space:
            keyControl(fill: TypingKeyPalette.letterFill, feedback: .tap, action: { typing.perform(.space) }) {
                Text("space").font(.system(size: 16))
            }
            .accessibilityLabel("Space")
        case .returnKey:
            keyControl(
                fill: key.isProminent ? MuesliTheme.accent : TypingKeyPalette.specialFill,
                feedback: .modifier,
                action: { typing.perform(.returnKey) }
            ) {
                Text(key.label).font(.system(size: 16, weight: key.isProminent ? .semibold : .regular))
            }
            .foregroundStyle(key.isProminent ? Color.white : MuesliTheme.textPrimary)
            .opacity(typing.state.isReturnEnabled ? 1 : 0.45)
            .accessibilityLabel(key.label)
        case .switchPage:
            keyControl(fill: TypingKeyPalette.specialFill, feedback: .modifier, action: { typing.perform(key.action) }) {
                Text(key.label).font(.system(size: 16))
            }
            .accessibilityLabel(key.label)
        case .character(let text):
            keyControl(
                fill: key.isSpecial ? TypingKeyPalette.specialFill : TypingKeyPalette.letterFill,
                feedback: .tap,
                action: { typing.perform(.character(text)) }
            ) {
                Text(key.label).font(.system(size: 22))
            }
            .accessibilityLabel(text)
        }
    }

    private func keyControl<Label: View>(
        fill: Color,
        feedback: MuesliHaptics.KeyFeedback,
        repeats: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) -> some View {
        KeyboardTypeKeyControl(feedback: feedback, repeats: repeats, action: action) {
            face(label(), fill: fill)
        }
    }

    /// The painted key, inset inside its tap area.
    private func face(_ content: some View, fill: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(shape.fill(fill))
            .shadow(color: TypingKeyPalette.faceShadow, radius: 0, x: 0, y: 1)
            .padding(.horizontal, Self.faceInset)
            .padding(.vertical, CGFloat(TypingMetrics.rowSpacing) / 2)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private var recordFace: some View {
        if controller.dictationPhase == .transcribing {
            ProgressView().tint(.white)
        } else {
            KeyboardReadinessSymbol(controller: controller)
                .foregroundStyle(.white)
        }
    }

    private var recordLabel: String {
        controller.showsActiveWaveform ? "Stop dictation" : controller.readinessPresentation.accessibilityLabel
    }

    private var shiftSymbol: String {
        switch typing.state.shift {
        case .off: "shift"
        case .once: "shift.fill"
        case .locked: "capslock.fill"
        }
    }

    private var shiftValue: String {
        switch typing.state.shift {
        case .off: "off"
        case .once: "on for the next letter"
        case .locked: "caps lock"
        }
    }
}
