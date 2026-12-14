//
//  HumanHypothesisCaptureView.swift
//  burin
//

import SwiftUI
import BurinCore

struct HumanHypothesisCaptureDraftFactory {
    static func empty(projectRoot: String, author: String = NSUserName()) -> HumanHypothesisDraft {
        HumanHypothesisDraft(
            author: author,
            scopeKind: .repo,
            scopeValue: repoScopeValue(projectRoot: projectRoot)
        )
    }

    static func draft(from notification: Notification, projectRoot: String, author: String = NSUserName()) -> HumanHypothesisDraft {
        let info = notification.userInfo ?? [:]
        let rawNote = (info["rawNote"] as? String) ?? (info["selectedText"] as? String) ?? ""
        let sourceKind = (info["sourceKind"] as? String) ?? "manual"
        let sourcePath = info["filePath"] as? String
        let sourceLine = info["line"] as? Int
        let sourceLabel = info["sourceLabel"] as? String
        let entryID = info["conversationEntryID"] as? String
        let scopeKind: HumanHypothesisScopeKind = sourcePath == nil ? .repo : .file
        let scopeValue = sourcePath.map { relativePath($0, projectRoot: projectRoot) }
            ?? repoScopeValue(projectRoot: projectRoot)
        let title = titleSeed(from: rawNote)
        return HumanHypothesisDraft(
            title: title,
            rawNote: rawNote,
            author: author,
            scopeKind: scopeKind,
            scopeValue: scopeValue,
            source: HumanHypothesisSourceReference(
                kind: sourceKind,
                label: sourceLabel,
                path: sourcePath.map { relativePath($0, projectRoot: projectRoot) },
                line: sourceLine,
                conversationEntryID: entryID,
                selectedText: rawNote
            )
        )
    }

    private static func repoScopeValue(projectRoot: String) -> String {
        let name = URL(fileURLWithPath: projectRoot).lastPathComponent
        return name.isEmpty ? projectRoot : name
    }

    private static func relativePath(_ path: String, projectRoot: String) -> String {
        let prefix = projectRoot.hasSuffix("/") ? projectRoot : projectRoot + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    private static func titleSeed(from rawNote: String) -> String {
        let normalized = HumanHypothesisDraft.normalizeText(rawNote)
        guard !normalized.isEmpty else { return "" }
        return String(normalized.prefix(72)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct HumanHypothesisCaptureObserverModifier: ViewModifier {
    let projectRoot: String?
    @Binding var draft: HumanHypothesisDraft
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .captureHumanHypothesis)) { notification in
                guard let root = projectRoot else { return }
                draft = HumanHypothesisCaptureDraftFactory.draft(
                    from: notification,
                    projectRoot: root
                )
                isPresented = true
            }
    }
}

struct HumanHypothesisCaptureSheet: View {
    @Environment(\.dismiss) private var dismiss

    let projectRoot: String
    let onSaved: (HumanHypothesisRecord) -> Void

    @State private var draft: HumanHypothesisDraft
    @State private var tagsText: String
    @State private var toolsText: String
    @State private var verificationText: String
    @State private var hasCheckback: Bool
    @State private var checkbackDate: Date
    @State private var hasExpiry: Bool
    @State private var expiryDate: Date
    @State private var isSaving = false
    @State private var statusMessage: String?

    private let store = HumanHypothesisStore()

    init(
        projectRoot: String,
        initialDraft: HumanHypothesisDraft,
        onSaved: @escaping (HumanHypothesisRecord) -> Void
    ) {
        self.projectRoot = projectRoot
        self.onSaved = onSaved
        _draft = State(initialValue: initialDraft)
        _tagsText = State(initialValue: initialDraft.scopeTags.joined(separator: "\n"))
        _toolsText = State(initialValue: initialDraft.suggestedTools.joined(separator: "\n"))
        _verificationText = State(initialValue: initialDraft.suggestedVerificationSteps.joined(separator: "\n"))
        _hasCheckback = State(initialValue: initialDraft.checkbackAt != nil)
        _checkbackDate = State(initialValue: initialDraft.checkbackAt ?? Date().addingTimeInterval(24 * 60 * 60))
        _hasExpiry = State(initialValue: initialDraft.expiresAt != nil)
        _expiryDate = State(initialValue: initialDraft.expiresAt ?? Date().addingTimeInterval(7 * 24 * 60 * 60))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Hypothesis") {
                    TextField("Title", text: $draft.title)
                    TextEditor(text: $draft.rawNote)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 120)
                        .proseWritingTools()
                    TextField("Author", text: $draft.author)
                }

                Section("Scope") {
                    Picker("Scope", selection: $draft.scopeKind) {
                        ForEach(HumanHypothesisScopeKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    TextField("Scope value", text: $draft.scopeValue)
                    TextEditor(text: $tagsText)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 56)
                }

                Section("Verification") {
                    Picker("Confidence", selection: $draft.confidence) {
                        ForEach(HumanHypothesisConfidence.allCases, id: \.self) { confidence in
                            Text(confidence.rawValue.capitalized).tag(confidence)
                        }
                    }
                    Picker("Risk", selection: $draft.riskLevel) {
                        ForEach(HumanHypothesisRiskLevel.allCases, id: \.self) { risk in
                            Text(risk.rawValue.capitalized).tag(risk)
                        }
                    }
                    Toggle("Checkback", isOn: $hasCheckback)
                    if hasCheckback {
                        DatePicker("Time", selection: $checkbackDate)
                    }
                    Toggle("Expires", isOn: $hasExpiry)
                    if hasExpiry {
                        DatePicker("Expiry", selection: $expiryDate)
                    }
                    TextEditor(text: $verificationText)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 72)
                    TextEditor(text: $toolsText)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 56)
                }

                Section("Destination") {
                    Picker("Privacy", selection: $draft.privacyClassification) {
                        ForEach(HumanHypothesisPrivacy.allCases, id: \.self) { privacy in
                            Text(privacy.displayName).tag(privacy)
                        }
                    }
                    Picker("Destination", selection: $draft.destination) {
                        ForEach(HumanHypothesisDestination.allCases, id: \.self) { destination in
                            Text(destination.displayName).tag(destination)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Capture Harn Hypothesis")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving..." : "Save") {
                        Task { await save() }
                    }
                    .disabled(isSaving || draft.rawNote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let statusMessage {
                    Text(statusMessage)
                        .font(.burin(BurinFontSize.label))
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(.bar)
                }
            }
            .frame(minWidth: 620, minHeight: 720)
        }
    }

    @MainActor
    private func save() async {
        isSaving = true
        defer { isSaving = false }
        draft.scopeTags = splitList(tagsText)
        draft.suggestedTools = splitList(toolsText)
        draft.suggestedVerificationSteps = splitList(verificationText)
        draft.checkbackAt = hasCheckback ? checkbackDate : nil
        draft.expiresAt = hasExpiry ? expiryDate : nil

        do {
            let record = try store.create(draft, workspaceRoot: projectRoot)
            onSaved(record)
            dismiss()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    private func splitList(_ text: String) -> [String] {
        HumanHypothesisDraft.normalizedList(
            text.components(separatedBy: CharacterSet(charactersIn: "\n,"))
        )
    }
}
