//
//  FlowPersonaAvatar.swift
//  burin
//
//  Shared persona color and avatar rendering for Flow review surfaces.
//

import SwiftUI

struct FlowPersonaAvatar: View {
    let persona: String
    let principal: String
    var size: CGFloat = 24

    var body: some View {
        Circle()
            .fill(Self.tint(for: persona))
            .overlay(
                Text(Self.initials(for: persona))
                    .font(.burin(size <= 24 ? BurinFontSize.caption : BurinFontSize.body, weight: .bold))
                    .foregroundColor(.white)
            )
            .frame(width: size, height: size)
            .help(L10n.FlowSliceReview.atomDisplay(persona, principal))
    }

    static func initials(for persona: String) -> String {
        let trimmed = persona.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "?" }
        let parts = trimmed.split(separator: "-")
        if parts.count >= 2,
           let head = parts.first?.first,
           let tail = parts.dropFirst().first?.first {
            return String([head, tail]).uppercased()
        }
        return String(trimmed.prefix(2)).uppercased()
    }

    static func tint(for persona: String) -> Color {
        var hasher = Hasher()
        hasher.combine(persona)
        let hash = abs(hasher.finalize())
        let hue = Double(hash % 360) / 360.0
        return Color(hue: hue, saturation: 0.55, brightness: 0.65)
    }
}
