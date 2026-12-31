// Shared product action for welcome actions and inline remedies.

import SwiftUI

struct BurinActionButton: View {
    let title: String
    var systemImage: String?
    var isProminent = false
    var isCompact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: BurinSpacing.xsm) {
                if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title)
                    // Side-by-side actions keep one height: a long title
                    // truncates instead of wrapping to a second line.
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .buttonStyle(BurinButtonStyle(role: isProminent ? .primary : .standard))
        .controlSize(isCompact ? .small : .regular)
    }
}
