//
//  InlineEditService.swift
//  burin
//
//  Handles sending selected code + instruction to the LLM and returning
//  the edited code for inline diff preview. Used by the Cmd+Shift+K flow.
//

import Foundation
import BurinCore

@MainActor
final class InlineEditService: ObservableObject {
    static let shared = InlineEditService()

    @Published var isProcessing = false
    @Published var pendingResult: InlineEditResult?
    /// Streaming partial result — updates live as the model generates
    @Published var streamingPreview: String = ""

    struct InlineEditResult {
        let originalCode: String
        let editedCode: String
        let filePath: String
        let selectionRange: NSRange
    }

    func requestEdit(
        instruction: String,
        selectedCode: String,
        filePath: String,
        selectionRange: NSRange,
        openProject: String?
    ) {
        isProcessing = true
        streamingPreview = ""

        let fileName = (filePath as NSString).lastPathComponent
        // The project's path rules count from its own folder.
        let (folder, path) = openProject.flatMap { root in FileTreePath.spelled(filePath, from: root).map { (root, $0) } }
            ?? ((filePath as NSString).deletingLastPathComponent, filePath)

        Task {
            do {
                let answer = try await LightweightPipelineRunner.ask(
                    "oneshot/inline-edit",
                    about: [
                        "fileName": .string(fileName),
                        "filePath": .string(path),
                        "instruction": .string(instruction),
                        "selectedCode": .string(selectedCode)
                    ],
                    in: folder,
                    project: WorkspaceTrustStore.shared.trustedProject(containing: folder)
                )
                let cleaned = stripMarkdownFences(answer ?? "")
                // Accepting an empty answer would delete the code.
                if cleaned.isEmpty {
                    say(String(localized: "The model returned no code for \(fileName). Nothing was changed."))
                } else {
                    pendingResult = InlineEditResult(
                        originalCode: selectedCode,
                        editedCode: cleaned,
                        filePath: filePath,
                        selectionRange: selectionRange
                    )
                }
            } catch HarnVMError.trustTakenAway {
                say(String(localized: "Burin stopped this edit because the folder is no longer trusted."))
            } catch HarnVMError.cancelled {
            } catch is CancellationError {
            } catch {
                say(
                    String(localized: "Burin could not edit \(fileName). Nothing was changed."),
                    detail: error.localizedDescription
                )
            }
            streamingPreview = ""
            isProcessing = false
        }
    }

    private func say(_ message: String, detail: String? = nil) {
        NotificationManager.shared.addNotification(.warning(message, detail: detail))
    }

    /// An accepted edit on its way through the editors. Each answers before the
    /// next one is asked, and before `acceptResult` goes on.
    @MainActor
    final class Acceptance {
        let result: InlineEditResult
        /// The documents that have the edit. Several editors can show one.
        var documents: Set<ObjectIdentifier> = []
        var reachedEditor = false

        init(_ result: InlineEditResult) { self.result = result }
    }

    /// An edit that no editor could apply stays on screen, to be copied.
    func acceptResult() {
        guard let result = pendingResult else { return }
        let acceptance = Acceptance(result)
        NotificationCenter.default.post(name: .applyInlineEdit, object: acceptance)
        guard acceptance.documents.isEmpty else {
            pendingResult = nil
            return
        }
        let fileName = URL(fileURLWithPath: result.filePath).lastPathComponent
        say(acceptance.reachedEditor
            ? String(localized: "The code in \(fileName) changed while Burin was working. Nothing was replaced.")
            : String(localized: "Open \(fileName) to accept this edit. Nothing was replaced."))
    }

    func rejectResult() {
        pendingResult = nil
    }

    private func stripMarkdownFences(_ text: String) -> String {
        var cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("```") {
            if let firstNewline = cleaned.firstIndex(of: "\n") {
                cleaned = String(cleaned[cleaned.index(after: firstNewline)...])
            }
            if cleaned.hasSuffix("```") {
                cleaned = String(cleaned.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return cleaned
    }

    private init() {}
}
