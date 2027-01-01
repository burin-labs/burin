//
//  InlineEditService.swift
//  burin
//
//  Handles sending selected code + instruction to the LLM and returning
//  the edited code for inline diff preview. Used by the Cmd+Shift+K flow.
//

import BurinCore
import Foundation

/// One window's inline edits. Each belongs to the pane and document it was
/// asked for in, so that one neither hides nor replaces another.
@MainActor
final class InlineEditService: ObservableObject {
    struct Request: Equatable {
        let instruction: String
        let code: String
        let range: NSRange
    }

    struct Result: Equatable {
        let originalCode: String
        let editedCode: String
        let range: NSRange

        /// Nil if the code to edit was changed, or moved and is there twice.
        func applied(to text: String) -> String? {
            let text = text as NSString
            return place(in: text).map { text.replacingCharacters(in: $0, with: editedCode) }
        }

        private func place(in text: NSString) -> NSRange? {
            if NSMaxRange(range) <= text.length, text.substring(with: range).isSameText(as: originalCode) { return range }
            let first = text.range(of: originalCode, options: .literal)
            guard first.length > 0 else { return nil }
            let rest = NSRange(location: first.location + 1, length: text.length - first.location - 1)
            return text.range(of: originalCode, options: .literal, range: rest).length == 0 ? first : nil
        }
    }

    enum State: Equatable {
        case writing
        case ready(Result)
    }

    private struct Place: Hashable {
        let pane: PaneID
        let document: ObjectIdentifier
    }

    private struct Edit {
        weak var document: DocumentModel?
        var state: State
        let task: Task<Void, Never>
    }

    @Published private var edits: [Place: Edit] = [:]
    typealias Writer = @MainActor (Request, _ filePath: String) async throws -> String
    private let write: Writer

    init(write: @escaping Writer = InlineEditService.askModel) {
        self.write = write
    }

    func state(in pane: PaneID, of document: DocumentModel) -> State? {
        edits[Place(pane: pane, document: ObjectIdentifier(document))]?.state
    }

    /// Takes the place of an earlier edit in the same pane and document.
    func request(_ request: Request, in pane: PaneID, of document: DocumentModel) {
        discard(in: pane, of: document)
        for (place, edit) in edits where edit.document == nil {
            edit.task.cancel()
            edits[place] = nil
        }
        let place = Place(pane: pane, document: ObjectIdentifier(document))
        let task = Task { [weak self, write, filePath = document.filePath, fileName = document.fileName] in
            var code = ""
            var problem: String?
            do { code = try await write(request, filePath) } catch { problem = error.localizedDescription }
            guard !Task.isCancelled, let self else { return }
            // Shown as an edit, an empty answer would delete the code.
            guard !code.isEmpty else {
                edits[place] = nil
                NotificationManager.shared.addNotification(.warning(
                    "The assistant wrote no edit for \(fileName). Your code is unchanged.", detail: problem
                ))
                return
            }
            edits[place]?.state = .ready(Result(originalCode: request.code, editedCode: code, range: request.range))
        }
        edits[place] = Edit(document: document, state: .writing, task: task)
    }

    /// One step to undo, in every pane that shows the document.
    func accept(_ result: Result, in pane: PaneID, of document: DocumentModel) {
        let text = document.content
        guard let edited = result.applied(to: text) else {
            NotificationManager.shared.addNotification(.warning(
                "The code this edit is for was changed, or moved and is there more than once. The edit wasn\u{2019}t applied."
            ))
            return
        }
        document.change(to: edited, basedOn: text)
        discard(in: pane, of: document)
    }

    func discard(in pane: PaneID, of document: DocumentModel) {
        edits.removeValue(forKey: Place(pane: pane, document: ObjectIdentifier(document)))?.task.cancel()
    }

    private static func askModel(_ request: Request, filePath: String) async throws -> String {
        let file = URL(fileURLWithPath: filePath)
        let runner = LightweightPipelineRunner(
            projectRoot: file.deletingLastPathComponent().path,
            extraEnvironment: await HarnLLMEnvironment.build()
        )
        let answer = try await runner.run(
            pipeline: "oneshot/inline-edit",
            input: .dict([
                "fileName": .string(file.lastPathComponent),
                "instruction": .string(request.instruction),
                "selectedCode": .string(request.code)
            ])
        )
        return stripMarkdownFences(answer ?? "")
    }

    private static func stripMarkdownFences(_ text: String) -> String {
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
}
