// Shared footer for step sheets: a divider over a leading action and a trailing primary action.

import SwiftUI

struct BurinSheetFooter<Leading: View, Trailing: View>: View {
    /// Matches the sheet body's side inset so the buttons line up with its content.
    var horizontalPadding: CGFloat = BurinSpacing.xl
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: BurinSpacing.md) {
                leading
                Spacer(minLength: BurinSpacing.md)
                trailing
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, BurinSpacing.lg)
        }
        // A sheet's body may grow (optional rows appear); the footer keeps its height instead.
        .fixedSize(horizontal: false, vertical: true)
    }
}
