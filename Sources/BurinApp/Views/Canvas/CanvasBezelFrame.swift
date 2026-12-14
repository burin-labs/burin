// CanvasBezelFrame.swift
// burin
//
// Decorative whiteboard/chalkboard frame around the canvas board.
// Light mode: warm beige/wood border. Dark mode: slate/chalk-green.
//

import SwiftUI

struct CanvasBezelFrame<Content: View>: View {
    @Environment(\.colorScheme) var colorScheme

    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            // Outer bezel gradient
            RoundedRectangle(cornerRadius: 12)
                .fill(bezelGradient)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(bezelBorderColor, lineWidth: 1.5)
                )
                .shadow(color: shadowColor, radius: 8, x: 0, y: 4)

            // Board inset
            content
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(10)
        }
    }

    private var bezelGradient: LinearGradient {
        if isDark {
            return LinearGradient(
                colors: [
                    Color(red: 0.16, green: 0.22, blue: 0.16),
                    Color(red: 0.10, green: 0.16, blue: 0.10)
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        } else {
            return LinearGradient(
                colors: [
                    Color(red: 0.82, green: 0.71, blue: 0.57),
                    Color(red: 0.72, green: 0.59, blue: 0.44)
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        }
    }

    private var bezelBorderColor: Color {
        isDark
            ? Color(red: 0.22, green: 0.30, blue: 0.22).opacity(0.6)
            : Color(red: 0.60, green: 0.48, blue: 0.34).opacity(0.8)
    }

    private var shadowColor: Color {
        isDark
            ? Color.black.opacity(0.5)
            : Color(red: 0.4, green: 0.3, blue: 0.2).opacity(0.35)
    }
}
