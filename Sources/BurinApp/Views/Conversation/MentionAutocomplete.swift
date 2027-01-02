//
//  MentionAutocomplete.swift
//  burin
//
//  Reusable @-mention autocomplete and input key handling for chat inputs.
//  Supports fuzzy file search, URLs, arbitrary file paths, and configurable
//  Enter/Shift+Enter submit vs newline behavior.
//

import SwiftUI
import AppKit
import BurinCore
import os

private let mentionAutocompleteLogger = Logger(subsystem: "com.burin.code", category: "MentionAutocomplete")

// MARK: - Data Types

enum MentionKind: Hashable {
    case file
    case url
    case path
    case ticket
    case canvas
    case page

    var icon: String {
        switch self {
        case .file: return "doc.text"
        case .url: return "globe"
        case .path: return "folder"
        case .ticket: return "checklist"
        case .canvas: return "square.grid.3x3"
        case .page: return "doc.richtext"
        }
    }

    var accentColor: Color {
        switch self {
        case .file: return BurinColors.accent
        case .url: return BurinColors.info
        case .path: return .green
        case .ticket: return .orange
        case .canvas: return .teal
        case .page: return BurinColors.reasoning
        }
    }
}

struct MentionResult: Identifiable {
    let id: String
    let displayName: String
    let detail: String
    let kind: MentionKind
    let score: Int
    let matchedIndices: [Int]
}

struct MentionAttachment: Identifiable, Hashable {
    let id: String
    let displayName: String
    let kind: MentionKind
}

// MARK: - Input Submit Mode

enum InputSubmitMode: String, CaseIterable {
    /// Enter = newline, Shift+Enter = submit (default, multiline-friendly)
    case cmdEnterToSubmit = "cmd_enter"
    /// Enter = submit, Shift+Enter = newline (classic chat)
    case enterToSubmit = "enter"

    var displayName: String {
        switch self {
        case .cmdEnterToSubmit: return String(localized: "Cmd+Enter to send")
        case .enterToSubmit: return String(localized: "Enter to send")
        }
    }

    var description: String {
        switch self {
        case .cmdEnterToSubmit: return String(localized: "Enter adds a new line. Cmd+Enter sends the message.")
        case .enterToSubmit: return String(localized: "Enter sends the message. Shift+Enter adds a new line.")
        }
    }

    /// The key that sends, named for tooltips and VoiceOver.
    var sendShortcut: String {
        switch self {
        case .cmdEnterToSubmit: return "Cmd+Enter"
        case .enterToSubmit: return "Enter"
        }
    }

    static var current: InputSubmitMode {
        let raw = UserDefaults.standard.string(forKey: "burin_inputSubmitMode") ?? InputSubmitMode.enterToSubmit.rawValue
        return InputSubmitMode(rawValue: raw) ?? .enterToSubmit
    }
}

// MARK: - Manager

@MainActor
final class MentionAutocompleteManager: ObservableObject {
    @Published var isVisible = false
    @Published var query = ""
    @Published var selectedIndex = 0
    @Published var results: [MentionResult] = []
    @Published var attachedMentions: [MentionAttachment] = []
    @Published var submitMode: InputSubmitMode = InputSubmitMode.current

    /// Set to true when the chat input text field is focused.
    /// The key monitor only intercepts keys when this is true, so we don't
    /// swallow Enter/Tab in other text fields (settings, search, etc.).
    var isInputFocused = false

    /// Called when user selects a mention result (Tab, Enter on popup, or click).
    var onSelectResult: (() -> Void)?
    /// Called when the input should submit (send message).
    var onSubmit: (() -> Void)?
    /// Called to insert a newline into the input text.
    var onInsertNewline: (() -> Void)?

    private nonisolated(unsafe) var keyMonitor: Any?
    private var cachedFiles: [String] = []
    private var cachedFilesRoot: String?
    private var projectRootOverride: String?
    private var isActive = false

    deinit {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    /// Call from onAppear to install the key monitor and wire up callbacks.
    func activate(
        onSelectResult: @escaping () -> Void,
        onSubmit: @escaping () -> Void,
        onInsertNewline: @escaping () -> Void
    ) {
        self.onSelectResult = onSelectResult
        self.onSubmit = onSubmit
        self.onInsertNewline = onInsertNewline
        self.submitMode = InputSubmitMode.current
        if !isActive {
            isActive = true
            installKeyMonitor()
        }
    }

    /// Call from onDisappear to remove the key monitor.
    func deactivate() {
        isActive = false
        removeKeyMonitor()
        // They hold the pane that owns this list, and with it the whole window.
        onSelectResult = nil
        onSubmit = nil
        onInsertNewline = nil
    }

    func setProjectRoot(_ projectRoot: String?) {
        let normalized = projectRoot?.trimmingCharacters(in: .whitespacesAndNewlines)
        projectRootOverride = normalized?.isEmpty == false ? normalized : nil
    }

    // MARK: - Check for @mention

    func checkForMention(in text: String) {
        guard let atIdx = text.lastIndex(of: "@") else {
            isVisible = false
            return
        }
        let afterAt = String(text[text.index(after: atIdx)...])
        if afterAt.contains("\n") {
            isVisible = false
            return
        }
        let isLocalLinkMention = afterAt.hasPrefix("#") || afterAt.hasPrefix("[[")
        if !isLocalLinkMention && afterAt.contains(" ") {
            isVisible = false
            return
        }
        query = afterAt

        if afterAt.hasPrefix("http://") || afterAt.hasPrefix("https://") {
            results = handleURLMention(query: afterAt)
        } else if afterAt.hasPrefix("/") || afterAt.hasPrefix("~/") {
            results = handlePathMention(query: afterAt)
        } else if isLocalLinkMention {
            results = searchLocalLinks(query: localLinkQuery(afterAt))
        } else {
            results = searchFiles(query: afterAt)
        }

        selectedIndex = 0
        isVisible = true
    }

    // MARK: - File search (PathFuzzyScorer)

    func searchFiles(query: String) -> [MentionResult] {
        refreshFileCache()

        let rootPath = activeProjectRoot()

        if query.isEmpty {
            return cachedFiles.prefix(10).map { path in
                let rel = relativePath(path, root: rootPath)
                let name = URL(fileURLWithPath: path).lastPathComponent
                return MentionResult(
                    id: path,
                    displayName: name,
                    detail: shortenPath(rel),
                    kind: .file,
                    score: 1,
                    matchedIndices: []
                )
            }
        }

        var scored: [(path: String, result: MentionResult)] = []
        for path in cachedFiles {
            let rel = relativePath(path, root: rootPath)
            if let match = PathFuzzyScorer.score(query: query, target: rel) {
                let name = URL(fileURLWithPath: path).lastPathComponent
                scored.append((path, MentionResult(
                    id: path,
                    displayName: name,
                    detail: shortenPath(rel),
                    kind: .file,
                    score: match.score,
                    matchedIndices: match.matchedIndices
                )))
            }
        }

        var results = scored
            .sorted { $0.result.score > $1.result.score }
            .prefix(10)
            .map(\.result)
        results.append(contentsOf: searchLocalLinks(query: query, limit: max(0, 10 - results.count)))
        return Array(results.prefix(10))
    }

    // MARK: - URL mention

    private func handleURLMention(query: String) -> [MentionResult] {
        [MentionResult(
            id: query,
            displayName: query,
            detail: "Attach URL",
            kind: .url,
            score: 100,
            matchedIndices: []
        )]
    }

    // MARK: - Path mention

    private func handlePathMention(query: String) -> [MentionResult] {
        let expanded = (query as NSString).expandingTildeInPath
        let fm = FileManager.default

        // If the query points to an existing file, offer it directly
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: expanded, isDirectory: &isDir) && !isDir.boolValue {
            let name = URL(fileURLWithPath: expanded).lastPathComponent
            return [MentionResult(
                id: expanded,
                displayName: name,
                detail: shortenPath(query),
                kind: .path,
                score: 100,
                matchedIndices: []
            )]
        }

        // List directory contents for completion
        let dirPath: String
        let prefix: String
        if isDir.boolValue {
            dirPath = expanded
            prefix = ""
        } else {
            dirPath = (expanded as NSString).deletingLastPathComponent
            prefix = (expanded as NSString).lastPathComponent.lowercased()
        }

        let entries: [String]
        do {
            entries = try fm.contentsOfDirectory(atPath: dirPath)
        } catch {
            mentionAutocompleteLogger.error("Failed to enumerate mention path completions in \(dirPath, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return []
        }

        return entries
            .filter { !$0.hasPrefix(".") }
            .filter { prefix.isEmpty || $0.lowercased().hasPrefix(prefix) }
            .prefix(10)
            .map { entry in
                let fullPath = (dirPath as NSString).appendingPathComponent(entry)
                return MentionResult(
                    id: fullPath,
                    displayName: entry,
                    detail: shortenPath(dirPath),
                    kind: .path,
                    score: 50,
                    matchedIndices: []
                )
            }
    }

    // MARK: - Selection

    func selectResult(at index: Int, inputText: inout String) {
        guard index >= 0, index < results.count else { return }
        let result = results[index]

        if let atIdx = inputText.lastIndex(of: "@") {
            inputText = String(inputText[inputText.startIndex..<atIdx]) + replacementText(for: result) + " "
        }

        if !attachedMentions.contains(where: { $0.id == result.id }) {
            attachedMentions.append(MentionAttachment(
                id: result.id,
                displayName: result.displayName,
                kind: result.kind
            ))
        }

        isVisible = false
    }

    func selectTopResult(inputText: inout String) {
        let idx = results.isEmpty ? -1 : selectedIndex
        selectResult(at: idx, inputText: &inputText)
    }

    func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        selectedIndex = max(0, min(results.count - 1, selectedIndex + delta))
    }

    func removeAttachment(_ attachment: MentionAttachment) {
        attachedMentions.removeAll { $0.id == attachment.id }
    }

    // MARK: - Build attachment text for sending

    func buildAttachmentText() -> String {
        var text = ""
        for mention in attachedMentions {
            switch mention.kind {
            case .file, .path:
                do {
                    let content = try String(contentsOfFile: mention.id, encoding: .utf8)
                    text += "\n\n--- File: \(mention.displayName) ---\n\(content)\n--- End \(mention.displayName) ---\n"
                } catch {
                    mentionAutocompleteLogger.error("Failed to read attached mention content from \(mention.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            case .url:
                text += "\n\n[Attached URL: \(mention.id)]\n"
            case .ticket, .canvas, .page:
                text += "\n\n[Attached \(mention.kind.planLinkLabel): \(mention.displayName) <\(mention.id)>]\n"
            }
        }
        return text
    }

    func clearAttachments() {
        attachedMentions.removeAll()
    }

    // MARK: - Key monitor

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, self.isInputFocused else { return event }
            return self.handleKeyEvent(event)
        }
    }

    private func handleKeyEvent(_ event: NSEvent) -> NSEvent? {
        let keyCode = Int(event.keyCode)

        // Mention popup keys (only when popup is visible with results)
        if isVisible && !results.isEmpty {
            if let consumed = handlePopupKey(keyCode) { return consumed }
        }

        // Enter handling (always active when input focused)
        if keyCode == 36 {
            return handleEnterKey(event)
        }

        return event
    }

    private func handlePopupKey(_ keyCode: Int) -> NSEvent?? {
        switch keyCode {
        case 48, 36: // Tab or Enter
            Task { @MainActor in self.onSelectResult?() }
            return .some(nil)
        case 126: // Up arrow
            Task { @MainActor in self.moveSelection(by: -1) }
            return .some(nil)
        case 125: // Down arrow
            Task { @MainActor in self.moveSelection(by: 1) }
            return .some(nil)
        case 53: // Escape
            Task { @MainActor in self.isVisible = false }
            return .some(nil)
        default:
            return nil
        }
    }

    private func handleEnterKey(_ event: NSEvent) -> NSEvent? {
        let hasShift = event.modifierFlags.contains(.shift)
        let hasCommand = event.modifierFlags.contains(.command)
        let enterSubmits: Bool
        switch submitMode {
        case .cmdEnterToSubmit: enterSubmits = hasCommand
        case .enterToSubmit: enterSubmits = !hasShift
        }
        if enterSubmits {
            Task { @MainActor in self.onSubmit?() }
        } else {
            Task { @MainActor in self.onInsertNewline?() }
        }
        return nil
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    // MARK: - Helpers

    private func refreshFileCache() {
        let root = activeProjectRoot()
        guard !root.isEmpty else {
            cachedFiles = []
            return
        }
        guard root != cachedFilesRoot else { return }
        cachedFilesRoot = root
        Task.detached(priority: .userInitiated) {
            let files = collectProjectFiles(from: root)
            await MainActor.run { self.cachedFiles = files }
        }
    }

    private func relativePath(_ path: String, root: String) -> String {
        if !root.isEmpty && path.hasPrefix(root) {
            let start = path.index(path.startIndex, offsetBy: root.count + 1, limitedBy: path.endIndex) ?? path.endIndex
            return String(path[start...])
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func shortenPath(_ path: String) -> String {
        let components = path.split(separator: "/")
        if components.count > 3 {
            return ".../\(components.suffix(2).joined(separator: "/"))"
        }
        return path
    }

    private func activeProjectRoot() -> String {
        projectRootOverride ?? WorkspaceSelection.shared.projectRoot ?? ""
    }

    private func localLinkQuery(_ raw: String) -> String {
        if raw.hasPrefix("[[") {
            return String(raw.dropFirst(2))
        }
        if raw.hasPrefix("#") {
            return String(raw.dropFirst())
        }
        return raw
    }

    private func searchLocalLinks(query: String, limit: Int = 10) -> [MentionResult] {
        let root = activeProjectRoot()
        guard !root.isEmpty, limit > 0 else { return [] }
        return MarkdownPlanLinkCatalog.search(projectRoot: root, query: query, limit: limit)
            .map { link in
                MentionResult(
                    id: link.uri,
                    displayName: link.title,
                    detail: link.detail ?? link.kind.rawValue,
                    kind: MentionKind(link.kind),
                    score: 50,
                    matchedIndices: []
                )
            }
    }

    private func replacementText(for result: MentionResult) -> String {
        switch result.kind {
        case .ticket, .canvas, .page:
            return "[\(result.displayName)](\(result.id))"
        case .file, .path, .url:
            return "@\(result.displayName)"
        }
    }
}

private extension MentionKind {
    init(_ kind: MarkdownPlanLink.Kind) {
        switch kind {
        case .ticket: self = .ticket
        case .canvas: self = .canvas
        case .page: self = .page
        }
    }

    var planLinkLabel: String {
        switch self {
        case .ticket: return "ticket"
        case .canvas: return "canvas"
        case .page: return "page"
        case .file, .path, .url: return "link"
        }
    }
}
