//
//  DelegatedTaskReviewView+Actions.swift
//  burin
//
//  Bottom action bar for the delegated-task review surface. Hosts the strategy
//  picker, commit/PR metadata fields, and the Apply / Export / Open PR buttons.
//

import SwiftUI

struct DelegatedTaskReviewActionsView: View {
    @ObservedObject var model: DelegatedTaskReviewModel
    @State private var showingPullRequestSheet = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 16) {
                strategyColumn
                Divider().frame(height: 80)
                commitMessageColumn
                Spacer()
                actionsColumn
            }
            inProgressBanner
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.7))
        .sheet(isPresented: $showingPullRequestSheet) {
            DelegatedTaskPullRequestSheet(model: model, isPresented: $showingPullRequestSheet)
        }
    }

    // MARK: - Strategy

    private var strategyColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.DelegatedReview.actionsHeader)
                .font(.burin(BurinFontSize.body, weight: .semibold))

            Picker(L10n.DelegatedReview.strategyLabel, selection: $model.strategy) {
                ForEach(ApplyStrategy.allCases, id: \.self) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 320)

            Text(model.strategy.explanation)
                .font(.burin(BurinFontSize.caption))
                .foregroundColor(.secondary)
                .frame(maxWidth: 320, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Commit message

    @ViewBuilder
    private var commitMessageColumn: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.DelegatedReview.commitMessageLabel)
                .font(.burin(BurinFontSize.body, weight: .semibold))

            TextField("", text: $model.commitMessage)
                .textFieldStyle(.burin)
                .frame(width: 360)
                .disabled(model.strategy == .cherryPick)
                .opacity(model.strategy == .cherryPick ? 0.5 : 1)
        }
    }

    // MARK: - Action buttons

    private var actionsColumn: some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack(spacing: 8) {
                Button(applyButtonLabel) {
                    Task { await model.apply() }
                }
                .buttonStyle(.burinPrimary)
                .controlSize(.regular)
                .disabled(applyDisabled)

                Button(L10n.DelegatedReview.exportPatch) {
                    Task { await model.exportPatch() }
                }
                .buttonStyle(.burinStandard)
                .controlSize(.regular)
                .disabled(model.actionInProgress != nil || model.hasUnreviewableMetadata)

                Button(L10n.DelegatedReview.openPullRequest) {
                    showingPullRequestSheet = true
                }
                .buttonStyle(.burinStandard)
                .controlSize(.regular)
                .disabled(model.actionInProgress != nil || model.hasUnreviewableMetadata)
            }
        }
    }

    private var applyButtonLabel: String {
        if case .apply = model.actionInProgress {
            return L10n.DelegatedReview.applying
        }
        return L10n.DelegatedReview.applyButton
    }

    private var applyDisabled: Bool {
        if model.actionInProgress != nil { return true }
        if model.hasUnreviewableMetadata { return true }
        if model.commits.isEmpty { return true }
        return false
    }

    @ViewBuilder
    private var inProgressBanner: some View {
        if let action = model.actionInProgress {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(label(for: action))
                    .font(.burin(BurinFontSize.caption))
                    .foregroundColor(.secondary)
            }
        }
    }

    private func label(for action: DelegatedTaskReviewModel.ActionKind) -> String {
        switch action {
        case .apply: return L10n.DelegatedReview.applying
        case .exportPatch: return L10n.DelegatedReview.exportingPatch
        case .openPullRequest: return L10n.DelegatedReview.openingPullRequest
        case .refresh: return L10n.DelegatedReview.refresh
        }
    }
}

// MARK: - PR sheet

struct DelegatedTaskPullRequestSheet: View {
    @ObservedObject var model: DelegatedTaskReviewModel
    @Binding var isPresented: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(L10n.DelegatedReview.openPullRequest)
                    .font(.burin(BurinFontSize.headline, weight: .semibold))
                Spacer()
                Button(L10n.DelegatedReview.dismiss) { isPresented = false }
                    .buttonStyle(.burinStandard)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            Form {
                Section {
                    LabeledContent(L10n.DelegatedReview.prTitleLabel) {
                        TextField("", text: $model.prTitle)
                            .textFieldStyle(.burin)
                    }
                    LabeledContent(L10n.DelegatedReview.prBodyLabel) {
                        TextEditor(text: $model.prBody)
                            .font(.burin(BurinFontSize.body))
                            .frame(minHeight: 160)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(Color.gray.opacity(0.3), lineWidth: 1)
                            )
                    }
                    Toggle(L10n.DelegatedReview.prDraftLabel, isOn: $model.prDraft)
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button(openPRButtonLabel) {
                    Task {
                        await model.openPullRequest()
                        if case .success = model.actionResult {
                            isPresented = false
                        }
                    }
                }
                .buttonStyle(.burinPrimary)
                .disabled(model.actionInProgress != nil)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .frame(width: 580, height: 460)
    }

    private var openPRButtonLabel: String {
        if case .openPullRequest = model.actionInProgress {
            return L10n.DelegatedReview.openingPullRequest
        }
        return L10n.DelegatedReview.openPullRequest
    }
}
