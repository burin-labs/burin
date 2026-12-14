import BurinCore
import SwiftUI

/// Muted ephemeral card that appears below the just-finished agent turn
/// to render a 3-line `agent_sitrep` summary (Harn v0.8.42+).
///
/// When the sitrep is unavailable (no provider key, empty transcript)
/// the same view renders a single muted message explaining *why*, so
/// the user can fix it without the UI silently swallowing the failure.
struct SitrepCardView: View {
    let card: SitrepCard

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if card.hasResult {
                ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let model = card.modelUsed, let provider = card.providerUsed {
                    Text("via \(provider), \(model)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 2)
                }
            } else {
                Text(card.unavailableMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .italic()
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(colorScheme == .dark ? 0.10 : 0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 0.5)
        )
        .padding(.horizontal, 8)
    }

    private var header: some View {
        HStack(spacing: 4) {
            Image(systemName: "sparkle")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text("sitrep")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .textCase(.uppercase)
        }
    }
}

#if DEBUG
struct SitrepCardView_Previews: PreviewProvider {
    static var previews: some View {
        VStack(spacing: 12) {
            SitrepCardView(card: SitrepCard(
                summary: "CURRENT STATE — investigating parser drift.\nWORK DONE — patched lexer.rs to handle the trailing newline.\nNEXT ACTION — re-run the conformance suite to confirm the fix.",
                lines: [
                    "CURRENT STATE — investigating parser drift.",
                    "WORK DONE — patched lexer.rs to handle the trailing newline.",
                    "NEXT ACTION — re-run the conformance suite to confirm the fix."
                ],
                providerUsed: "anthropic",
                modelUsed: "claude-haiku-4-5-20251001",
                skipped: false,
                reason: nil
            ))
            SitrepCardView(card: SitrepCard(
                summary: "",
                lines: [],
                providerUsed: nil,
                modelUsed: nil,
                skipped: true,
                reason: "no_available_provider"
            ))
        }
        .padding()
        .frame(width: 480)
    }
}
#endif
