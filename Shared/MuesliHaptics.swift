import UIKit

/// The keyboard's haptics. The generators are made once and kept warm: making one per tap cost 15-30 ms before the
/// first buzz, which is most of a fast thumb's key press.
@MainActor
enum MuesliHaptics {
    enum KeyFeedback: Sendable {
        /// A letter, space or delete.
        case tap
        /// Shift, a page switch or return.
        case modifier
    }

    private static let light = UIImpactFeedbackGenerator(style: .light)
    private static let medium = UIImpactFeedbackGenerator(style: .medium)
    private static let rigid = UIImpactFeedbackGenerator(style: .rigid)
    private static let soft = UIImpactFeedbackGenerator(style: .soft)

    /// Warm the Taptic Engine before the first key, so the first tap is as crisp as the rest.
    static func prepare() {
        [light, medium, rigid, soft].forEach { $0.prepare() }
    }

    /// A letter, space or delete.
    static func keyTap() {
        impact(light, intensity: 0.55)
    }

    /// Shift, a page switch or return.
    static func keyModifier() {
        impact(medium, intensity: 0.65)
    }

    static func play(_ feedback: KeyFeedback) {
        switch feedback {
        case .tap: keyTap()
        case .modifier: keyModifier()
        }
    }

    static func dictationStart() {
        impact(medium, intensity: 0.85)
    }

    static func dictationStop() {
        impact(rigid, intensity: 0.9)
    }

    /// The soft confirmation when a finished word is corrected.
    static func dictationLiveCorrected() {
        impact(soft, intensity: 0.7)
    }

    private static func impact(_ generator: UIImpactFeedbackGenerator, intensity: CGFloat) {
        generator.impactOccurred(intensity: intensity)
        // Stay warm for the next tap instead of paying the wake-up again.
        generator.prepare()
    }
}
