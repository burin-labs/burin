//
//  AgentModeView.swift
//  burin
//
//  Agent-first UI mode: full-screen chat experience with file artifacts
//  displayed inline in the conversation stream. No file tree, no traditional
//  editor — the AI is the primary interface.
//

import SwiftUI
import BurinCore

// MARK: - File Artifact Model

/// A file displayed as an artifact in the agent chat stream
struct FileArtifact: Identifiable, Equatable {
    let id = UUID()
    let filePath: String
    var content: String
    var language: String
    var isEditable: Bool

    var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    static func == (lhs: FileArtifact, rhs: FileArtifact) -> Bool {
        lhs.id == rhs.id
    }
}
