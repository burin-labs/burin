//
//  GitHubPRDetailView.swift
//  burin
//
//  Detail view for a GitHub pull request: files changed, conversation,
//  inline comments, and review submission.
//

import SwiftUI

// MARK: - Detail tab

enum PRDetailTab: String, CaseIterable {
    case files = "Files changed"
    case conversation = "Conversation"
}
