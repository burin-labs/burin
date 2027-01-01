// The sizes every view uses. Change them here. Fonts apply the zoom to
// `BurinFontSize` themselves; the other sizes include it, apart from lines.
import CoreGraphics

enum BurinCornerRadius {
    static var base: CGFloat { BurinZoom.shared.size(6) }
    static var lg: CGFloat { BurinZoom.shared.size(8) }
    static var md: CGFloat { BurinZoom.shared.size(6) }
    static var sm: CGFloat { BurinZoom.shared.size(4) }
    static var xl: CGFloat { BurinZoom.shared.size(12) }
    static var xlg: CGFloat { BurinZoom.shared.size(12) }
    static var xs: CGFloat { BurinZoom.shared.size(4) }
    static var xxs: CGFloat { BurinZoom.shared.size(4) }
}

enum BurinFontSize {
    static let body: CGFloat = 12
    static let bodyLarge: CGFloat = 12
    static let caption: CGFloat = 10
    static let code: CGFloat = 13
    static let headline: CGFloat = 14
    static let iconAction: CGFloat = 18
    static let iconHero: CGFloat = 32
    static let iconPrimary: CGFloat = 22
    static let label: CGFloat = 11
    static let micro: CGFloat = 10
    static let subheadline: CGFloat = 13
    static let title: CGFloat = 16
}

enum BurinSpacing {
    static var lg: CGFloat { BurinZoom.shared.size(16) }
    static var md: CGFloat { BurinZoom.shared.size(12) }
    static var sm: CGFloat { BurinZoom.shared.size(8) }
    static var xl: CGFloat { BurinZoom.shared.size(24) }
    static var xs: CGFloat { BurinZoom.shared.size(4) }
    static var xsm: CGFloat { BurinZoom.shared.size(6) }
    static var xxl: CGFloat { BurinZoom.shared.size(32) }
    static var xxs: CGFloat { BurinZoom.shared.size(2) }
}

enum BurinControlTokens {
    static let borderWidth: CGFloat = 1
    static var buttonCompactHorizontalInset: CGFloat { BurinZoom.shared.size(10) }
    static var buttonCompactVerticalInset: CGFloat { BurinSpacing.xs }
    static var buttonHorizontalInset: CGFloat { BurinZoom.shared.size(14) }
    static let buttonHoverOpacity: Double = 0.9
    static let buttonPressedOpacity: Double = 0.8
    static var buttonVerticalInset: CGFloat { BurinSpacing.xsm }
    static var checkboxCompactSide: CGFloat { BurinZoom.shared.size(13) }
    static let checkboxGlyphRatio: Double = 0.62
    static var checkboxLabelGap: CGFloat { BurinSpacing.xsm }
    static var checkboxSide: CGFloat { BurinZoom.shared.size(15) }
    static var chipCompactHorizontalInset: CGFloat { BurinSpacing.sm }
    static var chipHorizontalInset: CGFloat { BurinSpacing.md }
    static let chipHoverOpacity: Double = 0.5
    static let chipSelectedBorderOpacity: Double = 0.5
    static let destructiveBorderOpacity: Double = 0.5
    static let destructiveFillOpacity: Double = 0.12
    static let destructiveHoverOpacity: Double = 0.18
    static let destructivePressedOpacity: Double = 0.24
    static let disabledOpacity: Double = 0.45
    static var entryCompactVerticalInset: CGFloat { BurinZoom.shared.size(3) }
    static var entryVerticalInset: CGFloat { BurinZoom.shared.size(5) }
    static var fieldCompactHorizontalInset: CGFloat { BurinSpacing.xsm }
    static var fieldHorizontalInset: CGFloat { BurinSpacing.sm }
    static let focusRingGap: CGFloat = 1
    static let focusRingWidth: CGFloat = 2
    static let hairlineWidth: CGFloat = 0.5
    static var iconMinimumSide: CGFloat { BurinZoom.shared.size(14) }
    static let motionQuickDuration: Double = 0.12
    static let motionStandardDuration: Double = 0.2
    static let quietDisabledOpacity: Double = 0.4
    static var quietInset: CGFloat { BurinSpacing.xs }
    static let standardFillOpacity: Double = 0.5
    static var switchCompactHeight: CGFloat { BurinZoom.shared.size(15) }
    static var switchCompactWidth: CGFloat { BurinZoom.shared.size(26) }
    static var switchHeight: CGFloat { BurinZoom.shared.size(18) }
    static var switchLabelGap: CGFloat { BurinSpacing.sm }
    static var switchThumbInset: CGFloat { BurinSpacing.xxs }
    static var switchThumbShadowOffset: CGFloat { BurinZoom.shared.size(0.5) }
    static var switchThumbShadowRadius: CGFloat { BurinZoom.shared.size(0.5) }
    static var switchWidth: CGFloat { BurinZoom.shared.size(32) }
}
