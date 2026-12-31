//
//  SettingsView+Search.swift
//  burin
//
//  Spotlight-style Settings search results, empty state, and deep-link navigation.
//

import BurinCore
import SwiftUI

extension SettingsView {
    @ViewBuilder
    var settingsDetailPane: some View {
        if settingsSearchSelection.showsEmptyState {
            settingsSearchEmptyDetail
        } else {
            ScrollViewReader { proxy in
                VStack(alignment: .leading, spacing: 0) {
                    Text(selectedSettingsTab.title)
                        .font(.burin(BurinFontSize.title, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, BurinSpacing.xl)
                        .padding(.top, BurinSpacing.lg)

                    Form {
                        settingsContent(for: selectedSettingsTab)
                    }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
                    // A new page is a new form, so it opens at its top.
                    .id(selectedSettingsTab)
                    .environment(
                        \.settingsHighlightedRowID,
                        settingsSearchSelection.highlightedRowID
                    )
                }
                .onChange(of: settingsSearchSelection.highlightedRowID) { _, rowID in
                    scrollSettingsSearch(proxy: proxy, to: rowID)
                }
                .onChange(of: settingsHighlightToken) { _, _ in
                    scrollSettingsSearch(
                        proxy: proxy,
                        to: settingsSearchSelection.highlightedRowID
                    )
                }
                .onAppear {
                    if let rowID = settingsSearchSelection.highlightedRowID {
                        scrollSettingsSearch(proxy: proxy, to: rowID)
                    } else if let rowID = initialDestination.rowID {
                        DispatchQueue.main.async {
                            proxy.scrollTo(rowID, anchor: initialDestination.anchor)
                        }
                    }
                }
            }
        }
    }

    var settingsSidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            settingsSearchField
            if settingsSearchSelection.isSearching {
                ScrollViewReader { proxy in
                    ScrollView { settingsSearchResultsList }
                        .onChange(of: settingsSearchSelection.selectedHit?.rowID) { _, rowID in
                            if let rowID { proxy.scrollTo(rowID) }
                        }
                }
            } else {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    settingsSidebarButton(tab)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
        .padding(.horizontal, SettingsSidebarLabelMetrics.sidebarHorizontalPadding)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            settingsSearchSelection.isSearching ? String(localized: "Settings search results") : L10n.Settings.categories
        )
    }

    var settingsSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField("Search settings", text: $settingsSearchQuery)
                .textFieldStyle(.plain)
                .focused($isSettingsSearchFieldFocused)
                .onSubmit { confirmSettingsSearchSelection() }
                .accessibilityLabel("Search settings")
            if settingsSearchSelection.isSearching {
                Button {
                    clearSettingsSearch(restoreFocus: true)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear settings search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(BurinColors.surfaceSubtle)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    @ViewBuilder
    var settingsSearchResultsList: some View {
        if !settingsSearchSelection.hits.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(settingsSearchSelection.hits.enumerated()), id: \.element.rowID) { offset, hit in
                    settingsSearchResultButton(hit, index: offset)
                }
            }
            .focusable()
            .onMoveCommand { direction in
                handleSettingsSearchMove(direction)
            }
        }
    }

    var settingsSearchEmptyDetail: some View {
        Text("No settings found")
            .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityAddTraits(.isHeader)
    }

    func settingsSearchResultButton(_ hit: SettingsSearchHit, index: Int) -> some View {
        let selected = settingsSearchSelection.selectedIndex == index
        return Button {
            settingsSearchSelection.selectedIndex = index
            settingsSearchSelection.highlightedRowID = hit.rowID
            activateSettingsSearchHit(announce: true)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(hit.title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .foregroundColor(selected ? BurinColors.accent : .primary)
                    .lineLimit(1)
                Text(SettingsSearchCorpus.breadcrumb(for: hit))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if !hit.help.isEmpty {
                    Text(hit.help)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary.opacity(0.9))
                        .lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(selected ? BurinColors.accentMuted : Color.clear)
            .continuousCornerRadius(BurinCornerRadius.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(hit.title), \(SettingsSearchCorpus.breadcrumb(for: hit))")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    func refreshSettingsSearchSelection(query: String) {
        let previous = settingsSearchSelection.highlightedRowID
        settingsSearchSelection = SettingsSearchNavigation.selection(
            for: query,
            index: settingsSearchIndex,
            previousSelectedRowID: previous
        )
        if let hit = settingsSearchSelection.selectedHit {
            selectedSettingsTab = SettingsTab(rowID: hit.rowID, category: hit.item.category)
            settingsHighlightToken += 1
        }
    }

    func confirmSettingsSearchSelection() {
        settingsSearchSelection = SettingsSearchNavigation.confirmSelection(settingsSearchSelection)
        activateSettingsSearchHit(announce: true)
    }

    func activateSettingsSearchHit(announce: Bool) {
        guard let hit = settingsSearchSelection.selectedHit else { return }
        selectedSettingsTab = SettingsTab(rowID: hit.rowID, category: hit.item.category)
        settingsSearchSelection.highlightedRowID = hit.rowID
        settingsHighlightToken += 1
        if announce {
            AccessibilityNotification.Announcement(
                SettingsSearchNavigation.announcement(for: hit)
            ).post()
        }
    }

    func clearSettingsSearch(restoreFocus: Bool) {
        settingsSearchQuery = ""
        settingsSearchSelection = SettingsSearchSelection(
            query: "",
            hits: [],
            selectedIndex: 0,
            highlightedRowID: nil
        )
        if restoreFocus {
            isSettingsSearchFieldFocused = true
        }
    }

    func settingsSidebarButton(_ tab: SettingsTab) -> some View {
        let selected = selectedSettingsTab == tab
        let hovered = hoveredSidebarTab == tab && !selected
        let selectedTrait: AccessibilityTraits = selected ? .isSelected : []
        let foreground: Color = selected ? BurinColors.accent : (hovered ? .primary : .secondary)
        let background: Color = selected
            ? BurinColors.accentMuted
            : (hovered ? BurinColors.accent.opacity(0.12) : .clear)
        return Button(action: { selectedSettingsTab = tab }, label: {
            HStack(spacing: SettingsSidebarLabelMetrics.iconTitleSpacing) {
                Image(systemName: tab.icon)
                    .font(.burin(BurinFontSize.body))
                    .frame(width: SettingsSidebarLabelMetrics.iconColumnWidth)
                // One line; a localization that overflows still has its full tooltip.
                Text(tab.title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .foregroundColor(foreground)
            .padding(.horizontal, SettingsSidebarLabelMetrics.buttonHorizontalPadding)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(background)
            .continuousCornerRadius(BurinCornerRadius.sm)
        })
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                hoveredSidebarTab = tab
            } else if hoveredSidebarTab == tab {
                hoveredSidebarTab = nil
            }
        }
        .animation(BurinMotion.quick, value: hovered)
        .help(tab.title)
        .accessibilityAddTraits(selectedTrait)
    }

    private func handleSettingsSearchMove(_ direction: MoveCommandDirection) {
        let delta: Int
        switch direction {
        case .up: delta = -1
        case .down: delta = 1
        default: return
        }
        settingsSearchSelection = SettingsSearchNavigation.moveSelection(
            settingsSearchSelection,
            delta: delta
        )
        activateSettingsSearchHit(announce: true)
    }

    private func scrollSettingsSearch(proxy: ScrollViewProxy, to rowID: String?) {
        guard let rowID else { return }
        DispatchQueue.main.async {
            withAnimation(BurinMotion.standard) {
                proxy.scrollTo(rowID, anchor: .center)
            }
        }
    }
}
