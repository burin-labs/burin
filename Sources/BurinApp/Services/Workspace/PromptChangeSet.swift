//
//  PromptChangeSet.swift
//  BurinApp
//
//  Staged edits to the prompt templates behind a recorded run (Agent Studio
//  F3): held in memory, keyed by template file and span, never on disk until
//  Keep. A plain value so a branch can take it as its overlay.
//

import Foundation

struct PromptChangeSet: Sendable, Equatable {
    /// One template text span's replacement.
    struct Edit: Sendable, Equatable {
        /// Template file on disk; nil when the template isn't on this machine.
        let templatePath: String?
        let templateURI: String
        /// Harn's opaque revision of the source file that produced this span.
        var templateRevision: String?
        let renderID: String
        /// The span's byte offset in its render, which with the render id names the span.
        let outputStart: Int
        /// The span's text as recorded.
        let original: String
        var replacement: String
        /// Harn's recorded 1-based source position of the span; 0 when it recorded none.
        var templateLine = 0
        var templateColumn = 0
        /// The recorded span's length in bytes, so a replay can tell a whole span from a piece of one.
        var spanBytes: Int?
    }

    struct Key: Hashable, Sendable {
        let renderID: String
        let outputStart: Int
    }

    private(set) var edits: [Key: Edit] = [:]

    var isEmpty: Bool { edits.isEmpty }

    func edit(renderID: String, outputStart: Int) -> Edit? {
        edits[Key(renderID: renderID, outputStart: outputStart)]
    }

    /// Stage `edit`; staging the recorded text again drops it.
    mutating func stage(_ edit: Edit) {
        let key = Key(renderID: edit.renderID, outputStart: edit.outputStart)
        edits[key] = edit.replacement == edit.original ? nil : edit
    }

    /// Whether any staged edit touches one of these renders.
    func touches(renderIDs: some Sequence<String>) -> Bool {
        let ids = Set(renderIDs)
        return edits.keys.contains { ids.contains($0.renderID) }
    }

    /// The edited passages as text to paste elsewhere, each under its file's
    /// name. Taken from the edits, not the file, so a prompt that changed
    /// since the run (as a Harn update replaces the built-in copies) still copies.
    var editedText: String {
        edits.values
            .sorted { ($0.templateURI, $0.outputStart) < ($1.templateURI, $1.outputStart) }
            .map { "\(URL(fileURLWithPath: $0.templatePath ?? $0.templateURI).lastPathComponent):\n\($0.replacement)" }
            .joined(separator: "\n\n")
    }

    var files: [String] {
        Array(Set(edits.values.map { $0.templatePath ?? $0.templateURI })).sorted()
    }

    mutating func removeKept(_ snapshot: PromptChangeSet, paths: Set<String>) {
        for (key, edit) in snapshot.edits where edits[key] == edit {
            if let path = edit.templatePath, paths.contains(path) { edits[key] = nil }
        }
    }
}

// MARK: - Keep

/// What Keep would write, or why it can't.
struct PromptKeepPlan: Sendable, Equatable {
    struct FileChange: Sendable, Equatable {
        let path: String
        /// 1-based lines the edits touch, as they read now and after the edit.
        let lineRange: ClosedRange<Int>
        let currentLines: String
        let editedLines: String
    }

    let changes: [FileChange]
    /// Plain-language reasons Keep refuses; nonempty means nothing is written.
    let conflicts: [String]

    /// Match each edit's recorded text in its file as the file reads now. Text
    /// that is gone, or appears more than once, is a conflict: the file
    /// changed since the run, and Keep never guesses where an edit goes.
    /// A file outside `keepableRoots` is a built-in prompt: its change is still
    /// planned, so it can be copied, but it is a conflict and never written.
    static func plan(
        _ changeSet: PromptChangeSet,
        keepableRoots: [String],
        read: (String) -> String? = Self.readFile
    ) -> PromptKeepPlan {
        var changes: [FileChange] = []
        var conflicts: [String] = []
        let byFile = Dictionary(grouping: changeSet.edits.values) { $0.templatePath ?? "" }
        for (path, edits) in byFile.sorted(by: { $0.key < $1.key }) {
            let name = URL(fileURLWithPath: path).lastPathComponent
            guard !path.isEmpty, let content = read(path) else {
                conflicts.append("\(edits.first?.templateURI ?? "A prompt file") isn't on this machine.")
                continue
            }
            if !isKeepable(path, roots: keepableRoots) {
                conflicts.append(builtInRefusal(name))
            }
            var replacements: [String: String] = [:]
            for edit in edits {
                if let other = replacements[edit.original], other != edit.replacement {
                    conflicts.append("Two edits change the same text in \(name) differently.")
                }
                replacements[edit.original] = edit.replacement
            }
            var ranges: [(Range<String.Index>, String)] = []
            for (original, replacement) in replacements.sorted(by: { $0.key < $1.key }) {
                let found = content.ranges(of: original)
                guard found.count == 1, let range = found.first else {
                    conflicts.append(found.isEmpty
                        ? "\(name) changed on disk since the run: the edited text isn't there any more."
                        : "\(name) has the edited text in \(found.count) places, so Keep can't tell which to change.")
                    continue
                }
                ranges.append((range, replacement))
            }
            ranges.sort { $0.0.lowerBound < $1.0.lowerBound }
            if zip(ranges, ranges.dropFirst()).contains(where: { first, second in first.0.overlaps(second.0) }) {
                conflicts.append("Two edits overlap in \(name). Keep one version of that text.")
                continue
            }
            var edited = ""
            var cursor = content.startIndex
            for (range, replacement) in ranges {
                edited += content[cursor..<range.lowerBound]
                edited += replacement
                cursor = range.upperBound
            }
            edited += content[cursor...]
            if let change = FileChange(path: path, before: content, after: edited) { changes.append(change) }
        }
        return PromptKeepPlan(changes: changes, conflicts: conflicts)
    }

    static func readFile(_ path: String) -> String? {
        try? String(contentsOfFile: path, encoding: .utf8)
    }

    static func builtInRefusal(_ name: String) -> String {
        "\(name) is a built-in prompt. Built-in prompts can't be kept yet; copy the edited text instead."
    }

    /// Keep writes only inside the project or a Harn checkout named for Studio.
    /// A run's built-in prompts are copies Burin owns (its runtime package
    /// cache, the app bundle) and replaces on the next launch, and a `.burin`
    /// folder holds Burin's state, so neither is a place an edit can live.
    static func isKeepable(_ path: String, roots: [String]) -> Bool {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.pathComponents
        return roots.contains { root in
            let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard file.count > base.count, Array(file.prefix(base.count)) == base else { return false }
            return !file.dropFirst(base.count).contains(".burin")
        }
    }
}

private extension PromptKeepPlan.FileChange {
    /// The smallest whole-line window that differs between `before` and `after`.
    init?(path: String, before: String, after: String) {
        guard before != after else { return nil }
        let old = before.components(separatedBy: "\n")
        let new = after.components(separatedBy: "\n")
        var head = 0
        while head < old.count, head < new.count, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < old.count - head, tail < new.count - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] {
            tail += 1
        }
        var start = head
        var oldEnd = old.count - tail
        var newEnd = new.count - tail
        // A pure line insertion or deletion leaves one side empty, and an empty
        // window would write a blank line: widen both by a shared neighbour.
        if oldEnd == start || newEnd == start {
            if oldEnd < old.count, newEnd < new.count {
                oldEnd += 1
                newEnd += 1
            } else if start > 0 {
                start -= 1
            }
        }
        self.path = path
        lineRange = (start + 1)...max(start + 1, oldEnd)
        currentLines = old[start..<oldEnd].joined(separator: "\n")
        editedLines = new[start..<newEnd].joined(separator: "\n")
    }
}

extension MultibufferDocument {
    /// Keep's write: the plan's line windows as excerpts, saved through the
    /// multibuffer's writer. Refuses a window whose lines changed since planning.
    static func keep(_ plan: PromptKeepPlan) async -> MultibufferSaveResult {
        guard plan.conflicts.isEmpty else {
            return MultibufferSaveResult(savedPaths: [], errors: plan.conflicts)
        }
        let excerpts = plan.changes.map { change in
            MultibufferExcerpt(
                sourceFilePath: change.path,
                sourceLineRange: change.lineRange,
                content: change.editedLines,
                originalContent: change.currentLines,
                contextLines: 0
            )
        }
        let document = MultibufferDocument(title: "Keep prompt edits", excerpts: excerpts)
        return await document.saveAll()
    }
}
