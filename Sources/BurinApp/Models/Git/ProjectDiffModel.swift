//
//  ProjectDiffModel.swift
//  burin
//
//  View model for the project-wide diff view. Loads changed files from GitService,
//  computes diffs, and supports unified/side-by-side display modes.
//

import Foundation
import SwiftUI

// MARK: - Diff Display Mode

enum DiffDisplayMode: String, CaseIterable {
    case unified = "Unified"
    case sideBySide = "Side by side"

    var icon: String {
        switch self {
        case .unified: return "text.alignleft"
        case .sideBySide: return "rectangle.split.2x1"
        }
    }
}

enum DiffFilterMode: String, CaseIterable {
    case all = "All"
    case staged = "Staged"
    case unstaged = "Unstaged"
}

// MARK: - ProjectDiffModel

@MainActor
class ProjectDiffModel: ObservableObject {
    @Published var changedFiles: [GitFileChange] = []
    @Published var selectedFile: GitFileChange?
    @Published var displayMode: DiffDisplayMode = .unified
    @Published var filterMode: DiffFilterMode = .all
    @Published var isLoading = false
    @Published var fileDiffs: [String: [DiffHunk]] = [:]
    @Published var fileSideBySide: [String: [SideBySideLine]] = [:]
    @Published var expandedFiles: Set<String> = []
    @Published var searchQuery: String = ""

    private var gitService: GitService?
    private var projectRoot: String = ""
    private var diffLoadTask: Task<Void, Never>?

    /// Filtered list of files based on current filter mode and search query
    var filteredFiles: [GitFileChange] {
        var files = changedFiles
        switch filterMode {
        case .all: break
        case .staged: files = files.filter { $0.isStaged }
        case .unstaged: files = files.filter { !$0.isStaged }
        }
        if !searchQuery.isEmpty {
            files = files.filter { $0.path.localizedCaseInsensitiveContains(searchQuery) }
        }
        return files
    }

    var stagedCount: Int { changedFiles.filter { $0.isStaged }.count }
    var unstagedCount: Int { changedFiles.filter { !$0.isStaged }.count }

    func configure(gitService: GitService, projectRoot: String) {
        self.gitService = gitService
        self.projectRoot = projectRoot
    }

    func loadChanges() async {
        guard let gitService, !projectRoot.isEmpty else { return }
        isLoading = true
        defer { isLoading = false }

        let changes = await gitService.getChangedFilesForDiff(projectRoot: projectRoot)
        changedFiles = changes

        // Auto-select first file if none selected
        if selectedFile == nil, let first = changes.first {
            selectedFile = first
            await loadDiff(for: first)
        }
    }

    func loadDiff(for file: GitFileChange) async {
        guard let gitService else { return }

        let key = file.path

        // Skip if already cached
        if fileDiffs[key] != nil { return }

        let fullPath = (projectRoot as NSString).appendingPathComponent(file.path)
        let diff = await gitService.diffForProjectView(filePath: fullPath, staged: file.isStaged, projectRoot: projectRoot)
        fileDiffs[key] = diff

        // Also compute side-by-side if needed
        if displayMode == .sideBySide {
            fileSideBySide[key] = computeSideBySide(from: diff)
        }
    }

    func selectFile(_ file: GitFileChange) {
        selectedFile = file
        // Cancel any in-flight diff load to avoid race conditions
        diffLoadTask?.cancel()
        diffLoadTask = Task {
            await loadDiff(for: file)
            guard !Task.isCancelled else { return }
            if displayMode == .sideBySide, fileSideBySide[file.path] == nil {
                fileSideBySide[file.path] = computeSideBySide(from: fileDiffs[file.path] ?? [])
            }
        }
    }

    func toggleDisplayMode() {
        displayMode = displayMode == .unified ? .sideBySide : .unified
        // Generate side-by-side data if switching to that mode
        if displayMode == .sideBySide {
            for (key, hunks) in fileDiffs where fileSideBySide[key] == nil {
                fileSideBySide[key] = computeSideBySide(from: hunks)
            }
        }
    }

    func stageFile(_ file: GitFileChange) async {
        guard let gitService else { return }
        let fullPath = (projectRoot as NSString).appendingPathComponent(file.path)
        await gitService.stageFiles([fullPath])
        await loadChanges()
    }

    func unstageFile(_ file: GitFileChange) async {
        guard let gitService else { return }
        let fullPath = (projectRoot as NSString).appendingPathComponent(file.path)
        await gitService.unstageFiles([fullPath])
        await loadChanges()
    }

    func discardFile(_ file: GitFileChange) async {
        guard let gitService else { return }
        let fullPath = (projectRoot as NSString).appendingPathComponent(file.path)
        await gitService.discardChangesQuietly(filePath: fullPath)
        fileDiffs.removeValue(forKey: file.path)
        fileSideBySide.removeValue(forKey: file.path)
        await loadChanges()
    }

    func refresh() {
        fileDiffs.removeAll()
        fileSideBySide.removeAll()
        Task { await loadChanges() }
    }

    // MARK: - Side-by-side computation

    private func computeSideBySide(from hunks: [DiffHunk]) -> [SideBySideLine] {
        var result: [SideBySideLine] = []
        for hunk in hunks {
            for line in hunk.lines {
                switch line.type {
                case .context:
                    result.append(SideBySideLine(
                        leftLineNumber: line.oldLineNumber,
                        leftText: line.text,
                        leftType: .unchanged,
                        rightLineNumber: line.newLineNumber,
                        rightText: line.text,
                        rightType: .unchanged
                    ))
                case .deletion:
                    result.append(SideBySideLine(
                        leftLineNumber: line.oldLineNumber,
                        leftText: line.text,
                        leftType: .deleted,
                        rightLineNumber: nil,
                        rightText: nil,
                        rightType: .empty
                    ))
                case .addition:
                    result.append(SideBySideLine(
                        leftLineNumber: nil,
                        leftText: nil,
                        leftType: .empty,
                        rightLineNumber: line.newLineNumber,
                        rightText: line.text,
                        rightType: .added
                    ))
                }
            }
        }
        return result
    }
}
