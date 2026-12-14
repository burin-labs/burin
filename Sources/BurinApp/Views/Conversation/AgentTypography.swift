//
//  AgentTypography.swift
//  burin
//
//  Shared typography helpers for the agent/chat sidebar.
//  Keeps the assistant pane aligned with the editor zoom setting.
//

import SwiftUI

enum AgentTypography {
    private static var zoomDelta: CGFloat {
        BurinUIFontScale.adjustment(for: .agentTranscript)
    }

    static func size(_ base: CGFloat, minimum: CGFloat? = nil) -> CGFloat {
        max(minimum ?? max(9, base - 1), base + zoomDelta)
    }

    static func font(
        _ base: CGFloat,
        weight: Font.Weight = .regular,
        design: Font.Design = .default,
        minimum: CGFloat? = nil
    ) -> Font {
        .system(size: size(base, minimum: minimum), weight: weight, design: design)
    }
}

/// The one avatar convention for chat bubbles: the glyph sits in a fixed square
/// whose top edge is the bubble's top edge (`HStack(alignment: .top)`), so a
/// one-line reply and a long one carry the avatar in the same place.
struct ChatAvatar: View {
    static let side: CGFloat = 24

    let systemName: String
    let tint: Color

    var body: some View {
        Image(systemName: systemName)
            .font(AgentTypography.font(13, minimum: 12))
            .foregroundColor(tint)
            .frame(width: Self.side, height: Self.side, alignment: .center)
            .accessibilityHidden(true)
    }
}
