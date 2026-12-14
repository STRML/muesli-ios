import CoreHaptics
import UIKit

/// The keyboard's tactile mechanical haptics and optional system key-click audio.
///
/// Uses a persistently warm `CHHapticEngine` (`playsHapticsOnly = true`, stopped cleanly in `suspend()` when
/// the keyboard disappears) with pre-compiled tactile switch waveforms:
/// - Letters: sharp, crisp tactile actuation bump.
/// - Spacebar: two-stage stabilized-bar thock (crisp actuation + subtle 10 ms warm bottom-out).
/// - Modifiers (Shift / 123 / Return): solid deeper switch actuation.
/// - Backspace: crisp initial snap + light rapid ratcheting tick on hold.
///
/// Whenever CoreHaptics is unavailable (or mid-reset), falls back seamlessly to view-attached, always-warm
/// `UIImpactFeedbackGenerator`s using iOS 17.5+ touch-location routing (`impactOccurred(intensity:at:)`).
@MainActor
enum MuesliHaptics {
    enum KeyFeedback: Sendable {
        /// A letter or punctuation character key.
        case tap
        /// The stabilized spacebar: slightly broader mechanical thock.
        case space
        /// Shift, a page switch or Return.
        case modifier
        /// Initial Backspace press.
        case backspace
        /// Subtle rapid ratcheting tick on held delete repeats.
        case deleteRepeat
        /// Crisp confirmation pop when tapping a suggestion pill or completing a swipe word.
        case suggestion
        /// Gentle low-sharpness nudge when autocorrect replaces a word.
        case correction
    }

    private static var rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static var medium = UIImpactFeedbackGenerator(style: .medium)
    private static var light = UIImpactFeedbackGenerator(style: .light)
    private static var soft = UIImpactFeedbackGenerator(style: .soft)
    private static var selection = UISelectionFeedbackGenerator()

    private static var hapticEngine: CHHapticEngine?
    private static var engineRunning = false
    private static var lastEngineFailureAt: TimeInterval = -.infinity
    private static let engineRetryCooldown: TimeInterval = 4.0

    private static var tapPlayer: CHHapticPatternPlayer?
    private static var spacePlayer: CHHapticPatternPlayer?
    private static var modifierPlayer: CHHapticPatternPlayer?
    private static var backspacePlayer: CHHapticPatternPlayer?
    private static var deleteRepeatPlayer: CHHapticPatternPlayer?
    private static var suggestionPlayer: CHHapticPatternPlayer?
    private static var correctionPlayer: CHHapticPatternPlayer?

    /// Bind UIKit fallback generators to the keyboard's live view on iOS 17.5+ for lower-latency routing.
    static func attach(to view: UIView) {
        if #available(iOS 17.5, *) {
            rigid = UIImpactFeedbackGenerator(style: .rigid, view: view)
            medium = UIImpactFeedbackGenerator(style: .medium, view: view)
            light = UIImpactFeedbackGenerator(style: .light, view: view)
            soft = UIImpactFeedbackGenerator(style: .soft, view: view)
            selection = UISelectionFeedbackGenerator(view: view)
        }
        prepare()
    }

    /// Warm the Taptic Engine before the first key (on load and on every keyboard appearance).
    static func prepare() {
        ensureCoreHapticsReady()
        rigid.prepare()
        medium.prepare()
        light.prepare()
        selection.prepare()
    }

    /// Stop the persistent haptic engine when the keyboard hides so it draws zero power off-screen.
    static func suspend() {
        guard engineRunning, let engine = hapticEngine else { return }
        engineRunning = false
        engine.stop(completionHandler: nil)
    }

    static func play(_ feedback: KeyFeedback, at location: CGPoint? = nil, playAudioClick: Bool = false) {
        if playAudioClick {
            UIDevice.current.playInputClick()
        }
        if playCoreHaptic(feedback) { return }
        switch feedback {
        case .tap:
            impact(rigid, intensity: 0.62, at: location)
        case .space:
            impact(medium, intensity: 0.68, at: location)
        case .modifier:
            impact(medium, intensity: 0.78, at: location)
        case .backspace:
            impact(rigid, intensity: 0.70, at: location)
        case .deleteRepeat:
            impact(light, intensity: 0.44, at: location)
        case .suggestion:
            if #available(iOS 17.5, *), let location {
                selection.selectionChanged(at: location)
            } else {
                selection.selectionChanged()
            }
            selection.prepare()
        case .correction:
            impact(soft, intensity: 0.55, at: location)
        }
    }

    static func dictationStart() {
        impact(medium, intensity: 0.85, at: nil)
    }

    static func dictationStop() {
        impact(rigid, intensity: 0.9, at: nil)
    }

    /// The soft confirmation when a finished word is corrected.
    static func dictationLiveCorrected() {
        play(.correction)
    }

    // MARK: CoreHaptics

    private static func ensureCoreHapticsReady() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !engineRunning, now - lastEngineFailureAt < engineRetryCooldown { return }
        do {
            if hapticEngine == nil {
                let engine = try CHHapticEngine()
                engine.playsHapticsOnly = true
                // Keep warm while visible; `suspend()` stops it on `viewWillDisappear` for zero idle battery.
                engine.isAutoShutdownEnabled = false
                engine.stoppedHandler = { _ in
                    Task { @MainActor in
                        engineRunning = false
                    }
                }
                engine.resetHandler = {
                    Task { @MainActor in
                        engineRunning = false
                        rebuildPlayers()
                    }
                }
                hapticEngine = engine
                rebuildPlayers()
            }
            if !engineRunning {
                try hapticEngine?.start()
                engineRunning = true
            }
        } catch {
            engineRunning = false
            lastEngineFailureAt = now
        }
    }

    private static func rebuildPlayers() {
        guard let engine = hapticEngine else { return }
        // Crisp tactile switch click on letter keys (sharp, clean, immediate).
        tapPlayer = makeTransientPlayer(engine: engine, intensity: 0.68, sharpness: 0.94)
        // Stabilized spacebar: crisp actuation followed 10 ms later by subtle warm bottom-out body.
        spacePlayer = makePatternPlayer(
            engine: engine,
            events: [
                (time: 0.0, intensity: 0.72, sharpness: 0.62),
                (time: 0.010, intensity: 0.32, sharpness: 0.24),
            ]
        )
        // Solid deeper mechanical thock on Return, Shift, and page switches.
        modifierPlayer = makeTransientPlayer(engine: engine, intensity: 0.80, sharpness: 0.52)
        // Distinct crisp snap on initial Backspace.
        backspacePlayer = makeTransientPlayer(engine: engine, intensity: 0.66, sharpness: 0.78)
        // Rapid light ratcheting tick while holding Backspace.
        deleteRepeatPlayer = makeTransientPlayer(engine: engine, intensity: 0.36, sharpness: 0.96)
        // Clean light confirmation pop on suggestion tap or swipe commit.
        suggestionPlayer = makeTransientPlayer(engine: engine, intensity: 0.48, sharpness: 0.86)
        // Gentle low-sharpness nudge when autocorrect replaces a word.
        correctionPlayer = makeTransientPlayer(engine: engine, intensity: 0.42, sharpness: 0.30)
    }

    private static func makeTransientPlayer(
        engine: CHHapticEngine,
        intensity: Float,
        sharpness: Float
    ) -> CHHapticPatternPlayer? {
        makePatternPlayer(engine: engine, events: [(time: 0, intensity: intensity, sharpness: sharpness)])
    }

    private static func makePatternPlayer(
        engine: CHHapticEngine,
        events: [(time: TimeInterval, intensity: Float, sharpness: Float)]
    ) -> CHHapticPatternPlayer? {
        let hapticEvents = events.map { spec in
            CHHapticEvent(
                eventType: .hapticTransient,
                parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: spec.intensity),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: spec.sharpness),
                ],
                relativeTime: spec.time
            )
        }
        guard let pattern = try? CHHapticPattern(events: hapticEvents, parameters: []) else { return nil }
        return try? engine.makePlayer(with: pattern)
    }

    private static func playCoreHaptic(_ feedback: KeyFeedback) -> Bool {
        guard engineRunning, hapticEngine != nil else {
            // Never stall touchesBegan creating/starting CHHapticEngine synchronously; fire the instant
            // already-warm UIKit fallback now and re-warm CoreHaptics asynchronously off the touch turn.
            let now = ProcessInfo.processInfo.systemUptime
            if now - lastEngineFailureAt >= engineRetryCooldown,
               CHHapticEngine.capabilitiesForHardware().supportsHaptics {
                lastEngineFailureAt = now
                Task { @MainActor in
                    ensureCoreHapticsReady()
                }
            }
            return false
        }
        let player: CHHapticPatternPlayer? = switch feedback {
        case .tap: tapPlayer
        case .space: spacePlayer
        case .modifier: modifierPlayer
        case .backspace: backspacePlayer
        case .deleteRepeat: deleteRepeatPlayer
        case .suggestion: suggestionPlayer
        case .correction: correctionPlayer
        }
        guard let player else { return false }
        do {
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            engineRunning = false
            lastEngineFailureAt = ProcessInfo.processInfo.systemUptime
            return false
        }
    }

    // MARK: UIKit Fallback

    private static func impact(
        _ generator: UIImpactFeedbackGenerator,
        intensity: CGFloat,
        at location: CGPoint?
    ) {
        if #available(iOS 17.5, *), let location {
            generator.impactOccurred(intensity: intensity, at: location)
        } else {
            generator.impactOccurred(intensity: intensity)
        }
        // Re-prepare immediately so the Taptic Engine stays hot across rapid bursts.
        generator.prepare()
    }
}
