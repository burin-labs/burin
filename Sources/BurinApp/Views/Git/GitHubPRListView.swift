//
//  GitHubPRListView.swift
//  burin
//
//  Sidebar-style list of GitHub pull requests with filtering and selection.
//

import SwiftUI

// MARK: - PR list view

struct GitHubPRListView: View {
    @ObservedObject var gitHubService: GitHubService
    let projectRoot: String?
    @Binding var selectedPR: GitHubPR?

    @State private var filterState: PRState = .open
    @State private var filterAuthor: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()

            if gitHubService.isLoading {
                loadingView
            } else if let error = gitHubService.error {
                errorView(error)
            } else if gitHubService.pullRequests.isEmpty {
                emptyView
            } else {
                prList
            }
        }
        .task(id: projectRoot) {
            guard let projectRoot,
                  gitHubService.projectRoot != projectRoot || gitHubService.pullRequests.isEmpty else { return }
            await gitHubService.detectRepo(projectRoot: projectRoot)
            guard !Task.isCancelled else { return }
            await gitHubService.fetchPRs()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text(L10n.PullRequests.title)
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
                .foregroundColor(.primary)

            Spacer()

            Menu {
                ForEach(PRState.allCases, id: \.self) { state in
                    Button(action: {
                        filterState = state
                        refresh()
                                        }, label: {
                        HStack {
                            Text(state.rawValue.capitalized)
                            if filterState == state {
                                Image(systemName: "checkmark")
                            }
                        }
                    })
                }

                Divider()

                Button(L10n.PullRequests.clearAuthorFilter) {
                    filterAuthor = ""
                    refresh()
                }
                .disabled(filterAuthor.isEmpty)
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .chromeIcon(font: .burin(BurinFontSize.bodyLarge))
            }
            .chromeIconMenu()
            .accessibilityLabel(L10n.PullRequests.filterMenu)

            Button(action: refresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.burin(BurinFontSize.body))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .plainButtonHover()
            .help(L10n.PullRequests.refresh)
            .accessibilityLabel(L10n.PullRequests.refresh)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - PR list

    private var prList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(gitHubService.pullRequests) { pr in
                    PRRowView(pr: pr, isSelected: selectedPR?.id == pr.id)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selectedPR = pr
                        }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
        }
    }

    // MARK: - States

    private var loadingView: some View {
        VStack(spacing: 8) {
            Spacer()
            ProgressView()
                .scaleEffect(0.8)
            Text(L10n.PullRequests.loading)
                .font(.burin(BurinFontSize.body))
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func errorView(_ message: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.burin(BurinFontSize.iconPrimary))
                .foregroundColor(BurinColors.warning)
            Text(message)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
            Button(L10n.PullRequests.retry, action: refresh)
                .font(.burin(BurinFontSize.body))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var emptyView: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "tray")
                .font(.burin(BurinFontSize.iconPrimary))
                .foregroundColor(.secondary)
            Text(L10n.PullRequests.empty)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(.secondary)
            Text(L10n.PullRequests.emptyForState(filterState.rawValue))
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary.opacity(0.7))
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Actions

    private func refresh() {
        Task {
            await gitHubService.fetchPRs(
                state: filterState,
                author: filterAuthor.isEmpty ? nil : filterAuthor
            )
        }
    }
}

// MARK: - PR row view

struct PRRowView: View {
    let pr: GitHubPR
    let isSelected: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.pull")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(pr.state == "open" ? BurinColors.success : BurinColors.accent)

                Text("#\(pr.number)")
                    .font(.burin(BurinFontSize.label, weight: .bold))
                    .foregroundColor(.secondary)

                if pr.isDraft {
                    Text(L10n.PullRequests.draft)
                        .font(.burin(BurinFontSize.micro, weight: .bold))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(BurinColors.border)
                        .continuousCornerRadius(BurinCornerRadius.xs)
                }

                Spacer()

                Text(GitHubRelativeTime.compact(pr.updatedAt))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary.opacity(0.7))
            }

            Text(pr.title)
                .font(.burin(BurinFontSize.body, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(2)

            HStack(spacing: 6) {
                Text(pr.user.login)
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)

                if let labels = pr.labels {
                    ForEach(labels.prefix(3)) { label in
                        LabelPill(label: label)
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isSelected ? BurinColors.accentOverlay : Color.clear)
        .continuousCornerRadius(BurinCornerRadius.md)
    }
}

// MARK: - Label pill

struct LabelPill: View {
    let label: GitHubLabel

    var body: some View {
        Text(label.name)
            .font(.burin(BurinFontSize.micro, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(labelColor)
            .continuousCornerRadius(BurinCornerRadius.xs)
    }

    private var labelColor: Color {
        guard label.color.count == 6,
              let hex = UInt(label.color, radix: 16) else {
            return BurinColors.textMuted
        }
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}
