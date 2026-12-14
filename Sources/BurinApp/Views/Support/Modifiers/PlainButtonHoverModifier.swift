//
//  PlainButtonHoverModifier.swift
//  burin
//
//  Shared hover chrome for `.buttonStyle(.plain)` buttons.
//  Adds a subtle background highlight and shadow on hover to give
//  interactive feedback consistent with macOS conventions.
//

import SwiftUI

struct PlainButtonHoverModifier: ViewModifier {
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: BurinCornerRadius.md, style: .continuous)
                    .fill(isHovered ? BurinColors.hoverFill : BurinColors.hoverFillIdle)
            )
            .animation(.easeOut(duration: 0.14), value: isHovered)
            .onHover { isHovered = $0 }
    }
}

extension View {
    func plainButtonHover() -> some View {
        modifier(PlainButtonHoverModifier())
    }
}
