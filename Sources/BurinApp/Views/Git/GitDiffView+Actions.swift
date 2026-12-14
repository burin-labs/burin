//
//  GitDiffView+Actions.swift
//  burin
//

import SwiftUI

// MARK: - GitDiffView Data Loading & Actions

extension GitDiffView {

    func loadDiff() async {
        isLoading = true
        errorMessage = nil

        let branch = await gitService.getCurrentBranch(at: projectRoot)
        branchName = branch

        // Get the old version from HEAD
        let headContent = await gitService.showFile(atCommit: "HEAD", filePath: relativePath)

        // Read the current working copy from disk
        let currentContent: String?
        do {
            currentContent = try String(contentsOfFile: filePath, encoding: .utf8)
        } catch {
            currentContent = nil
        }

        guard let newText = currentContent else {
            errorMessage = String(localized: "Could not read working copy of file.")
            isLoading = false
            return
        }

        let oldText = headContent ?? ""
        oldContent = oldText
        newContent = newText

        let editScript = DiffEngine.editScript(old: splitLines(oldText), new: splitLines(newText))
        sideBySideLines = buildSideBySideLines(editScript: editScript, old: splitLines(oldText), new: splitLines(newText))

        isLoading = false
    }

    func splitLines(_ text: String) -> [String] {
        if text.isEmpty { return [] }
        var lines: [String] = []
        text.enumerateLines { line, _ in
            lines.append(line)
        }
        return lines
    }

    func buildSideBySideLines(editScript: [DiffEngine.EditOp], old: [String], new: [String]) -> [SideBySideLine] {
        var result: [SideBySideLine] = []
        var i = 0

        while i < editScript.count {
            let op = editScript[i]

            switch op {
            case .equal(let oldIdx, let newIdx):
                result.append(SideBySideLine(
                    leftLineNumber: oldIdx + 1,
                    leftText: old[oldIdx],
                    leftType: .unchanged,
                    rightLineNumber: newIdx + 1,
                    rightText: new[newIdx],
                    rightType: .unchanged
                ))
                i += 1

            case .delete(let oldIdx):
                // Check if next op is an insert (making this a modification)
                if i + 1 < editScript.count, case .insert(let newIdx) = editScript[i + 1] {
                    result.append(SideBySideLine(
                        leftLineNumber: oldIdx + 1,
                        leftText: old[oldIdx],
                        leftType: .modified,
                        rightLineNumber: newIdx + 1,
                        rightText: new[newIdx],
                        rightType: .modified
                    ))
                    i += 2
                } else {
                    result.append(SideBySideLine(
                        leftLineNumber: oldIdx + 1,
                        leftText: old[oldIdx],
                        leftType: .deleted,
                        rightLineNumber: nil,
                        rightText: nil,
                        rightType: .empty
                    ))
                    i += 1
                }

            case .insert(let newIdx):
                result.append(SideBySideLine(
                    leftLineNumber: nil,
                    leftText: nil,
                    leftType: .empty,
                    rightLineNumber: newIdx + 1,
                    rightText: new[newIdx],
                    rightType: .added
                ))
                i += 1
            }
        }

        return result
    }

    // MARK: - Actions

    func stageFile() async {
        do {
            try await gitService.stage(files: [relativePath])
            gitService.refresh(projectRoot: projectRoot)
        } catch {
            errorMessage = String(localized: "Failed to stage: \(error.localizedDescription)")
        }
    }

    func discardFile() async {
        do {
            try await gitService.discardChanges(filePath: relativePath)
            gitService.refresh(projectRoot: projectRoot)
            await loadDiff()
        } catch {
            errorMessage = String(localized: "Failed to discard: \(error.localizedDescription)")
        }
    }
}
