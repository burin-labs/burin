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
        selectionRange: NSRange
    ) {
        isProcessing = true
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
            isProcessing = false
        }
    }

    func acceptResult() {
        guard let result = pendingResult else { return }

        NotificationCenter.default.post(
            name: .applyInlineEdit,
            object: nil,
            userInfo: [
                "editedCode": result.editedCode,
                "range": result.selectionRange,
                "filePath": result.filePath
            ]
        )

        pendingResult = nil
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
