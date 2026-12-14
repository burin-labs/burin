import SwiftUI

struct SessionGoalBannerView: View {
    let goal: ActiveSessionGoal

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "scope")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 18, height: 18)

            VStack(alignment: .leading, spacing: 4) {
                Text("Goal")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)

                Text(goal.objective)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if let acceptance = goal.acceptance {
                    Text(acceptance)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let verifyCommand = goal.verifyCommand {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Verify")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(verifyCommand)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Color.accentColor.opacity(0.08))
        .overlay(
            Rectangle()
                .strokeBorder(Color.accentColor.opacity(0.16), lineWidth: 0.5)
        )
    }
}
