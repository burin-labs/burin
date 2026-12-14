//
//  DayPlanPanelView.swift
//  burin
//
//  SwiftUI sheet that lets the user edit an AI-inferred markdown plan before
//  handing the projected PlanArtifact off to an agent session.
//

import SwiftUI
import BurinCore

struct DayPlanPanelView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var viewModel: DayPlanPanelViewModel
    @StateObject private var mentionManager = MentionAutocompleteManager()
    @FocusState private var editorFocused: Bool

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Day Plan")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { dismiss() }
                    }
                    ToolbarItem {
                        Picker("Richness", selection: $viewModel.markdownRichness) {
                            ForEach(MarkdownPlanRichness.allCases, id: \.self) { richness in
                                Text(richness.displayTitle).tag(richness)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 220)
                    }
                    ToolbarItem {
                        Button {
                            Task {
                                await viewModel.inferMarkdown(
                                    title: viewModel.markdownProjection.title
                                )
                            }
                        } label: {
                            Label("Infer", systemImage: "wand.and.stars")
                        }
                        .disabled(viewModel.isInferringMarkdown)
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    footer
                }
        }
        .frame(minWidth: 560, minHeight: 480)
        .onAppear {
            mentionManager.setProjectRoot(viewModel.projectRoot)
            mentionManager.activate(
                onSelectResult: selectMention,
                onSubmit: {},
                onInsertNewline: insertNewline
            )
        }
        .onDisappear {
            mentionManager.deactivate()
        }
        .onChange(of: editorFocused) { _, focused in
            mentionManager.isInputFocused = focused
        }
        .onChange(of: viewModel.projectRoot) { _, projectRoot in
            mentionManager.setProjectRoot(projectRoot)
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if viewModel.markdownText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           viewModel.plan == nil,
           viewModel.isInferringMarkdown {
            ProgressView("Composing day plan...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                header(title: viewModel.markdownProjection.title)
                Divider()
                markdownEditor
                parsedPreview
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
    }

    private func header(title: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Objective")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(title.isEmpty ? "(no objective)" : title)
                .font(.title3)
                .fontWeight(.semibold)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "calendar.badge.exclamationmark")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No executable steps")
                .font(.headline)
            Text("The agent needs at least one top-level task.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 32)
    }

    private var markdownEditor: some View {
        ZStack(alignment: .bottomLeading) {
            TextEditor(text: $viewModel.markdownText)
                .font(.system(size: 12, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(Color(nsColor: .textBackgroundColor))
                .focused($editorFocused)
                .frame(minHeight: 240)
                .overlay {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(Color.secondary.opacity(0.18), lineWidth: 1)
                }
                .onChange(of: viewModel.markdownText) {
                    viewModel.markdownDidChange()
                    mentionManager.checkForMention(in: viewModel.markdownText)
                }

            MentionPopupView(manager: mentionManager, onSelect: selectMention)
                .frame(maxWidth: 360, alignment: .leading)
                .padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var parsedPreview: some View {
        let projection = viewModel.markdownProjection
        if projection.steps.isEmpty {
            emptyState
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Execution order")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(Array(projection.steps.enumerated()), id: \.element.id) { index, step in
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(index + 1).")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 22, alignment: .trailing)
                        Text(step.content)
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            let stepCount = viewModel.markdownProjection.steps.count
            Text("Steps: \(stepCount)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                viewModel.markdownDidChange()
                viewModel.handToAgent()
                dismiss()
            } label: {
                Label("Hand to agent", systemImage: "paperplane.fill")
            }
            .keyboardShortcut(.defaultAction)
            .disabled(viewModel.markdownProjection.steps.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func selectMention() {
        mentionManager.selectTopResult(inputText: &viewModel.markdownText)
        viewModel.markdownDidChange()
    }

    private func selectMention(index: Int) {
        mentionManager.selectResult(at: index, inputText: &viewModel.markdownText)
        viewModel.markdownDidChange()
    }

    private func insertNewline() {
        viewModel.markdownText.append("\n")
        viewModel.markdownDidChange()
    }
}

#if DEBUG
#Preview("Three-root fixture") {
    DayPlanPanelView(
        viewModel: DayPlanPanelViewModel(plan: DayPlanFixture.threeRoot3Item())
    )
}

#Preview("Loading") {
    DayPlanPanelView(viewModel: DayPlanPanelViewModel())
}
#endif
