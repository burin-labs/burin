//
//  Strings+EditorSurface.swift
//  burin
//

import Foundation

extension L10n {
    enum PeekDefinition {
        static let goTo = String(localized: "Go to")
        static let goToHelp = String(localized: "Go to definition (Enter)")
        static let closeHelp = String(localized: "Close (Escape)")
        static let close = String(localized: "Close")
    }

    enum ReviewBanner {
        static let review = String(localized: "Review")
        static let dismiss = String(localized: "Dismiss")
        static let reviewHelp = String(localized: "Review branch against base (⌥⇧R)")
        static let reviewAccessibility = String(localized: "Review branch against base")
        static let committedTo = String(localized: "Committed to ")
        static let reviewSuffix = String(localized: ". Review changes?")
    }

    enum ArtifactPreview {
        static let saveChanges = String(localized: "Save changes")
        static let editFile = String(localized: "Edit file")
        static let copyFilePath = String(localized: "Copy file path")
        static let openInEditor = String(localized: "Open in IDE editor")
        static let close = String(localized: "Close")
        static let collapseToolCall = String(localized: "Collapse tool call")
        static let expandToolCall = String(localized: "Expand tool call")
    }

    enum BottomPanel {
        static let terminal = String(localized: "TERMINAL")
        static let problems = String(localized: "PROBLEMS")
        static let output = String(localized: "OUTPUT")
    }

    enum StatusBar {
        static let recovery = String(localized: "Recovery")
        static let recoveryCopiesEnabled = String(localized: "Recovery copies enabled")
        static let goBack = String(localized: "Go Back")
        static let goForward = String(localized: "Go Forward")
        static let about = String(localized: "About Burin Code")
        static let appName = String(localized: "BURIN")
        static let pendingEdits = String(localized: "Pending edits awaiting approval")
        static let editCheckpoints = String(localized: "Edit checkpoints")
        static func cursorPosition(line: Int, col: Int) -> String {
            String(localized: "Ln \(line), Col \(col)")
        }
        static func lineCount(_ count: Int) -> String { String(localized: "\(count) lines") }
        static func lspRunning(_ lang: String) -> String { String(localized: "\(lang) language server running") }
        static func lspStopped(_ lang: String) -> String { String(localized: "\(lang) language server stopped") }
    }

    enum FindReplace {
        static let find = String(localized: "Find")
        static let caseSensitive = String(localized: "Case sensitive")
        static let previousMatch = String(localized: "Previous match")
        static let nextMatch = String(localized: "Next match")
    }

    enum FindReplaceExt {
        static let replace = String(localized: "Replace")
        static let wholeWord = String(localized: "Whole word")
        static let regex = String(localized: "Regular expression")
        static let noResults = String(localized: "No results")
        static let invalidRegex = String(localized: "Invalid regex")
        static let replaceCurrent = String(localized: "Replace current")
        static let replaceAll = String(localized: "Replace all")
    }

    enum ProblemPanel {
        static let errors = String(localized: "Errors")
        static let warnings = String(localized: "Warnings")
        static let info = String(localized: "Info")
        static let hints = String(localized: "Hints")
    }

    enum ProjectSearch {
        static let searchPlaceholder = String(localized: "Search in project...")
        static let allFiles = String(localized: "All Files")
        static let fileTypeFilter = String(localized: "File type filter")
        static let fileTypeFilterHint = String(localized: "Filter search results by language")
        static let editAll = String(localized: "Edit all")
        static let editAllHelp = String(localized: "Edit all results in a multibuffer")
        static let editAllHint = String(localized: "Open all search results in a multibuffer for batch editing")
        static let close = String(localized: "Close search")
        static let closeHint = String(localized: "Close project search")
        static let filters = String(localized: "Filters")
        static let showFilters = String(localized: "Show search filters")
        static let hideFilters = String(localized: "Hide search filters")
        static let filtersHint = String(localized: "Toggle include and exclude search filters")
        static let noResults = String(localized: "No results found")
        static let replace = String(localized: "Replace")
        static let replaceAll = String(localized: "Replace All")
        static let replaceAction = String(localized: "Replace")
        static let include = String(localized: "Include:")
        static let exclude = String(localized: "Exclude:")
        static let includePlaceholder = String(localized: "e.g. *.swift")
        static let excludePlaceholder = String(localized: "e.g. test/**")
        static let toggleReplaceHint = String(localized: "Show or hide replace controls")
        static func replaceConfirmation(occurrences: Int, files: Int) -> String {
            String(localized: "Replace matches? Occurrences: \(occurrences), files: \(files).")
        }
    }

    enum TabBar {
        static let closeTab = String(localized: "Close Tab")
        static let pinTab = String(localized: "Pin tab")
        static let unpinTab = String(localized: "Unpin tab")
        static let closeOthers = String(localized: "Close Others")
        static let closeToLeft = String(localized: "Close Tabs to the Left")
        static let closeToRight = String(localized: "Close Tabs to the Right")
        static let pinnedTab = String(localized: "Pinned tab")
        static let newFile = String(localized: "File")
        static let createNewFile = String(localized: "Create a new file")
        static let overflowTabs = String(localized: "Open tabs")
    }

    enum Editor {
        static let resolveConflictsHint = String(localized: "Resolve conflicts manually, then save")
        static let generatingEdit = String(localized: "Generating edit...")
        static let deletedOnDisk = String(localized: "This file was deleted on disk. Save to recreate it.")
        static func mergeConflicts(_ count: Int) -> String {
            String(localized: "Merge conflicts detected: \(count)")
        }
    }

    enum Diagnostics {
        static let dismiss = String(localized: "Dismiss")
        static let loadingFixes = String(localized: "Loading fixes...")
        static let fixWithAI = String(localized: "Fix with AI")
        static let rejectChange = String(localized: "Reject this change")
        static let acceptChange = String(localized: "Accept this change")
        static let filter = String(localized: "Filter")
        static let expandAll = String(localized: "Expand All")
        static let collapseAll = String(localized: "Collapse All")
        static func lineNumber(_ line: Int) -> String { String(localized: "Ln \(line)") }
    }

    enum TabBarExt {
        static let closeAll = String(localized: "Close All")
        static let copyFileName = String(localized: "Copy File Name")
        static let openInTerminal = String(localized: "Open in Terminal")
        static let quickOpenHint = String(localized: "Open the file search and command palette, including \(L10n.CommandPalette.loadSkillTitle)…")
        static let settingsHint = String(localized: "Open Burin settings")
        static let closeTabHint = String(localized: "Close this tab")
        static let filterSiblingsHint = String(localized: "Filter the sibling files and folders shown below")
        static func bottomPanel(_ title: String) -> String { String(localized: "Open \(title) panel") }
    }

    enum Breadcrumbs {
        static let filter = String(localized: "Filter...")
    }

    enum ScanProgress {
        static let dismiss = String(localized: "Dismiss")
    }

    enum GitStatus {
        static let commitChanges = String(localized: "Commit Changes")
        static let viewProjectDiff = String(localized: "View Project Diff")
        static let manageWorktrees = String(localized: "Manage Worktrees")
        static let openBranchActions = String(localized: "Open Git branch actions")
        static let openProjectDiffHint = String(localized: "Open the project diff view")
        static func openGitActions(_ branch: String) -> String {
            String(localized: "Open Git actions for \(branch)")
        }
        static func changedFiles(_ count: Int) -> String {
            String(localized: "\(count) changed")
        }
        static func branch(_ name: String) -> String {
            String(localized: "Git branch \(name)")
        }
        static func branchFrom(_ name: String, base: String) -> String {
            String(localized: "Git branch \(name), from \(base)")
        }
        static func ahead(_ count: Int) -> String {
            String(localized: "\(count) commits ahead")
        }
        static func behind(_ count: Int) -> String {
            String(localized: "\(count) commits behind")
        }
    }

    enum SplitEditor {
        static let emptyPane = String(localized: "Empty pane")
        static let noFile = String(localized: "No file")
        static let selectFile = String(localized: "Select a file")
        static let splitRight = String(localized: "Split Right")
        static let splitRightHint = String(localized: "Create a pane to the right of the current editor")
        static let splitDown = String(localized: "Split Down")
        static let splitDownHint = String(localized: "Create a pane below the current editor")
        static let closePane = String(localized: "Close Pane")
        static let closePaneHint = String(localized: "Close this editor pane")
        static let focusPaneHint = String(localized: "Focus this editor pane")
    }
}
