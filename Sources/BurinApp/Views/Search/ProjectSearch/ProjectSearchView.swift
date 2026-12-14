//
//  ProjectSearchView.swift
//  burin
//

import SwiftUI

struct ProjectSearchView: View {
    @StateObject var searchModel = ProjectSearchModel()
    @Binding var isPresented: Bool
    @Binding var selectedFilePath: String?
    let projectRoot: String
    /// Called when user clicks "Edit all" to create a multibuffer
    var onEditAll: (([SearchResult], String) -> Void)?

    @State var showFilters: Bool = false
    @State var showReplaceConfirmation: Bool = false
    @FocusState var isSearchFieldFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            // Search header
            HStack(spacing: 8) {
                // Disclosure chevron for replace
                BurinIconButton(
                    title: L10n.Accessibility.toggleReplace,
                    systemImage: searchModel.showReplace ? "chevron.down" : "chevron.right",
                    help: searchModel.showReplace ? L10n.FindReplaceChrome.hideReplaceHint : L10n.FindReplaceChrome.showReplaceHint
                ) {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        searchModel.showReplace.toggle()
                    }
                }

                BurinSearchField(title: L10n.ProjectSearch.searchPlaceholder, text: $searchModel.query,
                                 focus: $isSearchFieldFocused)
                    .onSubmit { searchModel.search() }
                    .onChange(of: searchModel.query) { _, _ in
                        searchModel.search()
                    }

                // File type filter menu
                Menu {
                    Button(action: {
                        searchModel.selectedLanguageFilter = nil
                        searchModel.search()
                                        }, label: {
                        HStack {
                            if searchModel.selectedLanguageFilter == nil {
                                Image(systemName: "checkmark")
                            }
                            Text(L10n.ProjectSearch.allFiles)
                        }
                    })

                    Divider()

                    ForEach(searchModel.languageFilters) { filter in
                        Button(action: {
                            searchModel.selectedLanguageFilter = filter.id
                            searchModel.search()
                                                }, label: {
                            HStack {
                                if searchModel.selectedLanguageFilter == filter.id {
                                    Image(systemName: "checkmark")
                                }
                                Image(systemName: filter.icon)
                                Text(filter.displayName)
                            }
                        })
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: filterIcon)
                            .font(.burin(BurinFontSize.bodyLarge))
                        Text(filterLabel)
                            .font(.burin(BurinFontSize.bodyLarge))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(searchModel.selectedLanguageFilter != nil
                                  ? BurinColors.accentSubtle
                                  : Color(nsColor: .controlBackgroundColor))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(BurinColors.borderSubtle, lineWidth: 0.5)
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .accessibilityLabel(L10n.ProjectSearch.fileTypeFilter)
                .accessibilityHint(L10n.ProjectSearch.fileTypeFilterHint)
                .help(L10n.ProjectSearch.fileTypeFilterHint)

                if searchModel.isSearching {
                    ProgressView()
                        .controlSize(.small)
                }

                if searchModel.resultCount > 0 {
                    Text(resultSummary)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.gray)

                    if onEditAll != nil {
                        Button(action: {
                            onEditAll?(searchModel.results, searchModel.query)
                                                }, label: {
                            HStack(spacing: 3) {
                                Image(systemName: "rectangle.split.3x1")
                                    .font(.burin(BurinFontSize.caption))
                                Text(L10n.ProjectSearch.editAll)
                                    .font(.burin(BurinFontSize.label))
                            }
                        })
                        .buttonStyle(.plain)
                        .plainButtonHover()
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4)
                                .fill(BurinColors.accentSubtle)
                        )
                        .help(L10n.ProjectSearch.editAllHelp)
                        .accessibilityLabel(L10n.ProjectSearch.editAllHelp)
                        .accessibilityHint(L10n.ProjectSearch.editAllHint)
                    }
                }

                BurinIconButton(title: L10n.ProjectSearch.close, systemImage: "xmark",
                                help: L10n.ProjectSearch.closeHint) { isPresented = false }
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor))

            // Replace row
            if searchModel.showReplace {
                replaceRow
            }

            // Toggle buttons row
            HStack(spacing: 6) {
                BurinSearchOptions(caseSensitive: $searchModel.caseSensitive, wholeWord: $searchModel.wholeWord,
                                   useRegex: $searchModel.useRegex, onChange: searchModel.search)

                Spacer()

                // Include/exclude filter toggle
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showFilters.toggle()
                    }
                                }, label: {
                    Label(L10n.ProjectSearch.filters, systemImage: "line.3.horizontal.decrease.circle")
                        .foregroundStyle(filtersActive ? BurinColors.accent : .secondary)
                })
                .buttonStyle(BurinCompactButtonStyle(isSelected: filtersActive))
                .help(L10n.ProjectSearch.filtersHint)
                .accessibilityLabel(showFilters ? L10n.ProjectSearch.hideFilters : L10n.ProjectSearch.showFilters)
                .accessibilityHint(L10n.ProjectSearch.filtersHint)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor))

            // Include/exclude fields
            if showFilters {
                filterFields
            }

            Divider()

            // Results
            if searchModel.results.isEmpty && !searchModel.query.isEmpty && !searchModel.isSearching {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.burin(BurinFontSize.headline))
                        .foregroundColor(.gray.opacity(0.5))
                    Text(L10n.ProjectSearch.noResults)
                        .font(.burin(BurinFontSize.bodyLarge))
                        .foregroundColor(.gray)
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity)
            } else if !searchModel.results.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(groupedResults.keys.sorted(), id: \.self) { filePath in
                            if let fileResults = groupedResults[filePath] {
                                let isCollapsed = searchModel.collapsedFiles.contains(filePath)

                                // File header
                                HStack(spacing: 4) {
                                    BurinIconButton(title: isCollapsed ? "Expand matches" : "Collapse matches",
                                                    systemImage: isCollapsed ? "chevron.right" : "chevron.down",
                                                    help: isCollapsed ? "Show matches in this file" : "Hide matches in this file") {
                                        if isCollapsed {
                                            searchModel.collapsedFiles.remove(filePath)
                                        } else {
                                            searchModel.collapsedFiles.insert(filePath)
                                        }
                                    }

                                    let relPath = fileResults.first?.relativePath ?? filePath
                                    Image(systemName: LanguageRegistry.shared.icon(forFileName: relPath))
                                        .font(.burin(BurinFontSize.caption))
                                        .foregroundColor(LanguageRegistry.shared.iconColor(forFileName: relPath))
                                    Text(relPath)
                                        .font(.burin(BurinFontSize.label, weight: .semibold))
                                        .foregroundColor(BurinColors.accent)
                                        .lineLimit(1)
                                        .onTapGesture {
                                            selectedFilePath = fileResults.first?.filePath
                                        }
                                    Spacer()
                                    Text("\(fileResults.count)")
                                        .font(.burin(BurinFontSize.caption, weight: .medium))
                                        .foregroundColor(.gray)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(
                                            RoundedRectangle(cornerRadius: 3)
                                                .fill(BurinColors.surfaceSubtle)
                                        )
                                }
                                .padding(.horizontal, 10)
                                .padding(.top, 6)
                                .padding(.bottom, 2)

                                if !isCollapsed {
                                    ForEach(fileResults) { result in
                                        SearchResultRow(result: result)
                                            .contentShape(Rectangle())
                                            .onTapGesture {
                                                selectedFilePath = result.filePath
                                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                                    NotificationCenter.default.post(
                                                        name: .editorScrollToLine,
                                                        object: nil,
                                                        userInfo: ["filePath": result.filePath, "line": result.lineNumber]
                                                    )
                                                }
                                            }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 300)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            searchModel.projectRoot = projectRoot
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                isSearchFieldFocused = true
            }
        }
        .onDisappear { searchModel.cancel() }
    }

}

struct SearchResultRow: View {
    let result: SearchResult

    var body: some View {
        HStack(spacing: 4) {
            Text("\(result.lineNumber)")
                .font(.burin(BurinFontSize.caption, design: .monospaced))
                .foregroundColor(.gray)
                .frame(width: 30, alignment: .trailing)

            highlightedContent
                .font(.burin(BurinFontSize.label, design: .monospaced))
                .lineLimit(1)

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(Color.clear)
        .contentShape(Rectangle())
    }

    /// Render the exact match found by the worker, including regex and Unicode matches.
    @ViewBuilder
    private var highlightedContent: some View {
        let content = result.lineContent
        if let range = result.matchRange.flatMap({ Range($0, in: content) }) {
            (Text(String(content[..<range.lowerBound]))
             + Text(String(content[range])).foregroundColor(BurinColors.accent).bold()
             + Text(String(content[range.upperBound...])))
                .foregroundColor(.primary.opacity(0.8))
        } else {
            Text(content).foregroundColor(.primary.opacity(0.8))
        }
    }
}
