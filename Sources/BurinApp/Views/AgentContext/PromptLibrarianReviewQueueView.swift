//
//  PromptLibrarianReviewQueueView.swift
//  burin
//
//  Browser and review queue for prompt-librarian canonical-prefix fragments.
//

import AppKit
import SwiftUI
import BurinCore

struct PromptLibrarianReviewQueueView: View {
    let projectRoot: String
    @Binding var statusMessage: String?

    @StateObject private var model: PromptLibrarianWorkbenchModel
    @State private var searchText = ""
    @State private var draftTitle = ""
    @State private var draftTags = ""
    @State private var draftBody = ""

    init(projectRoot: String, statusMessage: Binding<String?>) {
        self.projectRoot = projectRoot
        self._statusMessage = statusMessage
        self._model = StateObject(wrappedValue: PromptLibrarianWorkbenchModel(projectRoot: projectRoot))
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                filterBar
                Divider()
                fragmentList
            }
            .frame(minWidth: 340, idealWidth: 390)

            detailPane
        }
        .onAppear(perform: reload)
        .onChange(of: model.selectedItemID) { _, _ in loadDraft() }
    }

    private var filterBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Search fragments or tags", text: $searchText)
                    .textFieldStyle(.burin)
                Button("Reload", action: reload)
            }
            HStack(spacing: 8) {
                metric("\(model.pendingProposals.count)", String(localized: "pending"))
                metric("\(model.library.count)", String(localized: "accepted"))
                metric("\(model.harvestedCount)", String(localized: "harvested"))
                Spacer()
            }
        }
        .padding(8)
    }

    private var fragmentList: some View {
        List(selection: $model.selectedItemID) {
            Section("Review Queue") {
                if filteredPending.isEmpty {
                    emptyRow(String(localized: "No pending fragments"))
                } else {
                    ForEach(filteredPending, id: \.id) { fragment in
                        fragmentRow(fragment, kind: .pending)
                            .tag(PromptLibrarianWorkbenchModel.itemID(
                                kind: .pending,
                                fragmentID: fragment.id
                            ) as String?)
                    }
                }
            }
            Section("Library") {
                if filteredLibrary.isEmpty {
                    emptyRow(String(localized: "No accepted fragments"))
                } else {
                    ForEach(filteredLibrary, id: \.id) { fragment in
                        fragmentRow(fragment, kind: .library)
                            .tag(PromptLibrarianWorkbenchModel.itemID(
                                kind: .library,
                                fragmentID: fragment.id
                            ) as String?)
                    }
                }
            }
        }
    }

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let fragment = model.selectedFragment, let kind = model.selectedKind {
                detailHeader(fragment, kind: kind)
                editorFields(fragment, kind: kind)
                evidencePanel(fragment)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No fragment selected")
                        .font(.burin(BurinFontSize.title, weight: .semibold))
                    Text("Accepted prompt fragments and k-means review proposals appear here.")
                        .font(.burin(BurinFontSize.body))
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
        }
        .padding()
        .frame(minWidth: 580)
    }

    private func detailHeader(
        _ fragment: PromptLibrarianFragment,
        kind: PromptLibrarianWorkbenchItemKind
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    statusBadge(kind == .pending ? "Pending" : "Accepted", tint: kind == .pending ? .orange : .green)
                    if model.isOptedOut(fragment) {
                        statusBadge(String(localized: "Opted out"), tint: .gray)
                    }
                }
                Text(fragment.id)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .textSelection(.enabled)
            }
            Spacer()
            actionButtons(fragment, kind: kind)
        }
    }

    private func actionButtons(
        _ fragment: PromptLibrarianFragment,
        kind: PromptLibrarianWorkbenchItemKind
    ) -> some View {
        HStack(spacing: 8) {
            Button("Save") { save(fragment, kind: kind) }
                .disabled(draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || draftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            if kind == .pending {
                Button("Accept") { accept(fragment) }
                Button("Reject", role: .destructive) { reject(fragment) }
                mergeMenu(fragment)
            } else {
                Button(model.isOptedOut(fragment) ? String(localized: "Opt In") : String(localized: "Opt Out")) {
                    setOptedOut(fragment, optedOut: !model.isOptedOut(fragment))
                }
                Button("Inject to Chat") { inject(fragment) }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                    .help("Insert this fragment into the chat input")
                Button("Copy Block") { copyInjectionBlock(fragment) }
            }
        }
    }

    private func mergeMenu(_ proposal: PromptLibrarianFragment) -> some View {
        Menu("Merge Into") {
            if model.library.isEmpty {
                Text("No accepted fragments")
            } else {
                ForEach(model.library, id: \.id) { target in
                    Button(target.title) { merge(proposal, into: target) }
                }
            }
        }
    }

    private func editorFields(
        _ fragment: PromptLibrarianFragment,
        kind: PromptLibrarianWorkbenchItemKind
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title", text: $draftTitle)
                .textFieldStyle(.burin)
            TextField("Tags, comma separated", text: $draftTags)
                .textFieldStyle(.burin)
            HStack(spacing: 8) {
                metadataPill(String(localized: "\(model.supportCount(for: fragment)) evidence"), tint: .secondary)
                metadataPill(String(localized: "\(fragment.tokenBudget) tokens"), tint: .secondary)
                if let tokensSaved = fragment.tokensSaved {
                    metadataPill(String(localized: "\(tokensSaved) saved"), tint: .secondary)
                }
                if kind == .pending {
                    metadataPill(fragment.provenance, tint: .orange)
                }
                Spacer()
            }
            TextEditor(text: $draftBody)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .background(BurinColors.sectionBackground)
                .continuousCornerRadius(BurinCornerRadius.sm)
        }
    }

    private func evidencePanel(_ fragment: PromptLibrarianFragment) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Evidence")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .help(model.evidenceSummary(for: fragment))
                Spacer()
            }
            if let score = model.score(for: fragment) {
                Text("Injected \(score.injectionCount) time(s), overridden \(score.overrideCount) time(s), score \(score.score.formatted(.number.precision(.fractionLength(2)))).")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
            if let members = fragment.members, !members.isEmpty {
                ForEach(members, id: \.self) { member in
                    Text(member)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                }
            } else {
                Text("No source conversation IDs recorded for this fragment.")
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.secondary)
            }
        }
        .padding(10)
        .background(BurinColors.sectionBackground)
        .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func fragmentRow(
        _ fragment: PromptLibrarianFragment,
        kind: PromptLibrarianWorkbenchItemKind
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(fragment.title)
                    .font(.burin(BurinFontSize.body, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text("\(model.supportCount(for: fragment))")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
                    .foregroundColor(BurinColors.accent)
            }
            Text(fragment.body)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .lineLimit(2)
            HStack(spacing: 6) {
                statusBadge(kind == .pending ? "Pending" : "Accepted", tint: kind == .pending ? .orange : .green)
                if model.isOptedOut(fragment) {
                    statusBadge(String(localized: "Opted out"), tint: .gray)
                }
                if !fragment.tags.isEmpty {
                    metadataPill(fragment.tags.joined(separator: ", "), tint: .secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .help(model.evidenceSummary(for: fragment))
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.secondary)
    }

    private func metric(_ value: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(value)
                .font(.burin(BurinFontSize.label, weight: .semibold))
            Text(label)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        }
    }

    private func statusBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.85))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private func metadataPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.burin(BurinFontSize.label))
            .foregroundColor(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(tint.opacity(0.12))
            .continuousCornerRadius(BurinCornerRadius.sm)
    }

    private var filteredPending: [PromptLibrarianFragment] {
        filtered(model.pendingProposals)
    }

    private var filteredLibrary: [PromptLibrarianFragment] {
        filtered(model.library)
    }

    private func filtered(_ fragments: [PromptLibrarianFragment]) -> [PromptLibrarianFragment] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return fragments }
        return fragments.filter { fragment in
            [
                fragment.id,
                fragment.title,
                fragment.body,
                fragment.tags.joined(separator: " "),
                fragment.provenance
            ]
            .joined(separator: " ")
            .lowercased()
            .contains(query)
        }
    }

    private func reload() {
        Task { await reloadAsync() }
    }

    private func reloadAsync() async {
        do {
            try await model.reload()
            loadDraft()
            statusMessage = String(localized: "Loaded prompt librarian fragments.")
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func loadDraft() {
        guard let fragment = model.selectedFragment else {
            draftTitle = ""
            draftTags = ""
            draftBody = ""
            return
        }
        draftTitle = fragment.title
        draftTags = fragment.tags.joined(separator: ", ")
        draftBody = fragment.body
    }

    private func editedFragment(from fragment: PromptLibrarianFragment) -> PromptLibrarianFragment {
        var edited = fragment
        edited.title = draftTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.body = draftBody.trimmingCharacters(in: .whitespacesAndNewlines)
        edited.tags = draftTags
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        edited.tokenBudget = max(1, edited.body.count / 4)
        return edited
    }

    private func save(
        _ fragment: PromptLibrarianFragment,
        kind: PromptLibrarianWorkbenchItemKind
    ) {
        Task {
            do {
                try await model.save(fragment: editedFragment(from: fragment), kind: kind)
                loadDraft()
                statusMessage = String(localized: "Saved \(fragment.id).")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func accept(_ fragment: PromptLibrarianFragment) {
        Task {
            do {
                try await model.accept(fragmentID: fragment.id)
                loadDraft()
                statusMessage = String(localized: "Accepted \(fragment.id).")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func reject(_ fragment: PromptLibrarianFragment) {
        Task {
            do {
                try await model.reject(fragmentID: fragment.id)
                loadDraft()
                statusMessage = String(localized: "Rejected \(fragment.id).")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func setOptedOut(_ fragment: PromptLibrarianFragment, optedOut: Bool) {
        Task {
            do {
                try await model.setOptedOut(fragmentID: fragment.id, optedOut: optedOut)
                statusMessage = optedOut
                    ? String(localized: "\(fragment.id) opted out.")
                    : String(localized: "\(fragment.id) opted in.")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func merge(_ proposal: PromptLibrarianFragment, into target: PromptLibrarianFragment) {
        Task {
            do {
                try await model.merge(proposalID: proposal.id, into: target.id)
                loadDraft()
                statusMessage = String(localized: "Merged \(proposal.id) into \(target.id).")
            } catch {
                statusMessage = error.localizedDescription
            }
        }
    }

    private func inject(_ fragment: PromptLibrarianFragment) {
        NotificationCenter.default.post(
            name: .insertPromptLibrarianFragment,
            object: nil,
            userInfo: [
                PromptLibrarianInjectionUserInfoKey.body: model.injectionBlock(for: fragment),
                PromptLibrarianInjectionUserInfoKey.fragmentID: fragment.id
            ]
        )
        statusMessage = String(localized: "Inserted \(fragment.id) into the chat input.")
    }

    private func copyInjectionBlock(_ fragment: PromptLibrarianFragment) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.injectionBlock(for: fragment), forType: .string)
        statusMessage = String(localized: "Copied \(fragment.id).")
    }
}
