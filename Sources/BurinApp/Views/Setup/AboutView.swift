import Foundation
import AppKit
import SwiftUI

struct AboutView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: BurinSpacing.xl) {
            Image(nsImage: NSImage(named: "AppIcon") ?? NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: BurinSpacing.xxl * 2, height: BurinSpacing.xxl * 2)
                .accessibilityHidden(true)

            VStack(spacing: BurinSpacing.xs) {
                Text("Burin Code")
                    .font(.burin(BurinFontSize.title, weight: .semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                Text("Version \(appVersion)")
                    .font(.burin(BurinFontSize.body))
                    .foregroundStyle(.secondary)
                Text("Built by Burin Labs")
                    .font(.burin(BurinFontSize.label))
                    .foregroundStyle(.secondary)
            }

            if let notices = Self.acknowledgementsURL {
                Button("Acknowledgements") { NSWorkspace.shared.open(notices) }
                    .buttonStyle(.link)
                    .font(.burin(BurinFontSize.label))
            }

            Button("Done") { dismiss() }
                .buttonStyle(.burinPrimary)
                .keyboardShortcut(.defaultAction)
        }
        .padding(BurinSpacing.xxl)
        .frame(width: BurinSpacing.xxl * 10)
        .background(BurinColors.appBackground)
        .onExitCommand { dismiss() }
    }

    /// Release bundles include the third-party license notices.
    static var acknowledgementsURL: URL? {
        Bundle.main.url(forResource: "THIRD-PARTY-NOTICES", withExtension: "txt")
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "Development"
    }
}

#Preview {
    AboutView()
        .preferredColorScheme(.dark)
}
