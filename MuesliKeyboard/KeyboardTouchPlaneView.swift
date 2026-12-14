import SwiftUI
import UIKit

/// Transparent UIKit multi-touch surface over the 4 typing key rows.
///
/// Bypasses SwiftUI's per-key `DragGesture` overhead for:
/// - Sub-millisecond touch-down haptics (`touchesBegan`),
/// - Native two-thumb rollover (landing thumb 2 immediately commits thumb 1's key),
/// - Instantaneous keycap press highlight + native iOS floating letter pop-up callout with zero SwiftUI diffing,
/// - Smooth finger-slide tracking across character keys and immediate touch-down Shift / page / delete response.
///
/// Touches on `.globe` and `.record` pass straight through `hitTest(_:with:)` to their SwiftUI/UIKit controls.
struct KeyboardTouchPlaneOverlay: UIViewRepresentable {
    let rows: [[TypingKey]]
    let isSwipeEnabled: Bool
    let onAction: @MainActor (TypingKeyAction) -> Void
    let onSwipe: @MainActor ([TypingSwipePoint]) -> Void

    func makeUIView(context: Context) -> KeyboardTouchPlaneView {
        let view = KeyboardTouchPlaneView()
        view.rows = rows
        view.isSwipeEnabled = isSwipeEnabled
        view.onAction = onAction
        view.onSwipe = onSwipe
        return view
    }

    func updateUIView(_ uiView: KeyboardTouchPlaneView, context: Context) {
        uiView.rows = rows
        uiView.isSwipeEnabled = isSwipeEnabled
        uiView.onAction = onAction
        uiView.onSwipe = onSwipe
    }
}

@MainActor
final class KeyboardTouchPlaneView: UIView {
    var rows: [[TypingKey]] = []
    var isSwipeEnabled = true
    var onAction: (@MainActor (TypingKeyAction) -> Void)?
    var onSwipe: (@MainActor ([TypingSwipePoint]) -> Void)?

    private struct ActiveTouch {
        var key: TypingKey
        var faceRect: CGRect
        var hasCommitted: Bool
        var isCancelled: Bool
        let isLockedToKey: Bool
        var isSwiping: Bool
        var rawPoints: [CGPoint]
        var totalTravel: CGFloat
        var visitedLetterIDs: Set<String>
        let highlightView: UIView
        var calloutView: KeyCalloutView?
    }

    private var activeTouches: [ObjectIdentifier: ActiveTouch] = [:]
    private var backspaceRepeatOwner: ObjectIdentifier?
    private var backspaceDelayWorkItem: DispatchWorkItem?
    private var backspaceRepeatTimer: Timer?
    private let swipeTrailView = SwipeTrailView()

    private static let lockedSlop: CGFloat = 42
    private static let characterCancelMarginX: CGFloat = 24
    private static let characterCancelMarginY: CGFloat = 36
    private static let swipeActivationTravel: CGFloat = 38
    private static let swipeSampleSpacing: CGFloat = 4

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        addSubview(swipeTrailView)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        swipeTrailView.frame = bounds
    }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01, bounds.contains(point) else { return nil }
        guard let hit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: rows) else { return nil }
        switch hit.key.action {
        case .globe, .record, .spacer:
            return nil
        default:
            return self
        }
    }

    // MARK: Multi-Touch Handling

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let point = touch.location(in: self)
            guard let hit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: rows) else { continue }
            guard isHandledAction(hit.key.action) else { continue }

            // Two-thumb rollover: if another finger is still resting on a character or space key, commit that
            // earlier key right now so rapid overlapping thumb typing never drops or scrambles letters.
            commitRolloverTouches(excluding: ObjectIdentifier(touch))

            MuesliHaptics.play(feedback(for: hit.key.action))

            let id = ObjectIdentifier(touch)
            let immediate = firesOnTouchDown(hit.key.action)
            let locked = isLockedKey(hit.key.action)

            let highlight = makeHighlightView(frame: hit.faceRect, for: hit.key)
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
                key: hit.key,
                faceRect: hit.faceRect,
                hasCommitted: immediate,
                isCancelled: false,
                isLockedToKey: locked,
                isSwiping: false,
                rawPoints: [point],
                totalTravel: 0,
                visitedLetterIDs: [hit.key.id],
                highlightView: highlight,
                calloutView: callout
            )

            if hit.key.action == .backspace {
                startBackspaceRepeat(owner: id)
            } else if immediate {
                onAction?(hit.key.action)
            }
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard var active = activeTouches[id] else { continue }
            let point = touch.location(in: self)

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
                }
                continue
            }

            guard !active.hasCommitted else { continue }

            // Record glide trajectory for letter-page swipe typing.
            if isSwipeEnabled, let lastPoint = active.rawPoints.last {
                let step = hypot(point.x - lastPoint.x, point.y - lastPoint.y)
                if step >= Self.swipeSampleSpacing {
                    active.rawPoints.append(point)
                    active.totalTravel += step
                }
            }

            let hit = TypingKeyPlaneGeometry.hitTest(point: point, in: bounds.size, rows: rows)
            if isSwipeEnabled, let hit, case .character = hit.key.action, hit.row < 3 {
                active.visitedLetterIDs.insert(hit.key.id)
            }

            if isSwipeEnabled,
               !active.isSwiping,
               activeTouches.count == 1,
               active.visitedLetterIDs.count >= 2,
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

            let trackingBounds = bounds.insetBy(dx: -Self.characterCancelMarginX, dy: -Self.characterCancelMarginY)
            guard trackingBounds.contains(point) else {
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

            // Smooth finger-slide tracking across character keys (like native iOS).
            if let hit,
               case .character = hit.key.action,
               hit.key.id != active.key.id {
                active.key = hit.key
                active.faceRect = hit.faceRect
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                active.highlightView.frame = hit.faceRect
                CATransaction.commit()
                if let callout = active.calloutView {
                    callout.update(label: hit.key.label, isDark: traitCollection.userInterfaceStyle == .dark)
                    callout.position(above: hit.faceRect, in: bounds)
                }
            }
            activeTouches[id] = active
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard var active = activeTouches.removeValue(forKey: id) else { continue }
            if backspaceRepeatOwner == id { stopBackspaceRepeat() }
            if active.isSwiping {
                let endPoint = touch.location(in: self)
                if let last = active.rawPoints.last, hypot(endPoint.x - last.x, endPoint.y - last.y) >= 2 {
                    active.rawPoints.append(endPoint)
                }
                swipeTrailView.fadeOut()
                dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: false)
                let normalized = normalizeSwipePath(active.rawPoints)
                if normalized.count >= 2 {
                    onSwipe?(normalized)
                }
                continue
            }
            dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: !active.isCancelled)
            if !active.hasCommitted, !active.isCancelled {
                onAction?(active.key.action)
            }
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard let active = activeTouches.removeValue(forKey: id) else { continue }
            if backspaceRepeatOwner == id { stopBackspaceRepeat() }
            if active.isSwiping { swipeTrailView.clear() }
            dismissVisuals(highlight: active.highlightView, callout: active.calloutView, animated: false)
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            resetAllTouches()
        }
    }

    // MARK: Rollover & Repeat

    private func commitRolloverTouches(excluding incomingID: ObjectIdentifier) {
        for (id, var active) in activeTouches where id != incomingID {
            guard !active.hasCommitted, !active.isCancelled, !active.isSwiping else { continue }
            guard isRolloverEligible(active.key.action) else { continue }
            active.hasCommitted = true
            activeTouches[id] = active
            active.highlightView.alpha = 0
            active.calloutView?.alpha = 0
            onAction?(active.key.action)
        }
    }

    private func normalizeSwipePath(_ points: [CGPoint]) -> [TypingSwipePoint] {
        guard bounds.width > 0, bounds.height > 0, !rows.isEmpty else { return [] }
        let rowHeight = bounds.height / CGFloat(rows.count)
        let letterGridHeight = rowHeight * 3
        guard letterGridHeight > 0 else { return [] }
        return points.map { p in
            let nx = Float(min(max(p.x / bounds.width, 0), 1) * 10)
            let ny = Float(min(max(p.y / letterGridHeight, 0), 1) * 3)
            return TypingSwipePoint(x: nx, y: ny)
        }
    }

    private func startBackspaceRepeat(owner: ObjectIdentifier) {
        stopBackspaceRepeat()
        backspaceRepeatOwner = owner
        onAction?(.backspace)
        let delay = DispatchWorkItem { [weak self] in
            guard let self, self.backspaceRepeatOwner == owner else { return }
            self.backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.055, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.backspaceRepeatOwner == owner else { return }
                    MuesliHaptics.play(.deleteRepeat)
                    self.onAction?(.backspace)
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

    private func resetAllTouches() {
        stopBackspaceRepeat()
        swipeTrailView.clear()
        for active in activeTouches.values {
            active.highlightView.removeFromSuperview()
            active.calloutView?.removeFromSuperview()
        }
        activeTouches.removeAll()
    }

    // MARK: Key Classification & Visuals

    private func isHandledAction(_ action: TypingKeyAction) -> Bool {
        switch action {
        case .globe, .record, .spacer: false
        default: true
        }
    }

    private func firesOnTouchDown(_ action: TypingKeyAction) -> Bool {
        switch action {
        case .shift, .switchPage, .backspace: true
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
        case .character, .space: true
        default: false
        }
    }

    private func showsCallout(for key: TypingKey) -> Bool {
        guard case .character = key.action else { return false }
        return !key.isSpecial
    }

    private func feedback(for action: TypingKeyAction) -> MuesliHaptics.KeyFeedback {
        switch action {
        case .shift, .switchPage, .returnKey: .modifier
        default: .tap
        }
    }

    private func makeHighlightView(frame: CGRect, for key: TypingKey) -> UIView {
        let view = UIView(frame: frame)
        view.isUserInteractionEnabled = false
        view.layer.cornerRadius = 6
        view.layer.cornerCurve = .continuous
        let isDark = traitCollection.userInterfaceStyle == .dark
        if case .character = key.action, !key.isSpecial {
            view.backgroundColor = isDark
                ? UIColor.white.withAlphaComponent(0.16)
                : UIColor.black.withAlphaComponent(0.08)
        } else if key.isProminent {
            view.backgroundColor = UIColor.black.withAlphaComponent(0.16)
        } else {
            view.backgroundColor = isDark
                ? UIColor.white.withAlphaComponent(0.18)
                : UIColor.white.withAlphaComponent(0.55)
        }
        return view
    }

    private func dismissVisuals(highlight: UIView, callout: KeyCalloutView?, animated: Bool) {
        guard animated else {
            highlight.removeFromSuperview()
            callout?.removeFromSuperview()
            return
        }
        UIView.animate(
            withDuration: 0.055,
            delay: 0,
            options: [.curveEaseOut, .allowUserInteraction]
        ) {
            highlight.alpha = 0
            callout?.alpha = 0
        } completion: { _ in
            highlight.removeFromSuperview()
            callout?.removeFromSuperview()
        }
    }
}

/// Native-style floating keycap bubble shown directly above a pressed letter key.
@MainActor
private final class KeyCalloutView: UIView {
    private let labelView = UILabel()

    init(label: String, isDark: Bool) {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOffset = CGSize(width: 0, height: 4)
        layer.shadowRadius = 8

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
            backgroundColor = UIColor(red: 0.30, green: 0.33, blue: 0.39, alpha: 1.0)
            labelView.textColor = .white
            layer.shadowOpacity = 0.45
            layer.borderWidth = 0.5
            layer.borderColor = UIColor.white.withAlphaComponent(0.14).cgColor
        } else {
            backgroundColor = .white
            labelView.textColor = UIColor(white: 0.08, alpha: 1.0)
            layer.shadowOpacity = 0.22
            layer.borderWidth = 0.5
            layer.borderColor = UIColor.black.withAlphaComponent(0.08).cgColor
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
        labelView.frame = bounds.insetBy(dx: 4, dy: 2)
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
