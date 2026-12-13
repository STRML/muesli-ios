import CoreHaptics
import UIKit

/// The keyboard's haptics. Uses a pre-warmed `CHHapticEngine` (`playsHapticsOnly = true`, zero audio-session
/// impact) with pre-compiled transient players for sub-millisecond native keyboard ticks, seamlessly falling back
/// to a crisp `.rigid` `UIImpactFeedbackGenerator` with throttled `prepare()` when CoreHaptics is unavailable.
@MainActor
enum MuesliHaptics {
    enum KeyFeedback: Sendable {
        /// A letter, space or initial delete.
        case tap
        /// Shift, a page switch or return.
        case modifier
        /// Subtle fast tick on held delete repeats.
        case deleteRepeat
        /// Light crisp confirmation when tapping a suggestion pill.
        case suggestion
    }

    private static var rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static var medium = UIImpactFeedbackGenerator(style: .medium)
    private static var soft = UIImpactFeedbackGenerator(style: .soft)

    private static var lastPreparedAt: TimeInterval = 0
    private static let prepareThrottleInterval: TimeInterval = 1.5

    private static var hapticEngine: CHHapticEngine?
    private static var engineRunning = false
    private static var coreHapticsDisabled = false
    private static var tapPlayer: CHHapticPatternPlayer?
    private static var modifierPlayer: CHHapticPatternPlayer?
    private static var deleteRepeatPlayer: CHHapticPatternPlayer?
    private static var suggestionPlayer: CHHapticPatternPlayer?

    /// Bind UIKit fallback generators to the keyboard's live view on iOS 17.5+ for lower-latency routing.
    static func attach(to view: UIView) {
        if #available(iOS 17.5, *) {
            rigid = UIImpactFeedbackGenerator(style: .rigid, view: view)
            medium = UIImpactFeedbackGenerator(style: .medium, view: view)
            soft = UIImpactFeedbackGenerator(style: .soft, view: view)
        }
        prepare()
    }

    /// Warm the Taptic Engine before the first key (on load and on every keyboard appearance).
    static func prepare() {
        lastPreparedAt = ProcessInfo.processInfo.systemUptime
        ensureCoreHapticsReady()
        rigid.prepare()
    }

    static func play(_ feedback: KeyFeedback) {
        if playCoreHaptic(feedback) { return }
        switch feedback {
        case .tap: impact(rigid, intensity: 0.38)
        case .modifier: impact(rigid, intensity: 0.56)
        case .deleteRepeat: impact(rigid, intensity: 0.24)
        case .suggestion: impact(rigid, intensity: 0.32)
        }
    }

    static func dictationStart() {
        impact(medium, intensity: 0.85, alwaysPrepare: true)
    }

    static func dictationStop() {
        impact(rigid, intensity: 0.9, alwaysPrepare: true)
    }

    /// The soft confirmation when a finished word is corrected.
    static func dictationLiveCorrected() {
        impact(soft, intensity: 0.65)
    }

    // MARK: CoreHaptics

    private static func ensureCoreHapticsReady() {
        guard !coreHapticsDisabled, CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return }
        do {
            if hapticEngine == nil {
                let engine = try CHHapticEngine()
                engine.playsHapticsOnly = true
                engine.isAutoShutdownEnabled = true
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
            // Extensions without hardware haptic access fall back seamlessly to UIImpactFeedbackGenerator.
            coreHapticsDisabled = true
        }
    }

    private static func rebuildPlayers() {
        guard let engine = hapticEngine else { return }
        tapPlayer = makeTransientPlayer(engine: engine, intensity: 0.44, sharpness: 0.88)
        modifierPlayer = makeTransientPlayer(engine: engine, intensity: 0.60, sharpness: 0.72)
        deleteRepeatPlayer = makeTransientPlayer(engine: engine, intensity: 0.28, sharpness: 0.92)
        suggestionPlayer = makeTransientPlayer(engine: engine, intensity: 0.34, sharpness: 0.80)
    }

    private static func makeTransientPlayer(
        engine: CHHapticEngine,
        intensity: Float,
        sharpness: Float
    ) -> CHHapticPatternPlayer? {
        let event = CHHapticEvent(
            eventType: .hapticTransient,
            parameters: [
                CHHapticEventParameter(parameterID: .hapticIntensity, value: intensity),
                CHHapticEventParameter(parameterID: .hapticSharpness, value: sharpness),
            ],
            relativeTime: 0
        )
        guard let pattern = try? CHHapticPattern(events: [event], parameters: []) else { return nil }
        return try? engine.makePlayer(with: pattern)
    }

    private static func playCoreHaptic(_ feedback: KeyFeedback) -> Bool {
        guard !coreHapticsDisabled, CHHapticEngine.capabilitiesForHardware().supportsHaptics else { return false }
        if !engineRunning || hapticEngine == nil {
            ensureCoreHapticsReady()
        }
        guard engineRunning else { return false }
        let player: CHHapticPatternPlayer? = switch feedback {
        case .tap: tapPlayer
        case .modifier: modifierPlayer
        case .deleteRepeat: deleteRepeatPlayer
        case .suggestion: suggestionPlayer
        }
        guard let player else { return false }
        do {
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            engineRunning = false
            return false
        }
    }

    // MARK: UIKit Fallback

    private static func impact(
        _ generator: UIImpactFeedbackGenerator,
        intensity: CGFloat,
        alwaysPrepare: Bool = false
    ) {
        generator.impactOccurred(intensity: intensity)
        let now = ProcessInfo.processInfo.systemUptime
        if alwaysPrepare || now - lastPreparedAt >= prepareThrottleInterval {
            lastPreparedAt = now
            generator.prepare()
        }
    }
}
