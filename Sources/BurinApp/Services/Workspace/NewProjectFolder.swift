//
//  NewProjectFolder.swift
//  BurinApp
//
//  A prompt sent with no project open becomes a new project: a fresh folder
//  under the projects directory, opened like any other folder, with the
//  prompt as its first agent turn.
//

import Foundation
import BurinCore

enum NewProjectFolder {
    /// Where new projects go, shared with the New Project wizard.
    static var defaultParentDirectory: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("projects")
    }

    private static let maxNameLength = 40
    private static let maxNameWords = 4
    private static let fallbackName = "new-project"
    /// Request phrasing that says nothing about the project itself.
    private static let fillerWords: Set<String> = [
        "a", "an", "the", "me", "my", "new", "please", "for", "to", "of", "and", "that", "which",
        "create", "make", "build", "set", "up", "start", "scaffold", "generate", "write", "init",
        "initialize", "bootstrap", "project", "simple", "basic", "small", "quick"
    ]

    /// A folder name for the project the prompt asks for: the name it gives
    /// ("called MyDashboard"), else its first few descriptive words.
    static func folderName(for prompt: String) -> String {
        let words = prompt.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" }.map(String.init)
        if let index = words.firstIndex(where: { ["called", "named"].contains($0.lowercased()) }),
           index + 1 < words.count {
            let named = slug([words[index + 1]])
            if !named.isEmpty { return named }
        }
        let descriptive = words
            .prefix { !["called", "named", "with", "using", "in"].contains($0.lowercased()) }
            .filter { !fillerWords.contains($0.lowercased()) }
        let name = slug(Array(descriptive.prefix(maxNameWords)))
        return name.isEmpty ? fallbackName : name
    }

    /// Creates an empty, uniquely named project folder for the prompt and
    /// returns its path. An existing folder is never reused.
    static func create(
        for prompt: String,
        in parentDirectory: String = defaultParentDirectory,
        fileManager: FileManager = .default
    ) throws -> String {
        try fileManager.createDirectory(atPath: parentDirectory, withIntermediateDirectories: true)
        let base = folderName(for: prompt)
        var candidate = base
        var suffix = 2
        while true {
            let path = (parentDirectory as NSString).appendingPathComponent(candidate)
            do {
                try fileManager.createDirectory(atPath: path, withIntermediateDirectories: false)
                return path
            } catch CocoaError.fileWriteFileExists {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
        }
    }

    /// Starts the prompt as the first agent turn of a new project: the folder
    /// opens through the same queued action the Services menu uses, which
    /// submits the prompt once the project is configured. Returns false, with
    /// a notification, when the folder cannot be created.
    @MainActor
    static func startAgentTask(prompt: String, access: AssistantAccess) -> Bool {
        do {
            let path = try create(for: prompt)
            // Burin made this folder empty a moment ago; asking whether to
            // trust it would only block the first turn's writes.
            _ = WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: path)
            SystemIntegrationActionDispatcher.dispatch(
                .runAgentTask(prompt: prompt, projectPath: path, access: access),
                activateApp: false
            )
            return true
        } catch {
            NotificationManager.shared.addNotification(
                .error(L10n.LLMPanelExt.newProjectFailed, detail: error.localizedDescription)
            )
            return false
        }
    }

    private static func slug(_ words: [String]) -> String {
        let joined = words
            .map { $0.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") } }
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return String(joined.prefix(maxNameLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
    }
}
