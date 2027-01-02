//
//  BurinCornerRadius.swift
//  burin
//
//  Continuous-corner view modifier. Radii are in DesignMetrics.swift.
//

import SwiftUI

extension View {
    /// Clips with a continuous corner radius for Apple-native smoothing.
    func continuousCornerRadius(_ radius: CGFloat) -> some View {
        clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}
