//
//  InlineEditService.swift
//  burin
//
//  Handles sending selected code + instruction to the LLM and returning
//  the edited code for inline diff preview. Used by the Cmd+Shift+K flow.
//

import BurinCore
import Combine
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

    /// Dropping it ends the model's work on it.
    private final class Edit {
        var state = State.writing
        private let task: Task<Void, Never>

        init(_ task: Task<Void, Never>) { self.task = task }
        deinit { task.cancel() }
    }

    @Published private var edits: [Place: Edit] = [:]
    typealias Writer = @MainActor (Request, _ filePath: String) async throws -> String
    private let write: Writer

    private var closings: AnyCancellable?

    init(documents: OpenDocuments, split: EditorSplitState, write: @escaping Writer) {
        self.write = write
        // On the next turn: a renamed document is closed and opened again.
        closings = documents.changes.merge(with: split.$root.map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak documents, weak split] in
                MainActor.assumeIsolated {
                    guard let self, !self.edits.isEmpty else { return }
                    let panes = split?.root.allPanes ?? []
                    let open = documents.map { $0.isInWindow ? $0.all.values.map(ObjectIdentifier.init) : [] } ?? []
                    self.edits = self.edits.filter { panes.contains($0.key.pane) && open.contains($0.key.document) }
                }
            }
    }

    func state(in pane: PaneID, of document: DocumentModel) -> State? {
        edits[Place(pane: pane, document: ObjectIdentifier(document))]?.state
    }

    /// Takes the place of an earlier edit in the same pane and document.
    func request(_ request: Request, in pane: PaneID, of document: DocumentModel) {
        discard(in: pane, of: document)
        let place = Place(pane: pane, document: ObjectIdentifier(document))
        let lineBreak = document.content.lineBreak
        let task = Task { [weak self, write, filePath = document.filePath, fileName = document.fileName] in
            var code = ""
            var problem: AppNotification?
            do {
                code = Self.fit(
                    try await write(request, filePath), inPlaceOf: request.code, lineBreak: lineBreak,
                    isPython: LanguageRegistry.shared.language(forPath: filePath)?.id == "python"
                )
                // Shown as an edit, an empty answer would delete the code.
                if code.isEmpty {
                    problem = .warning(String(localized: "The model returned no code for \(fileName). Nothing was changed."))
                }
            } catch HarnVMError.trustTakenAway {
                problem = .warning(String(localized: "Burin stopped this edit because the folder is no longer trusted."))
            } catch HarnVMError.cancelled {
            } catch is CancellationError {
            } catch {
                problem = .warning(
                    String(localized: "Burin could not edit \(fileName). Nothing was changed."),
                    detail: error.localizedDescription
                )
            }
            guard !Task.isCancelled, let self else { return }
            guard !code.isEmpty else {
                edits[place] = nil
                if let problem { NotificationManager.shared.addNotification(problem) }
                return
            }
            objectWillChange.send()
            edits[place]?.state = .ready(Result(originalCode: request.code, editedCode: code, range: request.range))
        }
        edits[place] = Edit(task)
    }

    /// One step to undo, in every pane that shows the document. An edit whose
    /// code is gone stays on screen, to be copied.
    func accept(_ result: Result, in pane: PaneID, of document: DocumentModel) {
        let text = document.content
        guard let edited = result.applied(to: text) else {
            NotificationManager.shared.addNotification(.warning(String(
                localized: "The code in \(document.fileName) changed while Burin was working. Nothing was replaced."
            )))
            return
        }
        document.change(to: edited, basedOn: text)
        discard(in: pane, of: document)
    }

    func discard(in pane: PaneID, of document: DocumentModel) {
        edits[Place(pane: pane, document: ObjectIdentifier(document))] = nil
    }

    static func askModel(_ request: Request, filePath: String, openProject: String?) async throws -> String {
        // The project's path rules count from its own folder.
        let (folder, path) = openProject.flatMap { root in FileTreePath.spelled(filePath, from: root).map { (root, $0) } }
            ?? ((filePath as NSString).deletingLastPathComponent, filePath)
        let answer = try await LightweightPipelineRunner.ask(
            "oneshot/inline-edit",
            about: [
                "fileName": .string((filePath as NSString).lastPathComponent),
                "filePath": .string(path),
                "instruction": .string(request.instruction),
                "selectedCode": .string(request.code)
            ],
            in: folder,
            project: WorkspaceTrustStore.shared.trustedProject(containing: folder)
        )
        return answer ?? ""
    }

    // MARK: - Fitting the answer

    /// The answer in place of `code`. Models put fences around it and leave off
    /// the white space at its ends; kept that way, the first line would move
    /// left and the line below would join the last. Empty if there is no code.
    private static func fit(_ answer: String, inPlaceOf code: String, lineBreak: String, isPython: Bool) -> String {
        let code = code.withLineBreaks("\n")
        let answer = withoutFences(answer.withLineBreaks("\n"), unlessIn: code)
        guard let start = answer.firstIndex(where: { !$0.isWhitespace }),
              let end = answer.lastIndex(where: { !$0.isWhitespace }) else { return "" }
        let lineStart = answer[..<start].lastIndex(of: "\n").map(answer.index(after:)) ?? answer.startIndex

        let space = code.prefix(while: \.isWhitespace)
        let hasCode = space.endIndex < code.endIndex
        let before = hasCode ? space : space.prefix { $0 != "\n" }
        let after = hasCode ? String(code.reversed().prefix(while: \.isWhitespace).reversed()) : String(space.dropFirst(before.count))
        let blankLines = before.lastIndex(of: "\n").map { before[...$0] } ?? ""
        let indentation = before.dropFirst(blankLines.count)
        let edited: String
        if let moved = movedBack(
            answer[lineStart...end], to: commonIndentation(of: code[...]) ?? indentation, firstLine: indentation, isPython: isPython
        ) {
            edited = moved
        } else if answer[lineStart..<start].hasPrefix(indentation) {
            // An answer that is indented further was meant to be.
            edited = String(answer[lineStart...end])
        } else {
            edited = String(indentation + answer[start...end])
        }
        return (blankLines + edited + after).withLineBreaks(lineBreak)
    }

    /// The answer with all its lines indented like the chosen ones, if the model
    /// moved them all to the left. Nil if at most the first line lost anything.
    private static func movedBack(_ answer: Substring, to indentation: Substring, firstLine: Substring, isPython: Bool) -> String? {
        func isLess(_ line: Substring, than other: Substring) -> Bool {
            let own = line.prefix(while: \.isWhitespace)
            return own.count < other.count && other.hasPrefix(own)
        }
        let lines = answer.split(separator: "\n", omittingEmptySubsequences: false)
        let later = lines.dropFirst().filter { !$0.allSatisfy(\.isWhitespace) }
        guard let first = lines.first, let second = later.first, isLess(first, than: firstLine) else { return nil }
        // A Python block has no end that shows the move, but its body must be
        // indented further than the line that opens it. In other languages a
        // line after a colon may stay at the same level.
        let isBodyLevel = isPython && opensPythonBlock(first)
            && second.prefix(while: \.isWhitespace).count <= firstLine.count
        guard isBodyLevel || later.contains(where: { isLess($0, than: indentation) }) else { return nil }
        let own = commonIndentation(of: answer)?.count ?? 0
        return lines.map { $0.allSatisfy(\.isWhitespace) ? $0 : indentation + $0.dropFirst(own) }.joined(separator: "\n")
    }

    private static func opensPythonBlock(_ line: Substring) -> Bool {
        let words: Set = [
            "async", "case", "class", "def", "elif", "else", "except", "finally", "for", "if", "match", "try", "while", "with"
        ]
        return line.last == ":" && words.contains(String(line.drop(while: \.isWhitespace).prefix(while: \.isLetter)))
    }

    /// What every line that is not blank starts with. Nil if all are blank.
    private static func commonIndentation(of text: Substring) -> Substring? {
        text.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
            .map { $0.prefix(while: \.isWhitespace) }
            .reduce(nil) { common, next in common.map { $0.prefix(zip($0, next).prefix { $0 == $1 }.count) } ?? next }
    }

    /// Fences in `code` itself, as in a Markdown file, belong to it.
    private static func withoutFences(_ answer: String, unlessIn code: String) -> String {
        func isFenced(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("```") }
        guard isFenced(answer), !isFenced(code) else { return answer }
        var lines = answer.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "\n")
        lines.removeFirst()
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
        return lines.joined(separator: "\n")
    }
}
