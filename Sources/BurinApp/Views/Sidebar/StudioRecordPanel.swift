//
//  StudioRecordPanel.swift
//  burin
//
//  Record a run: a task, a model and a check command, then Record. While it
//  runs, its progress and Stop; when it ends, the new run opens on the
//  timeline with its grade.
//

import BurinCore
import SwiftUI

struct StudioRecordPanel: View {
    @ObservedObject var store: TestbenchReplayStore
    @ObservedObject var fileSystem: FileSystemModel
    @ObservedObject var modelRegistry: ModelRegistry
    @State private var task = ""
    @State private var check = ""
    /// Whether the person changed the check command, so a resolved one never overwrites it.
    @State private var checkEdited = false
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            if let recording = store.recording, recording.isRunning {
                running(recording)
            } else {
                form
                if let recording = store.recording {
                    ended(recording)
                }
            }
        }
        .padding(BurinSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(BurinColors.surfaceSubtle)
        .borderBottom()
        .accessibilityIdentifier("studio.record.panel")
        .onChange(of: store.projectCheck, initial: true) { _, row in
            if !checkEdited { check = row?.studioCheckCommand ?? "" }
        }
    }

    /// The same trust action as the file tree's banner, so trusting here is
    /// recorded once for the agent's policy and the window alike.
    private var untrustedNote: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.xsm) {
            Text("This project isn't trusted, so the agent can read it but can't change its files.")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                fileSystem.trustCurrentWorkspace()
            } label: {
                Label("Trust this folder", systemImage: "checkmark.shield")
                    .font(.burin(BurinFontSize.label, weight: .semibold))
            }
            .buttonStyle(.burinStandard)
            .controlSize(.small)
            .accessibilityIdentifier("studio.record.trust")
        }
        .accessibilityIdentifier("studio.record.untrusted")
    }

    /// Where the check command came from, in the resolver's own words.
    private var checkSourceText: String {
        guard let row = store.projectCheck else {
            return checkEdited ? "" : String(localized: "Looking up how this project is checked…")
        }
        if checkEdited && check != row.studioCheckCommand {
            return String(localized: "Your command. Leave it empty to record with no check.")
        }
        guard row.studioCheckCommand != nil else {
            return String(localized: "Burin doesn't know how this project is checked, so the run gets No check unless you type a command.")
        }
        return row.originText
    }

    private var model: String { modelRegistry.selectedModel.id }

    private var form: some View {
        VStack(alignment: .leading, spacing: BurinSpacing.sm) {
            Text("Record a run")
                .font(.burin(BurinFontSize.bodyLarge, weight: .semibold))
            TextField("What should the agent do?", text: $task, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.burin)
                .accessibilityIdentifier("studio.record.task")
            TextField("Check command", text: Binding(
                get: { check },
                set: { check = $0; checkEdited = true }
            ), axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.burin)
                .help("The run passes when this command, such as make test, exits 0 in the agent's copy of the project.")
                .accessibilityIdentifier("studio.record.check")
            Text(checkSourceText)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("studio.record.checkSource")
            if let before = store.studioResult?.checkBefore, before.status == .passed, before.command == check {
                Text(StudioRunResult.checkPassedBeforeText + " "
                    + String(localized: "Type a check for this task, such as a test that fails today."))
                    .font(.burin(BurinFontSize.label))
                    .foregroundColor(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("studio.record.checkPassedBefore")
            }
            if store.projectRoot != nil, fileSystem.rootPath == store.projectRoot,
               fileSystem.workspaceTrustLevel != .trusted {
                untrustedNote
            }
            // Side by side when they fit; a narrow sidebar stacks them so the model's name stays whole.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: BurinSpacing.sm) {
                    modelPicker
                    Spacer(minLength: BurinSpacing.sm)
                    recordButton
                }
                VStack(alignment: .leading, spacing: BurinSpacing.sm) {
                    modelPicker
                    recordButton
                }
            }
        }
        .confirmationDialog(String(localized: "Record this run?"), isPresented: $confirming) {
            Button("Record") { store.recordRun(task: task, model: model, check: check) }
        } message: {
            Text(verbatim: [
                String(localized: "The agent works in a copy of the project, so your files don't change. Calls run live on \(modelRegistry.selectedModelDisplayName) and are billed like any run, up to your run spending limit. You can stop it at any time."),
                String(localized: "The recording keeps your prompts, the model's replies and every file the agent reads, including any passwords or keys in them. It isn't redacted, so check it before you share it.")
            ].joined(separator: "\n\n"))
        }
    }

    private var modelPicker: some View {
        CatalogModelPickerButton(
            modelRegistry: modelRegistry,
            projectRoot: store.projectRoot,
            accessibilityIdentifier: "studio.record.model",
            isProviderConfigured: ModelProviderStatus.isConfigured,
            wraps: true
        )
    }

    private var recordButton: some View {
        let reason = store.recordUnavailableReason(task: task, model: model)
        return Button(action: { confirming = true }, label: {
            Label("Record", systemImage: "record.circle")
        })
        .buttonStyle(.burinPrimary)
        .controlSize(.small)
        .fixedSize()
        .disabled(reason != nil)
        .help(reason ?? String(localized: "Run this task in a copy of the project and record it."))
        .accessibilityIdentifier("studio.record.start")
    }

    private func running(_ recording: StudioRecording) -> some View {
        HStack(spacing: BurinSpacing.sm) {
            ProgressView().controlSize(.small)
            Text(recording.callsSoFarText)
                .font(.burin(BurinFontSize.body, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("studio.record.progress")
            Spacer()
            Button("Stop") { store.stopRecording() }
                .buttonStyle(.burinStandard)
                .controlSize(.small)
                .accessibilityIdentifier("studio.record.stop")
        }
    }

    @ViewBuilder
    private func ended(_ recording: StudioRecording) -> some View {
        switch recording.phase {
        case .running, .finished:
            EmptyView()
        case .stopped:
            Text("You stopped the recording.")
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.secondary)
        case .failed(let message):
            Text(message)
                .font(.burin(BurinFontSize.label))
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("studio.record.failure")
        }
    }
}

private extension StudioRecording {
    @MainActor var callsSoFarText: String {
        guard case .running(let calls) = phase, calls > 0 else {
            return String(localized: "Copying the project and starting \(ModelRegistry.shared.modelName(id: model))…")
        }
        return String(localized: "Recording: model call \(calls)")
    }
}
