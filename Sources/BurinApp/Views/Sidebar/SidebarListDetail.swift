//
//  SidebarListDetail.swift
//  burin
//

import SwiftUI

/// A list above the item it selects. The sidebar is too narrow for two readable
/// columns side by side, so every list-and-detail page in it stacks.
struct SidebarListDetail<List: View, Detail: View>: View {
    @ViewBuilder let list: () -> List
    @ViewBuilder let detail: () -> Detail

    var body: some View {
        VSplitView {
            list()
                .frame(maxWidth: .infinity, minHeight: 120, idealHeight: 260, maxHeight: .infinity)
            detail()
                .frame(maxWidth: .infinity, minHeight: 160, maxHeight: .infinity)
        }
    }
}

/// A count small enough for a tab badge. Past 99 it says so instead of stopping there.
func sidebarBadgeText(_ count: Int) -> String {
    count > 99 ? "99+" : "\(count)"
}
