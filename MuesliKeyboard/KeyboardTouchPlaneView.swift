import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Transparent UIKit multi-touch surface hosted directly on `KeyboardViewController.view` as a sibling above
/// `UIHostingController.view` (zero SwiftUI `_UIHostingView` gesture-graph interception or `PlatformViewHost`
/// hit-test clipping).
///
/// Provides:
/// - Sub-millisecond touch-down haptics (`touchesBegan`) and instant touch-down Space/Shift/Backspace/page keys,
/// - Chronological two-thumb rollover (landing thumb 2 immediately commits thumb 1's key),
/// - Ballistic-tap lock to touch-down coordinates with deliberate slide hysteresis,
/// - Zero-lag live `rowsProvider` reads so rapid shift/page transitions never see a stale SwiftUI frame,
/// - Native floating letter pop-up callout and 120 Hz glide swipe trail with zero SwiftUI diffing.
///
/// Touches on the top strip, `.globe`, `.record`, or while on the Dictate surface pass straight through
/// `hitTest(_:with:)` to `hostingController.view` underneath.
@MainActor
final class KeyboardTouchPlaneView: UIView, UIInputViewAudioFeedback {
    /// Opts into Apple's native system key-click audio when the user's Keyboard Sound setting & ringer are on.
    var enableInputClicksWhenVisible: Bool { true }

    var isActiveProvider: (@MainActor () -> Bool)?
    var rowsProvider: (@MainActor () -> [[TypingKey]])?
    var isSwipeEnabledProvider: (@MainActor () -> Bool)?
    var rows: [[TypingKey]] = []
    var isSwipeEnabled = true
    var resolveLetter: (@MainActor (TypingTouchPoint, Character) -> Character)?
    var onAction: (@MainActor (TypingKeyAction, TypingTouchPoint?) -> Void)?
    var onSwipe: (@MainActor ([TypingSwipePoint]) -> Bool)?

    private enum SlideModifierMode: Equatable {
        case none
        /// Touch began on `123` (from `.letters`) or `#+=` (from `.numbers`): sliding onto a character key and
        /// releasing inserts it and snaps back to `returnTo`; holding while another thumb taps a character also
        /// snaps back on release (matching Apple's native iOS keyboard).
        case pageSpring(returnTo: TypingPage)
        /// Touch began on `Shift`: sliding onto a letter key and releasing inserts the shifted letter.
        case shiftSpring
    }

    private struct ActiveTouch {
        weak var touch: UITouch?
        var key: TypingKey
        var faceRect: CGRect
        let originKey: TypingKey
        let originFaceRect: CGRect
        let initialPoint: CGPoint
        var lastPoint: CGPoint
        let beganAt: TimeInterval
        var hasCommitted: Bool
        var hasSlidToNewKey: Bool
        var isCancelled: Bool
        let isLockedToKey: Bool
        var slideModifier: SlideModifierMode
        var slidCharacterHit: TypingKeyPlaneGeometry.Hit?
        var sawChordedCharacter: Bool
        var isSwiping: Bool
        var rawPoints: [CGPoint]
        var totalTravel: CGFloat
        var visitedLetterIDs: Set<String>
        let highlightView: PressedKeycapView
        var calloutView: KeyCalloutView?
    }

    private var activeTouches: [ObjectIdentifier: ActiveTouch] = [:]
    private var lastRolloverCommitAt: TimeInterval = 0
    private var backspaceRepeatOwner: ObjectIdentifier?
    private var backspaceDelayWorkItem: DispatchWorkItem?
    private var backspaceRepeatTimer: Timer?
    private let swipeTrailView = SwipeTrailView()
    private lazy var touchRecognizer: KeyboardTouchGestureRecognizer = {
        let recognizer = KeyboardTouchGestureRecognizer(owner: self)
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.requiresExclusiveTouchType = false
        recognizer.delegate = self
        return recognizer
    }()

    /// Generous slop on Return/Backspace/Space so fast roll-offs never cancel locked keys.
    private static let lockedSlop: CGFloat = 84
    /// Only dragging far above the top key row (past the suggestion strip) cancels a letter tap; horizontal or
    /// downward overshoot clamps to the edge key like native iOS instead of silently dropping the tap.
    private static let characterCancelAboveTop: CGFloat = 85
    /// Fast ballistic taps (< 95 ms, < 26 pt) stay locked to their touch-down key so thumb lift-off micro-rolls
    /// never overwrite the intended letter (`e` -> `r`) or poison the spatial model.
    private static let slideSwitchMinimumDuration: TimeInterval = 0.095
    private static let slideSwitchMinimumDisplacement: CGFloat = 26
    /// Swipe requires clear intentional glide (net displacement + total travel + minimum dwell + no active
    /// two-thumb rollover burst) so fast ballistic taps are never hijacked as failed swipes.
    private static let swipeActivationNetDisplacement: CGFloat = 62
    private static let swipeActivationTravel: CGFloat = 68
    private static let swipeMinimumDuration: TimeInterval = 0.085
    private static let swipeRolloverCooldown: TimeInterval = 0.16
    private static let swipeSampleSpacing: CGFloat = 4
    private static let edgeHitInsets = UIEdgeInsets(top: -6, left: -16, bottom: -24, right: -16)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        addSubview(swipeTrailView)
        addGestureRecognizer(touchRecognizer)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        swipeTrailView.frame = bounds
    }

    /// Disable iOS 3-finger undo/redo/copy/paste gestures over the keyboard so rapid multi-finger typing never
    /// triggers system editing overlays or touch cancellations.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration {
        .none
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        enableMultiTouchAcrossAncestors()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        enableMultiTouchAcrossAncestors()
    }

    func enableMultiTouchAcrossAncestors() {
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        // Walk the full ancestor chain INCLUDING the hosting UIWindow (`_UIHostedWindow`), because UIInputView
        // and extension container views default to `isMultipleTouchEnabled = false`.
        var ancestor = superview
        while let current = ancestor {
            current.isMultipleTouchEnabled = true
            current.isExclusiveTouch = false
            ancestor = current.superview
        }
        if let window {
            window.isMultipleTouchEnabled = true
            window.isExclusiveTouch = false
        }
    }

    /// Block competing non-keyboard gesture recognizers on ancestor views while letting our dedicated
    /// `KeyboardTouchGestureRecognizer` begin immediately.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === touchRecognizer
    }

    // Consume responder-chain touch callbacks locally so touches already handled by
    // `KeyboardTouchGestureRecognizer` never bubble up to `UIInputView` or `UIWindow`.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}

    private func currentRows() -> [[TypingKey]] {
        rowsProvider?() ?? rows
    }

    private var currentSwipeEnabled: Bool {
        isSwipeEnabledProvider?() ?? isSwipeEnabled
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isActiveProvider?() ?? true else { return false }
        return bounds.inset(by: Self.edgeHitInsets).contains(point)
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01,
              isActiveProvider?() ?? true,
              bounds.inset(by: Self.edgeHitInsets).contains(point)
        else { return nil }
        let activeRows = currentRows()
        guard let hit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: activeRows) else { return nil }
        switch hit.key.action {
        case .globe, .record, .spacer:
            return nil
        default:
            return self
        }
    }

    // MARK: Multi-Touch Handling (driven by `KeyboardTouchGestureRecognizer` in Phase 1 before view delays)

    var hasActiveTouches: Bool { !activeTouches.isEmpty }

    func handleTouchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        pruneOrphanedTouches(using: event)
        // Process simultaneous touches in exact chronological arrival order.
        let orderedTouches = touches.count > 1 ? touches.sorted { $0.timestamp < $1.timestamp } : Array(touches)
        for touch in orderedTouches {
            let point = touch.location(in: self)
            let id = ObjectIdentifier(touch)

            // Commit any resting rollover thumb FIRST so a shift `.once -> .off` transition updates `rows`
            // before we resolve the incoming key (prevents "THis" double-caps and stale key hits).
            commitRolloverTouches(excluding: id, at: touch.timestamp)

            guard let hit = resolvedHit(at: point, applyLiveSpatialModel: true) else { continue }
            guard isHandledAction(hit.key.action) else { continue }

            // If another thumb is currently holding `123` / `#+=` / `Shift` in spring mode and this thumb lands
            // on a character key, mark chording so releasing the modifier snaps cleanly without a phantom key.
            if case .character = hit.key.action {
                markChordedCharacterOnActiveModifiers(excluding: id)
            }

            let hapticPoint = superview.map { convert(point, to: $0) } ?? point
            MuesliHaptics.play(feedback(for: hit.key.action), at: hapticPoint, playAudioClick: true)

            let immediate = firesOnTouchDown(hit.key.action)
            let slideMode = slideModifierMode(for: hit.key.action)
            let locked = slideMode == .none && isLockedKey(hit.key.action)

            // Guard against recycled UITouch pointer reuse leaking an older overlay view.
            if let existing = activeTouches.removeValue(forKey: id) {
                if backspaceRepeatOwner == id { stopBackspaceRepeat() }
                existing.highlightView.removeFromSuperview()
                existing.calloutView?.removeFromSuperview()
            }

            let highlight = makePressedKeycapView(frame: hit.faceRect, for: hit.key)
            addSubview(highlight)

            var callout: KeyCalloutView?
            if showsCallout(for: hit.key) {
                let popup = KeyCalloutView(
                    label: hit.key.label,
                    isDark: traitCollection.userInterfaceStyle == .dark
                )
                popup.position(above: hit.faceRect, in: bounds)
                addSubview(popup)
                callout = popup
            }

            activeTouches[id] = ActiveTouch(
                touch: touch,
                key: hit.key,
                faceRect: hit.faceRect,
                originKey: hit.key,
                originFaceRect: hit.faceRect,
                initialPoint: point,
                lastPoint: point,
                beganAt: touch.timestamp,
                hasCommitted: immediate,
                hasSlidToNewKey: false,
                isCancelled: false,
                isLockedToKey: locked,
                slideModifier: slideMode,
                slidCharacterHit: nil,
                sawChordedCharacter: false,
                isSwiping: false,
                rawPoints: [point],
                totalTravel: 0,
                visitedLetterIDs: [hit.key.id],
                highlightView: highlight,
                calloutView: callout
            )

            if hit.key.action == .backspace {
                startBackspaceRepeat(owner: id, at: hapticPoint)
            } else if immediate {
                onAction?(hit.key.action, nil)
            }
        }
    }

    func handleTouchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard var active = activeTouches[id] else { continue }
            let point = touch.location(in: self)

            if active.slideModifier != .none {
                handleSlideModifierMove(id: id, active: &active, point: point)
                activeTouches[id] = active
                continue
            }

            if active.isLockedToKey {
                let expanded = active.faceRect.insetBy(dx: -Self.lockedSlop, dy: -Self.lockedSlop)
                if !expanded.contains(point) {
                    if !active.isCancelled {
                        active.isCancelled = true
                        active.highlightView.alpha = 0
                        active.calloutView?.alpha = 0
                        if backspaceRepeatOwner == id { stopBackspaceRepeat() }
                        activeTouches[id] = active
                    }
                } else if active.isCancelled {
                    active.isCancelled = false
                    active.highlightView.alpha = 1
                    activeTouches[id] = active
                }
                continue
            }

            guard !active.hasCommitted else { continue }

            let swipeAllowed = currentSwipeEnabled
            let activeRows = currentRows()

            // Record glide trajectory for letter-page swipe typing.
            if swipeAllowed, let lastPoint = active.rawPoints.last {
                let step = hypot(point.x - lastPoint.x, point.y - lastPoint.y)
                if step >= Self.swipeSampleSpacing {
                    active.rawPoints.append(point)
                    active.totalTravel += step
                }
            }

            let hit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: activeRows)
            if swipeAllowed, let hit, case .character = hit.key.action, hit.row < 3 {
                active.visitedLetterIDs.insert(hit.key.id)
            }

            let netDisplacement = hypot(point.x - active.initialPoint.x, point.y - active.initialPoint.y)
            let dwell = touch.timestamp - active.beganAt
            let inRolloverBurst = (touch.timestamp - lastRolloverCommitAt) < Self.swipeRolloverCooldown
            if swipeAllowed,
               !active.isSwiping,
               !inRolloverBurst,
               activeTouches.count == 1,
               active.visitedLetterIDs.count >= 2,
               dwell >= Self.swipeMinimumDuration,
               netDisplacement >= Self.swipeActivationNetDisplacement,
               active.totalTravel >= Self.swipeActivationTravel {
                active.isSwiping = true
                active.isCancelled = false
                active.highlightView.alpha = 0
                active.calloutView?.alpha = 0
                bringSubviewToFront(swipeTrailView)
                swipeTrailView.begin(points: active.rawPoints, isDark: traitCollection.userInterfaceStyle == .dark)
            }

            if active.isSwiping {
                swipeTrailView.update(points: active.rawPoints)
                activeTouches[id] = active
                continue
            }

            guard point.y >= -Self.characterCancelAboveTop else {
                if !active.isCancelled {
                    active.isCancelled = true
                    active.highlightView.alpha = 0
                    active.calloutView?.alpha = 0
                    activeTouches[id] = active
                }
                continue
            }

            if active.isCancelled {
                active.isCancelled = false
                active.highlightView.alpha = 1
                active.calloutView?.alpha = 1
            }

            // Smooth finger-slide tracking across character keys once deliberate slide/dwell begins; fast ballistic
            // taps (< 95 ms and < 26 pt) stay locked to their touch-down key so lift-off roll never corrupts letters.
            active.lastPoint = point
            let allowsSlideSwitch = active.hasSlidToNewKey
                || dwell >= Self.slideSwitchMinimumDuration
                || netDisplacement >= Self.slideSwitchMinimumDisplacement
            if allowsSlideSwitch,
               let hit,
               case .character = hit.key.action,
               hit.key.id != active.key.id {
                active.hasSlidToNewKey = true
                active.key = hit.key
                active.faceRect = hit.faceRect
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                active.highlightView.update(
                    frame: hit.faceRect,
                    label: hit.key.label,
                    isDark: traitCollection.userInterfaceStyle == .dark
                )
                CATransaction.commit()
                if let callout = active.calloutView {
                    callout.update(label: hit.key.label, isDark: traitCollection.userInterfaceStyle == .dark)
                    callout.position(above: hit.faceRect, in: bounds)
                }
            }
            activeTouches[id] = active
        }
    }

    func handleTouchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        let orderedTouches = touches.count > 1
            ? touches.sorted { (activeTouches[ObjectIdentifier($0)]?.beganAt ?? $0.timestamp) < (activeTouches[ObjectIdentifier($1)]?.beganAt ?? $1.timestamp) }
            : Array(touches)
        for touch in orderedTouches {
            let id = ObjectIdentifier(touch)
            guard var active = activeTouches.removeValue(forKey: id) else { continue }
            if backspaceRepeatOwner == id { stopBackspaceRepeat() }
            if active.slideModifier != .none {
                dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: !active.isCancelled)
                if active.sawChordedCharacter {
                    if case .pageSpring(let returnPage) = active.slideModifier {
                        onAction?(.switchPage(returnPage), nil)
                    }
                } else if let slid = active.slidCharacterHit, !active.isCancelled {
                    let center = CGPoint(x: slid.faceRect.midX, y: slid.faceRect.midY)
                    let hapticPoint = superview.map { convert(center, to: $0) } ?? center
                    MuesliHaptics.play(.tap, at: hapticPoint, playAudioClick: true)
                    onAction?(slid.key.action, nil)
                    if case .pageSpring(let returnPage) = active.slideModifier {
                        onAction?(.switchPage(returnPage), nil)
                    }
                }
                continue
            }
            if active.isSwiping {
                let endPoint = touch.location(in: self)
                if let last = active.rawPoints.last, hypot(endPoint.x - last.x, endPoint.y - last.y) >= 2 {
                    active.rawPoints.append(endPoint)
                }
                swipeTrailView.fadeOut()
                dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: false)
                let normalized = normalizeSwipePath(active.rawPoints)
                let handled = normalized.count >= 2 && (onSwipe?(normalized) ?? false)
                if !handled, !active.hasCommitted {
                    // Never silently swallow a fast ballistic tap that tripped swipe detection without matching a word.
                    let touchCoord = normalizedLetterTouchPoint(for: active.key.action, at: active.initialPoint)
                    onAction?(active.key.action, touchCoord)
                }
                continue
            }
            // Already-committed rollover keys have hidden overlays: remove immediately without extra CA animations.
            let shouldAnimate = !active.isCancelled && !active.hasCommitted
            dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: shouldAnimate)
            if !active.hasCommitted, !active.isCancelled {
                let commitPoint = active.hasSlidToNewKey ? active.lastPoint : active.initialPoint
                let touchCoord = normalizedLetterTouchPoint(for: active.key.action, at: commitPoint)
                onAction?(active.key.action, touchCoord)
            }
        }
    }

    func handleTouchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        let orderedTouches = touches.count > 1
            ? touches.sorted { (activeTouches[ObjectIdentifier($0)]?.beganAt ?? $0.timestamp) < (activeTouches[ObjectIdentifier($1)]?.beganAt ?? $1.timestamp) }
            : Array(touches)
        for touch in orderedTouches {
            let id = ObjectIdentifier(touch)
            guard let active = activeTouches.removeValue(forKey: id) else { continue }
            if backspaceRepeatOwner == id { stopBackspaceRepeat() }
            if active.slideModifier != .none {
                dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: false)
                if active.sawChordedCharacter {
                    if case .pageSpring(let returnPage) = active.slideModifier {
                        onAction?(.switchPage(returnPage), nil)
                    }
                } else if let slid = active.slidCharacterHit, !active.isCancelled {
                    onAction?(slid.key.action, nil)
                    if case .pageSpring(let returnPage) = active.slideModifier {
                        onAction?(.switchPage(returnPage), nil)
                    }
                }
                continue
            }
            if active.isSwiping { swipeTrailView.clear() }
            dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: false)
            // If iOS interrupts a clean tap before touchesEnded, commit it instead of silently eating it.
            let duration = touch.timestamp - active.beganAt
            let netDisp = hypot(active.lastPoint.x - active.initialPoint.x, active.lastPoint.y - active.initialPoint.y)
            if !active.hasCommitted, !active.isCancelled, !active.isSwiping,
               isRolloverEligible(active.key.action), duration < 0.50, netDisp < 56 {
                let commitPoint = active.hasSlidToNewKey ? active.lastPoint : active.initialPoint
                let touchCoord = normalizedLetterTouchPoint(for: active.key.action, at: commitPoint)
                onAction?(active.key.action, touchCoord)
            }
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            resetAllTouches()
        }
    }

    // MARK: Slide-From-123 / Shift & Rollover

    private func slideModifierMode(for action: TypingKeyAction) -> SlideModifierMode {
        switch action {
        case .switchPage(.numbers):
            return currentSwipeEnabled ? .pageSpring(returnTo: .letters) : .none
        case .switchPage(.symbols):
            return .pageSpring(returnTo: .letters)
        case .shift:
            return .shiftSpring
        default:
            return .none
        }
    }

    private func markChordedCharacterOnActiveModifiers(excluding incomingID: ObjectIdentifier) {
        for (id, var active) in activeTouches where id != incomingID {
            if active.slideModifier != .none {
                active.sawChordedCharacter = true
                activeTouches[id] = active
            }
        }
    }

    private func handleSlideModifierMove(id: ObjectIdentifier, active: inout ActiveTouch, point: CGPoint) {
        active.lastPoint = point
        guard point.y >= -Self.characterCancelAboveTop else {
            active.isCancelled = true
            active.slidCharacterHit = nil
            active.highlightView.alpha = 0
            active.calloutView?.alpha = 0
            return
        }
        active.isCancelled = false
        let isDark = traitCollection.userInterfaceStyle == .dark
        let activeRows = currentRows()
        guard let hit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: activeRows) else { return }

        // Sliding from `123` across `#+=` on the numbers page springs into symbols so `123 -> #+= -> %` works in one stroke.
        if case .pageSpring = active.slideModifier,
           hit.key.action == .switchPage(.symbols),
           active.originKey.action != .switchPage(.symbols) {
            onAction?(.switchPage(.symbols), nil)
            active.slidCharacterHit = nil
            active.calloutView?.alpha = 0
            active.highlightView.alpha = 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            active.highlightView.update(frame: hit.faceRect, label: hit.key.label, isDark: isDark)
            CATransaction.commit()
            return
        }

        if case .character = hit.key.action {
            let changed = active.slidCharacterHit?.key.id != hit.key.id
            active.slidCharacterHit = hit
            active.highlightView.alpha = 1
            if changed {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                active.highlightView.update(
                    frame: hit.faceRect,
                    label: hit.key.label,
                    isDark: isDark
                )
                CATransaction.commit()
                if let callout = active.calloutView {
                    callout.alpha = 1
                    callout.update(label: hit.key.label, isDark: isDark)
                    callout.position(above: hit.faceRect, in: bounds)
                } else {
                    let popup = KeyCalloutView(label: hit.key.label, isDark: isDark)
                    popup.position(above: hit.faceRect, in: bounds)
                    addSubview(popup)
                    active.calloutView = popup
                }
            } else {
                active.calloutView?.alpha = 1
            }
            return
        }

        // Returned over the modifier key or another non-character key: clear the candidate character cleanly.
        if active.slidCharacterHit != nil {
            active.slidCharacterHit = nil
            active.calloutView?.alpha = 0
            active.highlightView.alpha = 1
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            active.highlightView.update(frame: active.originFaceRect, label: active.originKey.label, isDark: isDark)
            CATransaction.commit()
        }
    }

    /// Cleans up ONLY genuinely orphaned touches that UIKit is no longer tracking in `event?.allTouches`.
    /// Never removes a touch whose phase is `.ended`/`.cancelled` while it is still inside `event?.allTouches`,
    /// because UIKit delivers `touchesBegan` BEFORE `touchesEnded` in the same multi-touch `UIEvent` scan.
    /// Any truly orphaned uncommitted rollover key is committed chronologically before cleanup.
    private func pruneOrphanedTouches(using event: UIEvent?) {
        let liveTouches = event?.allTouches
        var orphaned: [(ObjectIdentifier, ActiveTouch)] = []
        for (id, active) in activeTouches {
            guard let touch = active.touch else {
                orphaned.append((id, active))
                continue
            }
            if let liveTouches, !liveTouches.contains(touch) {
                orphaned.append((id, active))
            }
        }
        guard !orphaned.isEmpty else { return }
        orphaned.sort { $0.1.beganAt < $1.1.beganAt }
        for (id, _) in orphaned {
            guard let removed = activeTouches.removeValue(forKey: id) else { continue }
            if backspaceRepeatOwner == id { stopBackspaceRepeat() }
            removed.highlightView.removeFromSuperview()
            removed.calloutView?.removeFromSuperview()
            if !removed.hasCommitted, !removed.isCancelled, !removed.isSwiping,
               removed.slideModifier == .none, isRolloverEligible(removed.key.action) {
                let commitPoint = removed.hasSlidToNewKey ? removed.lastPoint : removed.initialPoint
                let touchCoord = normalizedLetterTouchPoint(for: removed.key.action, at: commitPoint)
                onAction?(removed.key.action, touchCoord)
            }
        }
    }

    private func resolvedHit(at point: CGPoint, applyLiveSpatialModel: Bool) -> TypingKeyPlaneGeometry.Hit? {
        let activeRows = currentRows()
        guard let staticHit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: activeRows) else {
            return nil
        }
        guard applyLiveSpatialModel,
              currentSwipeEnabled,
              staticHit.row < 3,
              case .character(let text) = staticHit.key.action,
              text.count == 1,
              let staticLetter = text.first,
              staticLetter.isLetter,
              let resolveLetter,
              let touchCoord = normalizedLetterTouchPoint(for: staticHit.key.action, at: point)
        else { return staticHit }

        let resolvedLetter = resolveLetter(touchCoord, staticLetter)
        if resolvedLetter.lowercased() == staticLetter.lowercased() {
            return staticHit
        }
        return TypingKeyPlaneGeometry.hit(forLetter: resolvedLetter, in: bounds.size, rows: activeRows) ?? staticHit
    }

    private func commitRolloverTouches(excluding incomingID: ObjectIdentifier, at timestamp: TimeInterval) {
        let ordered = activeTouches
            .filter { $0.key != incomingID && !$0.value.hasCommitted && !$0.value.isCancelled && !$0.value.isSwiping }
            .sorted { $0.value.beganAt < $1.value.beganAt }
        for (id, var active) in ordered {
            guard isRolloverEligible(active.key.action) else { continue }
            active.hasCommitted = true
            activeTouches[id] = active
            lastRolloverCommitAt = timestamp
            active.highlightView.alpha = 0
            active.calloutView?.alpha = 0
            let commitPoint = active.hasSlidToNewKey ? active.lastPoint : active.initialPoint
            let touchCoord = normalizedLetterTouchPoint(for: active.key.action, at: commitPoint)
            onAction?(active.key.action, touchCoord)
        }
    }

    private func normalizedLetterTouchPoint(for action: TypingKeyAction, at point: CGPoint) -> TypingTouchPoint? {
        guard case .character(let text) = action, text.count == 1, text.first?.isLetter == true else { return nil }
        let activeRows = currentRows()
        guard bounds.width > 0, bounds.height > 0, !activeRows.isEmpty else { return nil }
        let rowHeight = bounds.height / CGFloat(activeRows.count)
        let letterGridHeight = rowHeight * 3
        guard letterGridHeight > 0 else { return nil }
        let nx = Double(min(max(point.x / bounds.width, 0), 1) * 10)
        let ny = Double(min(max(point.y / letterGridHeight, 0), 1) * 3)
        return TypingTouchPoint(x: nx, y: ny)
    }

    private func normalizeSwipePath(_ points: [CGPoint]) -> [TypingSwipePoint] {
        let activeRows = currentRows()
        guard bounds.width > 0, bounds.height > 0, !activeRows.isEmpty else { return [] }
        let rowHeight = bounds.height / CGFloat(activeRows.count)
        let letterGridHeight = rowHeight * 3
        guard letterGridHeight > 0 else { return [] }
        return points.map { p in
            let nx = Float(min(max(p.x / bounds.width, 0), 1) * 10)
            let ny = Float(min(max(p.y / letterGridHeight, 0), 1) * 3)
            return TypingSwipePoint(x: nx, y: ny)
        }
    }

    private func startBackspaceRepeat(owner: ObjectIdentifier, at point: CGPoint) {
        stopBackspaceRepeat()
        backspaceRepeatOwner = owner
        onAction?(.backspace, nil)
        let delay = DispatchWorkItem { [weak self] in
            guard let self, self.backspaceRepeatOwner == owner else { return }
            self.backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.backspaceRepeatOwner == owner else { return }
                    MuesliHaptics.play(.deleteRepeat, at: point, playAudioClick: true)
                    self.onAction?(.backspace, nil)
                }
            }
            if let timer = self.backspaceRepeatTimer {
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        backspaceDelayWorkItem = delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: delay)
    }

    private func stopBackspaceRepeat() {
        backspaceRepeatOwner = nil
        backspaceDelayWorkItem?.cancel()
        backspaceDelayWorkItem = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }

    func resetAllTouches() {
        stopBackspaceRepeat()
        swipeTrailView.clear()
        for active in activeTouches.values {
            active.highlightView.removeFromSuperview()
            active.calloutView?.removeFromSuperview()
        }
        activeTouches.removeAll()
        touchRecognizer.finishIfActive()
    }

    // MARK: Key Classification & Visuals

    private func isHandledAction(_ action: TypingKeyAction) -> Bool {
        switch action {
        case .globe, .record, .spacer: false
        default: true
        }
    }

    /// Space, Shift, page switches, and Backspace cannot be swiped and never slide onto another key, so firing
    /// immediately on touch-down guarantees they are never dropped by bottom-edge gesture cancellation or roll-offs.
    private func firesOnTouchDown(_ action: TypingKeyAction) -> Bool {
        switch action {
        case .shift, .switchPage, .backspace, .space: true
        default: false
        }
    }

    private func isLockedKey(_ action: TypingKeyAction) -> Bool {
        switch action {
        case .character: false
        default: true
        }
    }

    private func isRolloverEligible(_ action: TypingKeyAction) -> Bool {
        switch action {
        case .character, .space, .returnKey: true
        default: false
        }
    }

    private func showsCallout(for key: TypingKey) -> Bool {
        guard case .character = key.action else { return false }
        return !key.isSpecial
    }

    private func feedback(for action: TypingKeyAction) -> MuesliHaptics.KeyFeedback {
        switch action {
        case .space: .space
        case .backspace: .backspace
        case .shift, .switchPage, .returnKey: .modifier
        default: .tap
        }
    }

    private func makePressedKeycapView(frame: CGRect, for key: TypingKey) -> PressedKeycapView {
        let isDark = traitCollection.userInterfaceStyle == .dark
        let kind: PressedKeycapView.Kind
        if case .character = key.action, !key.isSpecial {
            kind = .letter(key.label)
        } else if key.isProminent {
            kind = .prominent
        } else {
            kind = .special
        }
        return PressedKeycapView(frame: frame, kind: kind, isDark: isDark)
    }

    private func dismissVisuals(highlight: PressedKeycapView, callout: KeyCalloutView?, animated: Bool) {
        guard animated else {
            highlight.removeFromSuperview()
            callout?.removeFromSuperview()
            return
        }
        UIView.animate(
            withDuration: 0.065,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction]
        ) {
            highlight.transform = .identity
            highlight.alpha = 0
            callout?.alpha = 0
        } completion: { _ in
            highlight.removeFromSuperview()
            callout?.removeFromSuperview()
        }
    }
}

/// Option A — Physical press-down cap overlay: shifts 1.6 pt downward on touch-down to close the bottom key lip
/// with a subtle darkened inner-bevel shade, so keys visibly depress into the deck with zero SwiftUI diffing.
@MainActor
private final class PressedKeycapView: UIView {
    enum Kind {
        case letter(String)
        case special
        case prominent
    }

    private let gradientLayer = CAGradientLayer()
    private let labelView = UILabel()
    private let kind: Kind

    init(frame: CGRect, kind: Kind, isDark: Bool) {
        self.kind = kind
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.cornerRadius = 8.5
        layer.cornerCurve = .continuous
        clipsToBounds = true

        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(gradientLayer)

        if case .letter(let text) = kind {
            labelView.text = text
            labelView.textAlignment = .center
            labelView.font = .systemFont(ofSize: 22.5, weight: .regular)
            addSubview(labelView)
        }

        applyStyle(isDark: isDark)
        layoutContent()
        // Instant 1.6 pt downward physical travel into the key skirt.
        transform = CGAffineTransform(translationX: 0, y: 1.6)
    }

    required init?(coder: NSCoder) { nil }

    func update(frame newFrame: CGRect, label: String, isDark: Bool) {
        transform = .identity
        frame = newFrame
        if case .letter = kind {
            labelView.text = label
        }
        applyStyle(isDark: isDark)
        layoutContent()
        transform = CGAffineTransform(translationX: 0, y: 1.6)
    }

    private func layoutContent() {
        gradientLayer.frame = bounds
        if labelView.superview != nil {
            let isLower = (labelView.text?.count == 1) && (labelView.text?.first?.isLowercase == true)
            labelView.frame = bounds.offsetBy(dx: 0, dy: isLower ? -1.0 : 0)
        }
    }

    private func applyStyle(isDark: Bool) {
        switch kind {
        case .letter:
            if isDark {
                gradientLayer.colors = [
                    UIColor(red: 74/255, green: 79/255, blue: 90/255, alpha: 0.96).cgColor,
                    UIColor(red: 64/255, green: 69/255, blue: 79/255, alpha: 0.98).cgColor,
                ]
                layer.borderWidth = 0.75
                layer.borderColor = UIColor.black.withAlphaComponent(0.32).cgColor
                labelView.textColor = .white
            } else {
                gradientLayer.colors = [
                    UIColor(red: 226/255, green: 230/255, blue: 238/255, alpha: 0.98).cgColor,
                    UIColor(red: 234/255, green: 238/255, blue: 245/255, alpha: 0.98).cgColor,
                ]
                layer.borderWidth = 0.75
                layer.borderColor = UIColor.black.withAlphaComponent(0.10).cgColor
                labelView.textColor = UIColor(white: 0.08, alpha: 1)
            }
        case .prominent:
            gradientLayer.colors = [
                UIColor.black.withAlphaComponent(0.20).cgColor,
                UIColor.black.withAlphaComponent(0.12).cgColor,
            ]
            layer.borderWidth = 0
        case .special:
            if isDark {
                gradientLayer.colors = [
                    UIColor.black.withAlphaComponent(0.24).cgColor,
                    UIColor.white.withAlphaComponent(0.06).cgColor,
                ]
                layer.borderWidth = 0.5
                layer.borderColor = UIColor.black.withAlphaComponent(0.28).cgColor
            } else {
                gradientLayer.colors = [
                    UIColor.black.withAlphaComponent(0.10).cgColor,
                    UIColor.black.withAlphaComponent(0.05).cgColor,
                ]
                layer.borderWidth = 0.5
                layer.borderColor = UIColor.black.withAlphaComponent(0.08).cgColor
            }
        }
    }
}

/// Option A — Sculpted glass floating keycap bubble shown directly above a pressed letter key.
@MainActor
private final class KeyCalloutView: UIView {
    private let gradientLayer = CAGradientLayer()
    private let labelView = UILabel()

    init(label: String, isDark: Bool) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = 11
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 7)
        layer.shadowRadius = 12

        gradientLayer.cornerRadius = 11
        gradientLayer.cornerCurve = .continuous
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        layer.addSublayer(gradientLayer)

        labelView.textAlignment = .center
        labelView.font = .systemFont(ofSize: 32, weight: .regular)
        labelView.adjustsFontSizeToFitWidth = true
        labelView.minimumScaleFactor = 0.7
        addSubview(labelView)

        update(label: label, isDark: isDark)
    }

    required init?(coder: NSCoder) { nil }

    func update(label: String, isDark: Bool) {
        labelView.text = label
        if isDark {
            gradientLayer.colors = [
                UIColor(red: 108/255, green: 114/255, blue: 128/255, alpha: 1.0).cgColor,
                UIColor(red: 80/255, green: 86/255, blue: 99/255, alpha: 1.0).cgColor,
            ]
            labelView.textColor = .white
            layer.shadowOpacity = 0.52
            layer.borderWidth = 0.75
            layer.borderColor = UIColor.white.withAlphaComponent(0.28).cgColor
        } else {
            gradientLayer.colors = [
                UIColor.white.cgColor,
                UIColor(red: 244/255, green: 246/255, blue: 250/255, alpha: 1.0).cgColor,
            ]
            labelView.textColor = UIColor(white: 0.08, alpha: 1.0)
            layer.shadowOpacity = 0.24
            layer.borderWidth = 0.75
            layer.borderColor = UIColor.black.withAlphaComponent(0.10).cgColor
        }
    }

    func position(above faceRect: CGRect, in containerBounds: CGRect) {
        let popupWidth = max(faceRect.width + 18, 48)
        let popupHeight: CGFloat = 54
        let idealX = faceRect.midX - popupWidth / 2
        let minX = containerBounds.minX + 2
        let maxX = max(minX, containerBounds.maxX - popupWidth - 2)
        let x = min(max(idealX, minX), maxX)
        let y = faceRect.minY - popupHeight - 4
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = CGRect(x: x, y: y, width: popupWidth, height: popupHeight)
        gradientLayer.frame = bounds
        labelView.frame = bounds.insetBy(dx: 4, dy: 2)
        layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: 11).cgPath
        CATransaction.commit()
    }
}

/// 120 Hz smooth glide trail rendered with two lightweight `CAShapeLayer` strokes (soft outer halo + crisp core).
@MainActor
private final class SwipeTrailView: UIView {
    private let haloLayer = CAShapeLayer()
    private let coreLayer = CAShapeLayer()
    private static let visibleTailPoints = 26

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false

        for stroke in [haloLayer, coreLayer] {
            stroke.fillColor = UIColor.clear.cgColor
            stroke.lineCap = .round
            stroke.lineJoin = .round
            layer.addSublayer(stroke)
        }
        haloLayer.lineWidth = 11
        coreLayer.lineWidth = 4.5
        alpha = 0
    }

    required init?(coder: NSCoder) { nil }

    func begin(points: [CGPoint], isDark: Bool) {
        layer.removeAllAnimations()
        let tint = isDark
            ? UIColor(red: 0.44, green: 0.67, blue: 1.0, alpha: 1.0)
            : UIColor(red: 0.24, green: 0.49, blue: 0.96, alpha: 1.0)
        haloLayer.strokeColor = tint.withAlphaComponent(isDark ? 0.28 : 0.22).cgColor
        coreLayer.strokeColor = tint.withAlphaComponent(0.92).cgColor
        alpha = 1
        update(points: points)
    }

    func update(points: [CGPoint]) {
        let tail = points.count > Self.visibleTailPoints
            ? Array(points.suffix(Self.visibleTailPoints))
            : points
        guard tail.count >= 2 else { return }

        let path = UIBezierPath()
        path.move(to: tail[0])
        if tail.count == 2 {
            path.addLine(to: tail[1])
        } else {
            for i in 1..<(tail.count - 1) {
                let mid = CGPoint(
                    x: (tail[i].x + tail[i + 1].x) * 0.5,
                    y: (tail[i].y + tail[i + 1].y) * 0.5
                )
                path.addQuadCurve(to: mid, controlPoint: tail[i])
            }
            path.addLine(to: tail[tail.count - 1])
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        haloLayer.path = path.cgPath
        coreLayer.path = path.cgPath
        CATransaction.commit()
    }

    func fadeOut() {
        UIView.animate(
            withDuration: 0.14,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction]
        ) {
            self.alpha = 0
        } completion: { [weak self] finished in
            guard finished, let self, self.alpha == 0 else { return }
            self.haloLayer.path = nil
            self.coreLayer.path = nil
        }
    }

    func clear() {
        layer.removeAllAnimations()
        alpha = 0
        haloLayer.path = nil
        coreLayer.path = nil
    }
}

extension KeyboardTouchPlaneView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // Coexist with iOS system edge-gate recognizers so they never fail or cancel us, while blocking
        // competing pan/swipe/long-press/3-finger recognizers once we enter `.began` on touch-down.
        let otherName = String(describing: type(of: otherGestureRecognizer))
        return otherName.contains("SystemGesture") || otherName.contains("Gate")
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        false
    }
}

/// Phase-1 multi-touch gesture recognizer attached directly to `KeyboardTouchPlaneView`.
///
/// Receiving touches through a `UIGestureRecognizer` subclass rather than raw `UIView.touchesBegan` lets the
/// keyboard process every finger immediately in UIKit's gesture phase, bypassing `delaysTouchesBegan` from
/// system edge gates (`_UISystemGestureGateGestureRecognizer`) and preventing ancestor recognizers from
/// cancelling rapid multi-finger keystrokes.
@MainActor
final class KeyboardTouchGestureRecognizer: UIGestureRecognizer {
    private weak var owner: KeyboardTouchPlaneView?

    init(owner: KeyboardTouchPlaneView) {
        self.owner = owner
        super.init(target: nil, action: nil)
    }

    func finishIfActive() {
        if state == .began || state == .changed {
            state = .cancelled
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard let owner else {
            if state == .possible { state = .failed }
            return
        }
        owner.handleTouchesBegan(touches, with: event)
        if owner.hasActiveTouches {
            state = (state == .possible) ? .began : .changed
        } else if state == .possible {
            state = .failed
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let owner else { return }
        owner.handleTouchesMoved(touches, with: event)
        if state == .began || state == .changed {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        guard let owner else {
            if state == .began || state == .changed { state = .ended }
            return
        }
        owner.handleTouchesEnded(touches, with: event)
        let hasOtherLiveTouchesOnPlane = event.allTouches?.contains {
            $0.view === view && !touches.contains($0) && ($0.phase == .began || $0.phase == .moved || $0.phase == .stationary)
        } ?? false
        if owner.hasActiveTouches || hasOtherLiveTouchesOnPlane {
            if state == .began || state == .changed { state = .changed }
        } else if state == .began || state == .changed {
            state = .ended
        } else if state == .possible {
            state = .failed
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        guard let owner else {
            if state == .began || state == .changed { state = .cancelled }
            return
        }
        owner.handleTouchesCancelled(touches, with: event)
        let hasOtherLiveTouchesOnPlane = event.allTouches?.contains {
            $0.view === view && !touches.contains($0) && ($0.phase == .began || $0.phase == .moved || $0.phase == .stationary)
        } ?? false
        if owner.hasActiveTouches || hasOtherLiveTouchesOnPlane {
            if state == .began || state == .changed { state = .changed }
        } else if state == .began || state == .changed {
            state = .cancelled
        } else if state == .possible {
            state = .failed
        }
    }

    override func reset() {
        super.reset()
        if let owner, owner.hasActiveTouches {
            owner.resetAllTouches()
        }
    }
}
