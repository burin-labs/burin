//
//  HookAuthoringSheetView.swift
//  burin
//
//  Lightweight sheet for creating and testing lifecycle hooks.
//

import SwiftUI
import BurinCore

struct HookAuthoringSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var hooksService = HooksService.shared

    let projectRoot: String

    @State private var scope: HookConfigSource = .project
    @State private var event: HookEvent = .preToolUse
    @State private var matcher = ""
    @State private var filePattern = ""
    @State private var command = ""
    @State private var payloadText = "{}"
    @State private var testOutput = ""
    @State private var isRunningTest = false
    @State private var validationError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Hook") {
                    Picker("Scope", selection: $scope) {
                        Text("Project").tag(HookConfigSource.project)
                        Text("User").tag(HookConfigSource.user)
                    }

                    Picker("Event", selection: $event) {
                        ForEach(HookEvent.allCases, id: \.self) { hookEvent in
                            Text(hookEvent.rawValue).tag(hookEvent)
                        }
                    }

                    TextField("Tool matcher regex", text: $matcher)
                        .textFieldStyle(.burin)

                    TextField("File glob", text: $filePattern)
                        .textFieldStyle(.burin)

                    TextField("Command", text: $command, axis: .vertical)
                        .lineLimit(2...4)
                        .textFieldStyle(.burin)
                }

                Section("Sample Payload") {
                    TextEditor(text: $payloadText)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 220)

                    HStack {
                        Button("Reset Sample", action: resetPayload)
                        Spacer()
                        Button(isRunningTest ? "Testing…" : "Run Test") {
                            Task { await runTest() }
                        }
                        .disabled(isRunningTest || command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if let validationError {
                    Section("Validation") {
                        Text(validationError)
                            .foregroundColor(BurinColors.danger)
                    }
                }

                if !testOutput.isEmpty {
                    Section("Test Output") {
                        Text(testOutput)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Hook")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saveHook()
                    }
                    .disabled(command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .frame(minWidth: 720, minHeight: 640)
        }
        .onAppear(perform: resetPayload)
        .onChange(of: event) { _, _ in
            resetPayload()
        }
    }

    private func resetPayload() {
        let sample = hooksService.samplePayload(
            event: event,
            projectRoot: projectRoot
        )
        payloadText = prettyPrintedJSON(sample)
        validationError = nil
    }

    private func runTest() async {
        validationError = nil
        testOutput = ""

        let payload: [String: Any]
        do {
            payload = try parsePayload()
        } catch {
            validationError = error.localizedDescription
            return
        }

        isRunningTest = true
        let response = await hooksService.testCommand(
            event: event,
            payload: payload,
            command: command,
            matcher: normalizedOptional(matcher),
            filePattern: normalizedOptional(filePattern)
        )
        isRunningTest = false

        var lines: [String] = []
        if let blocked = response.blockedMessage {
            lines.append("blocked: \(blocked)")
        }
        if !response.reminders.isEmpty {
            lines.append("reminders:")
            for reminder in response.reminders {
                let tagSuffix = reminder.tags.isEmpty ? "" : " [tags: \(reminder.tags.joined(separator: ", "))]"
                lines.append("  • \(reminder.body)\(tagSuffix)")
            }
        }
        if !response.warnings.isEmpty {
            lines.append("warnings:")
            lines.append(contentsOf: response.warnings)
        }
        if lines.isEmpty {
            lines.append("Hook exited cleanly with no output.")
        }
        testOutput = lines.joined(separator: "\n")
    }

    private func saveHook() {
        validationError = nil
        do {
            try hooksService.saveHook(
                projectRoot: projectRoot,
                scope: scope,
                event: event,
                matcher: normalizedOptional(matcher),
                filePattern: normalizedOptional(filePattern),
                command: command.trimmingCharacters(in: .whitespacesAndNewlines)
            )
            NotificationManager.shared.addNotification(.success("Saved hook"))
            dismiss()
        } catch {
            validationError = error.localizedDescription
        }
    }

    private func parsePayload() throws -> [String: Any] {
        let data = Data(payloadText.utf8)
        let object = try JSONSerialization.jsonObject(with: data)
        guard let payload = object as? [String: Any] else {
            throw HookAuthoringError.invalidPayload
        }
        return payload
    }

    private func prettyPrintedJSON(_ payload: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private func normalizedOptional(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private enum HookAuthoringError: LocalizedError {
    case invalidPayload

    var errorDescription: String? {
        switch self {
        case .invalidPayload:
            return String(localized: "Payload must be a JSON object.")
        }
    }
}
