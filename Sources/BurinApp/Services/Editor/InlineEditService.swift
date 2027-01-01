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

    /// The file an edit is being written for.
    @Published var fileBeingEdited: String?
    @Published var pendingResult: InlineEditResult?
    /// Streaming partial result — updates live as the model generates
    @Published var streamingPreview: String = ""

    struct InlineEditResult {
        let originalCode: String
        let editedCode: String
        let filePath: String
        let selectionRange: NSRange

        /// Nil if the code to edit is no longer there.
        func applied(to text: String) -> String? {
            let text = text as NSString
            guard NSMaxRange(selectionRange) <= text.length,
                  text.substring(with: selectionRange).isSameText(as: originalCode) else { return nil }
            return text.replacingCharacters(in: selectionRange, with: editedCode)
        }
    }

    func requestEdit(
        instruction: String,
        selectedCode: String,
        filePath: String,
        selectionRange: NSRange
    ) {
        fileBeingEdited = filePath
        streamingPreview = ""

        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        let projectRoot = URL(fileURLWithPath: filePath)
            .deletingLastPathComponent().path

        Task {
            let runner = LightweightPipelineRunner(
                projectRoot: projectRoot,
                extraEnvironment: await HarnLLMEnvironment.build()
            )
            let result = (try? await runner.run(
                pipeline: "oneshot/inline-edit",
                input: .dict([
                    "fileName": .string(fileName),
                    "instruction": .string(instruction),
                    "selectedCode": .string(selectedCode)
                ])
            )) ?? ""

            let cleaned = stripMarkdownFences(result)

            pendingResult = InlineEditResult(
                originalCode: selectedCode,
                editedCode: cleaned,
                filePath: filePath,
                selectionRange: selectionRange
            )
            streamingPreview = ""
            fileBeingEdited = nil
        }
    }

    func discardResult() {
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
