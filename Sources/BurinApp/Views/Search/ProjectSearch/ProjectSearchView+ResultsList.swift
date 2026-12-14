//
//  ProjectSearchView+ResultsList.swift
//  burin
//

import SwiftUI

// MARK: - ProjectSearchView Replace & Filter Rows

extension ProjectSearchView {

    var replaceRow: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: 22)

            BurinSearchField(title: L10n.ProjectSearch.replace, text: $searchModel.replaceText,
                             systemImage: "arrow.right.arrow.left")

            BurinActionButton(title: L10n.ProjectSearch.replaceAll, isCompact: true) {
                showReplaceConfirmation = true
            }
            .disabled(!searchModel.canReplaceAll)
            .help("Replace all matches after a complete search. Narrow a capped search before replacing.")
            .alert(
                L10n.ProjectSearch.replaceAll,
                isPresented: $showReplaceConfirmation
            ) {
                Button(L10n.Common.cancel, role: .cancel) {}
                Button(L10n.ProjectSearch.replaceAction) {
                    searchModel.replaceAll()
                }
            } message: {
                Text(L10n.ProjectSearch.replaceConfirmation(occurrences: searchModel.resultCount, files: searchModel.fileCount))
            }

            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    var filterFields: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text(L10n.ProjectSearch.include)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(.gray)
                    .frame(width: 55, alignment: .trailing)
                BurinSearchField(title: L10n.ProjectSearch.includePlaceholder, text: $searchModel.includePattern)
                    .onSubmit { searchModel.search() }
                    .onChange(of: searchModel.includePattern) { _, _ in
                        searchModel.search()
                    }
            }
            HStack(spacing: 4) {
                Text(L10n.ProjectSearch.exclude)
                    .font(.burin(BurinFontSize.bodyLarge))
                    .foregroundColor(.gray)
                    .frame(width: 55, alignment: .trailing)
                BurinSearchField(title: L10n.ProjectSearch.excludePlaceholder, text: $searchModel.excludePattern)
                    .onSubmit { searchModel.search() }
                    .onChange(of: searchModel.excludePattern) { _, _ in
                        searchModel.search()
                    }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(nsColor: .controlBackgroundColor))
    }
}
