import UIKit

/// The keyboard's tactile mechanical haptics and optional system key-click audio.
///
/// Uses always-warm, view-attached `UIImpactFeedbackGenerator`s (iOS 17.5+ touch-location routing) as the
/// primary actuation engine. Inside iOS keyboard extensions (`UIInputViewController`), CoreHaptics
/// (`CHHapticEngine`) is frequently suppressed or heavily attenuated by `hapticd` because the extension is
/// not the foreground app; UIKit's feedback generators are privileged for keyboard extensions, fire with
/// sub-2 ms latency when kept warm, and deliver crisp, unmistakable tactile actuation on every press:
/// - Letters: sharp, firm rigid click (`0.92`).
/// - Spacebar: fuller stabilized-bar medium thock (`1.0`).
/// - Modifiers (Shift / 123 / Return): deep heavy switch actuation (`0.88`).
/// - Backspace: crisp full-strength rigid snap (`1.0`) + rapid rigid ratchet on hold (`0.62`).
@MainActor
enum MuesliHaptics {
    enum KeyFeedback: Sendable {
        /// A letter or punctuation character key.
        case tap
        /// The stabilized spacebar: fuller mechanical thock.
        case space
        /// Shift, a page switch or Return.
        case modifier
        /// Initial Backspace press.
        case backspace
        /// Rapid ratcheting tick on held delete repeats.
        case deleteRepeat
        /// Crisp confirmation pop when tapping a suggestion pill or completing a swipe word.
        case suggestion
        /// Gentle soft nudge when autocorrect replaces a word.
        case correction
    }

    private static var rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static var medium = UIImpactFeedbackGenerator(style: .medium)
    private static var heavy = UIImpactFeedbackGenerator(style: .heavy)
    private static var soft = UIImpactFeedbackGenerator(style: .soft)

    /// Bind generators to the keyboard's live view on iOS 17.5+ for lowest-latency Taptic routing.
    static func attach(to view: UIView) {
        if #available(iOS 17.5, *) {
            rigid = UIImpactFeedbackGenerator(style: .rigid, view: view)
            medium = UIImpactFeedbackGenerator(style: .medium, view: view)
            heavy = UIImpactFeedbackGenerator(style: .heavy, view: view)
            soft = UIImpactFeedbackGenerator(style: .soft, view: view)
        }
        prepare()
    }

    /// Warm the Taptic Engine before the first key (on load and on every keyboard appearance).
    static func prepare() {
        rigid.prepare()
        medium.prepare()
        heavy.prepare()
        soft.prepare()
    }

    /// No persistent haptic engine runs off-screen; kept for lifecycle symmetry.
    static func suspend() {}

    static func play(_ feedback: KeyFeedback, at location: CGPoint? = nil, playAudioClick: Bool = false) {
        if playAudioClick {
            UIDevice.current.playInputClick()
        }
        switch feedback {
        case .tap:
            impact(rigid, intensity: 0.92, at: location)
        case .space:
            impact(medium, intensity: 1.0, at: location)
        case .modifier:
            impact(heavy, intensity: 0.88, at: location)
        case .backspace:
            impact(rigid, intensity: 1.0, at: location)
        case .deleteRepeat:
            impact(rigid, intensity: 0.62, at: location)
        case .suggestion:
            impact(medium, intensity: 0.78, at: location)
        case .correction:
            impact(soft, intensity: 0.80, at: location)
        }
    }

    static func dictationStart() {
        impact(medium, intensity: 0.95, at: nil)
    }

    static func dictationStop() {
        impact(heavy, intensity: 0.95, at: nil)
    }

    /// The soft confirmation when a finished word is corrected.
    static func dictationLiveCorrected() {
        play(.correction)
    }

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
