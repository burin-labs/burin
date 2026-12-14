//
//  InstantTooltipModifier.swift
//  burin
//
//  Fast-appearing tooltip that shows after 0.4s hover (vs macOS default ~2s).
//  Uses a lightweight popover-style overlay anchored near the cursor.
//

import SwiftUI

struct InstantTooltipModifier: ViewModifier {
    let text: String
    let delay: TimeInterval

    @State private var isVisible = false
    @State private var hoverTimer: Timer?

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                if hovering {
                    hoverTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { _ in
                        DispatchQueue.main.async { isVisible = true }
                    }
                } else {
                    hoverTimer?.invalidate()
                    hoverTimer = nil
                    isVisible = false
                }
            }
            .overlay(alignment: .top) {
                if isVisible {
                    Text(text)
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        // swiftlint:disable:next no_raw_color_literal
                        .background(Color(nsColor: .darkGray).opacity(0.95))
                        .continuousCornerRadius(BurinCornerRadius.sm)
                        .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                        .fixedSize()
                        .offset(y: -28)
                        .allowsHitTesting(false)
                        .transition(.opacity.animation(.easeIn(duration: 0.1)))
                }
            }
    }
}

extension View {
    /// Shows a tooltip after a short hover delay (default 0.4s), much faster
    /// than macOS system tooltips (~2s).
    func tooltip(_ text: String, delay: TimeInterval = 0.4) -> some View {
        modifier(InstantTooltipModifier(text: text, delay: delay))
    }
}
