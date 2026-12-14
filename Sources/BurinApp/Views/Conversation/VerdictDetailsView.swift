import SwiftUI
import BurinCore

/// A verify result in plain words, with the typed facts behind "Show details".
struct VerdictDetailsView: View {
    let verdict: RunVerdict
    @State private var showDetails = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verdict.headline)
                .font(AgentTypography.font(11, minimum: 10))
                .foregroundColor(.primary)
            if !verdict.details.isEmpty {
                DisclosureGroup("Show details", isExpanded: $showDetails) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(verdict.details, id: \.label) { detail in
                            Text("\(detail.label): \(detail.value)")
                                .font(AgentTypography.font(10, minimum: 9))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.top, 2)
                }
                .font(AgentTypography.font(10, minimum: 9))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
        .continuousCornerRadius(BurinCornerRadius.sm)
    }
}

/// The status glyph for a typed verdict: a pass is green, only a failure is red,
/// and a check that could not establish either way is a warning.
struct VerdictStatusIcon: View {
    let kind: RunVerdict.Kind

    var body: some View {
        switch kind {
        case .verified:
            glyph("checkmark.circle.fill", .green)
        case .failed:
            glyph("xmark.circle.fill", .red)
        case .unverified:
            glyph("exclamationmark.triangle.fill", .orange)
        }
    }

    private func glyph(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .font(AgentTypography.font(10, minimum: 9))
            .foregroundColor(color)
    }
}

extension RunVerdict {
    /// The typed verdict of a finished verify call. A verifier still running in
    /// the background has none, and keeps its live card until it ends.
    static func forToolCall(_ entry: ToolCallEntry) -> RunVerdict? {
        guard ToolPresentation.canonicalName(entry.name) == "verify", entry.lifecycle == .completed,
              entry.command?.isBackgroundRunning != true else { return nil }
        return RunVerdict(rawOutput: entry.rawOutput)
    }
}
