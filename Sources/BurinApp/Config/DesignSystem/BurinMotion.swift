import SwiftUI

/// The one owner of interface motion. Both answers are `nil` while the system Reduce Motion
/// setting or Burin's own switch is on, so `withAnimation(BurinMotion.quick)` and
/// `.animation(BurinMotion.standard, value:)` change state at once instead of moving.
/// `scripts/check-chrome-colors.harn` rejects new animation literals outside this directory.
enum BurinMotion {
    enum Speed: CaseIterable, Sendable {
        case quick
        case standard

        var duration: Double {
            switch self {
            case .quick: BurinControlTokens.motionQuickDuration
            case .standard: BurinControlTokens.motionStandardDuration
            }
        }
    }

    /// Feedback under the pointer: hover, press, and toggles.
    static var quick: Animation? { animation(.quick) }

    /// Content that expands, moves, or changes step.
    static var standard: Animation? { animation(.standard) }

    static func animation(
        _ speed: Speed,
        reduced: Bool = AccessibilityPreferences.shouldReduceMotion()
    ) -> Animation? {
        reduced ? nil : .easeOut(duration: speed.duration)
    }
}
