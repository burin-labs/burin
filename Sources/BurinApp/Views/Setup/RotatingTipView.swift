//
//  RotatingTipView.swift
//  burin
//
//  Rotating tips on the welcome screen. Shows one tip at a time,
//  cycling every 8 seconds. Can be disabled in Settings.
//

import SwiftUI

struct RotatingTipView: View {
    let colors: ThemeColors
    @State private var currentTipIndex = Int.random(in: 0..<RotatingTipView.tips.count)
    @State private var opacity: Double = 1.0

    static let tips: [(icon: String, text: String)] = [
        ("brain.head.profile", "Type /plan before complex tasks for a structured approach"),
        ("arrow.triangle.branch", "Tree-sitter provides accurate symbol extraction for TS, Go, and Rust"),
        ("hand.thumbsup", "Use /good or /bad to rate a conversation; ratings stay on this Mac"),
        ("rectangle.compress.vertical", "For larger files the agent reads a symbol outline first, then fetches only the parts it needs"),
        ("bolt", "After each edit, the agent checks the changed file for syntax errors"),
        ("gearshape.2", "Connect MCP servers in .burin/mcp.json for extended tool access"),
        ("keyboard", "Press ⇧⌘P for the command palette, ⌘B to toggle the AI panel"),
        ("paintbrush", "Switch themes in Settings — dark, light, or follow system"),
        ("arrow.uturn.backward", "Use /undo to revert the agent's last batch of edits")
    ]

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: Self.tips[currentTipIndex].icon)
                .font(.burin(BurinFontSize.subheadline))
                .foregroundColor(colors.panelAccent.opacity(0.6))
                .frame(width: 18)

            Text(Self.tips[currentTipIndex].text)
                .font(.burin(BurinFontSize.bodyLarge))
                .foregroundColor(colors.editorLineNumber.opacity(0.7))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 420)
        .opacity(opacity)
        .task {
            await rotateTips()
        }
    }

    @MainActor
    private func rotateTips() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { break }
            withAnimation(BurinMotion.standard) {
                opacity = 0
            }
            try? await Task.sleep(for: .seconds(BurinMotion.Speed.standard.duration))
            guard !Task.isCancelled else { break }
            currentTipIndex = (currentTipIndex + 1) % Self.tips.count
            withAnimation(BurinMotion.standard) {
                opacity = 1
            }
        }
    }
}
