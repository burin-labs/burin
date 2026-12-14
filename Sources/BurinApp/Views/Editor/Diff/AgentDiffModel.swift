//
//  AgentDiffModel.swift
//  burin
//
//  The `FileChange` value type for the chat-transcript change summary. Hunks
//  and statistics come from `DiffEngine`, the one line-diff implementation.
//

import SwiftUI

// MARK: - FileChange Model

struct FileChange: Identifiable {
    let id = UUID()
    let filePath: String
    let oldContent: String
    let newContent: String
    var status: ChangeStatus = .pending

    enum ChangeStatus {
        case pending, accepted, rejected
    }

    var fileName: String {
        URL(fileURLWithPath: filePath).lastPathComponent
    }

    var fileDirectory: String {
        let dir = (filePath as NSString).deletingLastPathComponent
        // Show last two path components for context
        let components = dir.components(separatedBy: "/")
        if components.count > 2 {
            return components.suffix(2).joined(separator: "/")
        }
        return dir
    }
}
