import SwiftUI

/// The typing page: the strip on top (suggestions, or the dictation status while one runs, with Cancel while one
/// runs and Quill at its ends) and four rows of keys. Holding the Record key for three seconds opens the Dictate
/// page. Everything it shows about dictation is read from the controller.
struct KeyboardTypePage: View {
    /// Small horizontal inset for the top strip icons so they align with the outer keycap faces.
    static let sideBleed: CGFloat = 2

    @Bindable var controller: KeyboardController

    var body: some View {
        VStack(spacing: CGFloat(TypingMetrics.stripGap)) {
            KeyboardTypeStripView(controller: controller)
                .frame(height: CGFloat(TypingMetrics.stripHeight))
                .padding(.horizontal, Self.sideBleed)
            KeyboardKeyGridSection(controller: controller)
        }
    }
}

/// Isolated observation scope for the suggestion/status strip so suggestion updates on every keystroke never
/// invalidate the 4 key rows below it.
private struct KeyboardTypeStripView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let controller: KeyboardController

    private var typing: KeyboardTypingModel { controller.typing }
    private var isActive: Bool { controller.showsActiveWaveform }

    var body: some View {
        strip
    }

    // MARK: Strip

    private var stripKind: TypingStripContent {
        TypingStripContent.resolve(
            isDictationActive: isActive,
            canUndoRewrite: controller.canUndoRewrite,
            suggestions: typing.suggestions
        )
    }

    private var stripModeID: Int {
        switch stripKind {
        case .dictationStatus: 0
        case .undoEdit: 1
        case .suggestions: 2
        case .empty: 3
        }
    }

    private var strip: some View {
        HStack(spacing: 6) {
            if isActive {
                cancelSlot
                    .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
                    .transition(.opacity)
            } else if stripKind.offersSettingsAndStart, let settingsURL = controller.settingsURL {
                settingsSlot(settingsURL)
                    .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
                    .transition(.opacity)
            }
            stripContent
                .frame(maxWidth: .infinity)
                .frame(height: CGFloat(TypingMetrics.stripHeight))
            trailingSlot
                .frame(width: 40, height: CGFloat(TypingMetrics.stripHeight))
        }
        .animation(
            controller.isLaunchSettled
                ? (reduceMotion ? .easeOut(duration: 0.14) : .spring(response: 0.22, dampingFraction: 0.88))
                : nil,
            value: stripModeID
        )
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
                .transition(.opacity)
        case .undoEdit:
            KeyboardUndoEditButton(controller: controller).clipped()
                .transition(.opacity)
        case .suggestions(let suggestions):
            KeyboardSuggestionStrip(
                suggestions: suggestions,
                autoAcceptID: typing.autoAcceptSuggestionID
            ) { suggestion in
                MuesliHaptics.play(.suggestion)
                typing.accept(suggestion)
            }
            .clipped()
            .transition(.opacity)
        case .empty:
            if controller.readinessPresentation.needsAttention {
                KeyboardReadinessBadge(controller: controller)
                    .transition(.opacity)
            } else {
                startPill
                    .transition(.opacity)
            }
        }
    }

}

/// Isolated observation scope for the 4 key rows: reads only `typing.keyGridState` and `typing.showsGlobe`, so
/// typing letters never re-evaluates any key view when suggestions update.
private struct KeyboardKeyGridSection: View {
    let controller: KeyboardController

    private var typing: KeyboardTypingModel { controller.typing }

    var body: some View {
        let grid = typing.keyGridState
        let rows = TypingLayout.rows(
            page: grid.page,
            uppercase: grid.isUppercase,
            traits: TypingTraits(
                autocapitalization: grid.autocapitalization,
                returnKey: grid.returnKey,
                variant: grid.variant
            ),
            showsGlobe: typing.showsGlobe
        )
        let rowHeight = CGFloat(TypingMetrics.keyHeight + TypingMetrics.rowSpacing)
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                TypingKeyRow(keys: row) { key, isLeading, isTrailing in
                    KeyboardTypeKey(
                        key: key,
                        isLeadingEdge: isLeading,
                        isTrailingEdge: isTrailing,
                        grid: grid,
                        controller: controller
                    )
                }
                .frame(height: rowHeight)
            }
        }
        .overlay {
            KeyboardTouchPlaneOverlay(
                rows: rows,
                isSwipeEnabled: grid.page == .letters,
                resolveLetter: { touch, staticLetter in
                    typing.resolveSpatialLetter(at: touch, staticLetter: staticLetter)
                },
                onAction: { action, touch in typing.perform(action, at: touch) },
                onSwipe: { points in typing.performSwipe(points) }
            )
            .accessibilityHidden(true)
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
    var autoAcceptID: String? = nil
    let onTap: (TypingSuggestion) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var highlightNamespace

    var body: some View {
        let slots = Self.arrangedSlots(suggestions: suggestions, autoAcceptID: autoAcceptID)
        let indexByID = Dictionary(
            uniqueKeysWithValues: suggestions.enumerated().map { ($0.element.id, $0.offset) }
        )
        HStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { slotIndex in
                if slotIndex > 0 {
                    Rectangle()
                        .fill(MuesliTheme.surfaceBorder)
                        .frame(width: 1, height: 22)
                        .opacity(dividerVisible(before: slotIndex, in: slots) ? 1 : 0)
                }
                slotView(slots[slotIndex], sourceIndex: slots[slotIndex].flatMap { indexByID[$0.id] })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.20, dampingFraction: 0.86),
            value: suggestions
        )
        .animation(
            reduceMotion ? .easeOut(duration: 0.12) : .spring(response: 0.20, dampingFraction: 0.86),
            value: autoAcceptID
        )
    }

    @ViewBuilder
    private func slotView(_ suggestion: TypingSuggestion?, sourceIndex: Int?) -> some View {
        if let suggestion {
            let isAutoAccept = autoAcceptID != nil && suggestion.id == autoAcceptID
            Button {
                onTap(suggestion)
            } label: {
                ZStack {
                    if isAutoAccept {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(MuesliTheme.textPrimary.opacity(0.11))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                            .matchedGeometryEffect(id: "autoAcceptPill", in: highlightNamespace)
                    }
                    Text(display(suggestion))
                        .font(.system(
                            size: 17,
                            weight: isAutoAccept ? .semibold : (isQuoted(suggestion) ? .regular : .medium)
                        ))
                        .foregroundStyle(isQuoted(suggestion) ? MuesliTheme.textSecondary : MuesliTheme.textPrimary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .padding(.horizontal, 8)
                        .id(suggestion.id)
                        .transition(suggestionTransition)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(SuggestionSlotPressStyle())
            .accessibilityLabel(suggestion.text)
            .accessibilityIdentifier("keyboard.suggestion.\(sourceIndex ?? 0)")
        } else {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var suggestionTransition: AnyTransition {
        if reduceMotion { return .opacity }
        return .asymmetric(
            insertion: .opacity.combined(with: .scale(scale: 0.94)).combined(with: .offset(y: 2)),
            removal: .opacity.combined(with: .scale(scale: 0.96))
        )
    }

    private func dividerVisible(before slotIndex: Int, in slots: [TypingSuggestion?]) -> Bool {
        slots[slotIndex - 1] != nil || slots[slotIndex] != nil
    }

    /// Maps 1-3 suggestions onto QuickType's steady 3-column rhythm (Left / Center / Right) so the primary
    /// candidate or undo pill sits dead-center and columns never jump horizontally while typing.
    static func arrangedSlots(suggestions: [TypingSuggestion], autoAcceptID: String?) -> [TypingSuggestion?] {
        switch suggestions.count {
        case 0:
            return [nil, nil, nil]
        case 1:
            return [nil, suggestions[0], nil]
        case 2:
            if suggestions[0].kind == .verbatim {
                return [suggestions[0], suggestions[1], nil]
            }
            if suggestions[1].kind == .verbatim {
                return [suggestions[1], suggestions[0], nil]
            }
            return [nil, suggestions[0], suggestions[1]]
        default:
            let top3 = Array(suggestions.prefix(3))
            if top3[0].kind == .verbatim {
                return [top3[0], top3[1], top3[2]]
            }
            if top3[1].kind == .verbatim {
                return [top3[1], top3[0], top3[2]]
            }
            if let autoAcceptID, let autoIndex = top3.firstIndex(where: { $0.id == autoAcceptID }), autoIndex != 1 {
                var others = top3
                let primary = others.remove(at: autoIndex)
                return [others[0], primary, others[1]]
            }
            return [top3[1], top3[0], top3[2]]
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
}

/// Instant subtle wash when tapping a suggestion slot, matching iOS QuickType's crisp selection feedback.
private struct SuggestionSlotPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                if configuration.isPressed {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(MuesliTheme.textPrimary.opacity(0.14))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 3)
                }
            }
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
    @ViewBuilder let content: (TypingKey, Bool, Bool) -> Content

    var body: some View {
        let lastIndex = keys.count - 1
        TypingKeyRowLayout {
            ForEach(Array(keys.enumerated()), id: \.element.id) { index, key in
                content(key, index == 0, index == lastIndex)
                    .layoutValue(key: TypingKeyWeight.self, value: key.weight)
            }
        }
    }
}

private enum TypingKeyPalette {
    static let cornerRadius: CGFloat = 8.5

    // Option A — Native+ Sculpted Glass (Dark + Light adaptive)
    static let letterTop = Color.adaptiveAlpha(
        dark: UIColor(red: 102/255, green: 108/255, blue: 120/255, alpha: 1), darkAlpha: 0.88,
        light: UIColor.white, lightAlpha: 0.98
    )
    static let letterBottom = Color.adaptiveAlpha(
        dark: UIColor(red: 76/255, green: 81/255, blue: 92/255, alpha: 1), darkAlpha: 0.92,
        light: UIColor(red: 243/255, green: 245/255, blue: 249/255, alpha: 1), lightAlpha: 0.98
    )
    static let specialTop = Color.adaptiveAlpha(
        dark: UIColor(red: 64/255, green: 69/255, blue: 80/255, alpha: 1), darkAlpha: 0.88,
        light: UIColor(red: 217/255, green: 223/255, blue: 234/255, alpha: 1), lightAlpha: 0.95
    )
    static let specialBottom = Color.adaptiveAlpha(
        dark: UIColor(red: 46/255, green: 50/255, blue: 59/255, alpha: 1), darkAlpha: 0.94,
        light: UIColor(red: 199/255, green: 207/255, blue: 221/255, alpha: 1), lightAlpha: 0.96
    )
    static let accentTop = Color(red: 100/255, green: 160/255, blue: 255/255)
    static let accentBottom = Color(red: 68/255, green: 131/255, blue: 245/255)

    static let letterRimTop = Color.adaptiveAlpha(dark: .white, darkAlpha: 0.28, light: .white, lightAlpha: 0.95)
    static let specialRimTop = Color.adaptiveAlpha(dark: .white, darkAlpha: 0.16, light: .white, lightAlpha: 0.70)
    static let accentRimTop = Color.white.opacity(0.42)
    static let rimBottom = Color.adaptiveAlpha(dark: .black, darkAlpha: 0.24, light: .black, lightAlpha: 0.08)

    static let lipShadow = Color.adaptiveAlpha(
        dark: UIColor(red: 10/255, green: 11/255, blue: 15/255, alpha: 1), darkAlpha: 0.78,
        light: UIColor(red: 110/255, green: 120/255, blue: 138/255, alpha: 1), lightAlpha: 0.42
    )
    static let accentLipShadow = Color(red: 20/255, green: 52/255, blue: 120/255).opacity(0.82)
    static let ambientShadow = Color.adaptiveAlpha(dark: .black, darkAlpha: 0.26, light: .black, lightAlpha: 0.10)
    static let homingPip = Color.adaptiveAlpha(dark: .white, darkAlpha: 0.34, light: .black, lightAlpha: 0.22)
}

private enum TypingKeyStyle {
    case letter
    case special
    case accent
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

private struct KeyboardTypeKey: View {
    static let faceInset: CGFloat = 2.5

    let key: TypingKey
    let isLeadingEdge: Bool
    let isTrailingEdge: Bool
    let grid: TypingKeyGridState
    let controller: KeyboardController

    private var typing: KeyboardTypingModel { controller.typing }

    var body: some View {
        switch key.action {
        case .spacer:
            Color.clear
        case .record:
            TypingRecordKeyControl(controller: controller) { face(recordFace, style: .accent) }
                .accessibilityLabel(recordLabel)
                .accessibilityIdentifier("keyboard.record")
        case .backspace:
            accessibleKeyFace(
                style: .special,
                action: { typing.perform(.backspace) }
            ) {
                Image(systemName: "delete.left").font(.system(size: 19, weight: .medium))
            }
            .accessibilityLabel("Delete")
        case .globe:
            face(Image(systemName: "globe").font(.system(size: 19, weight: .medium)), style: .special)
                .overlay(KeyboardGlobeTouchOverlay(controller: controller))
        case .shift:
            accessibleKeyFace(
                style: grid.shift == .off ? .special : .letter,
                action: { typing.perform(.shift) }
            ) {
                Image(systemName: shiftSymbol).font(.system(size: 19, weight: .medium))
            }
            .accessibilityLabel("Shift")
            .accessibilityValue(shiftValue)
        case .space:
            accessibleKeyFace(style: .letter, action: { typing.perform(.space) }) {
                Text("space").font(.system(size: 16, weight: .regular))
            }
            .accessibilityLabel("Space")
        case .returnKey:
            accessibleKeyFace(
                style: key.isProminent ? .accent : .special,
                action: { typing.perform(.returnKey) }
            ) {
                Text(key.label).font(.system(size: 16, weight: key.isProminent ? .semibold : .medium))
            }
            .foregroundStyle(key.isProminent ? Color.white : MuesliTheme.textPrimary)
            .opacity(grid.isReturnEnabled ? 1 : 0.45)
            .accessibilityLabel(key.label)
        case .switchPage:
            accessibleKeyFace(style: .special, action: { typing.perform(key.action) }) {
                Text(key.label).font(.system(size: 16, weight: .medium))
            }
            .accessibilityLabel(key.label)
        case .character(let text):
            let isLowercaseLetter = text.count == 1 && text.first?.isLowercase == true
            let showsHomingPip = text.count == 1 && (text.lowercased() == "f" || text.lowercased() == "j")
            accessibleKeyFace(
                style: key.isSpecial ? .special : .letter,
                showsHomingPip: showsHomingPip,
                action: { typing.perform(.character(text)) }
            ) {
                Text(key.label)
                    .font(.system(size: 22.5, weight: .regular))
                    .offset(y: isLowercaseLetter ? -1.0 : 0)
            }
            .accessibilityLabel(text)
        }
    }

    /// Painted face for keys owned by `KeyboardTouchPlaneOverlay`: zero SwiftUI gesture or animation state,
    /// while preserving full VoiceOver traits and actions.
    private func accessibleKeyFace<Label: View>(
        style: TypingKeyStyle,
        showsHomingPip: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        face(label(), style: style, showsHomingPip: showsHomingPip)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }

    /// Option A — Native+ Sculpted Glass keycap: overhead sheen gradient, crisp top specular catchlight rim,
    /// grounded 1.8 pt physical bottom lip, subtle F/J tactile homing pips, and flush outer horizontal edges.
    private func face(_ content: some View, style: TypingKeyStyle, showsHomingPip: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: TypingKeyPalette.cornerRadius, style: .continuous)
        let topColor: Color = switch style {
        case .letter: TypingKeyPalette.letterTop
        case .special: TypingKeyPalette.specialTop
        case .accent: TypingKeyPalette.accentTop
        }
        let bottomColor: Color = switch style {
        case .letter: TypingKeyPalette.letterBottom
        case .special: TypingKeyPalette.specialBottom
        case .accent: TypingKeyPalette.accentBottom
        }
        let topRim: Color = switch style {
        case .letter: TypingKeyPalette.letterRimTop
        case .special: TypingKeyPalette.specialRimTop
        case .accent: TypingKeyPalette.accentRimTop
        }
        let lipColor: Color = style == .accent ? TypingKeyPalette.accentLipShadow : TypingKeyPalette.lipShadow

        return content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if showsHomingPip {
                    Capsule()
                        .fill(TypingKeyPalette.homingPip)
                        .frame(width: 10, height: 1.6)
                        .padding(.bottom, 5)
                }
            }
            .background(
                shape.fill(
                    LinearGradient(
                        colors: [topColor, bottomColor],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            )
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [topRim, Color.clear, TypingKeyPalette.rimBottom],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .shadow(color: lipColor, radius: 0, x: 0, y: 1.8)
            .shadow(color: TypingKeyPalette.ambientShadow, radius: 2.5, x: 0, y: 2.5)
            .padding(.leading, isLeadingEdge ? 0 : Self.faceInset)
            .padding(.trailing, isTrailingEdge ? 0 : Self.faceInset)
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
        switch grid.shift {
        case .off: "shift"
        case .once: "shift.fill"
        case .locked: "capslock.fill"
        }
    }

    private var shiftValue: String {
        switch grid.shift {
        case .off: "off"
        case .once: "on for the next letter"
        case .locked: "caps lock"
        }
    }
}
