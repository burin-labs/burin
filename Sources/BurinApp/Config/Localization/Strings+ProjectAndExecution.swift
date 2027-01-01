//
//  Strings+ProjectAndExecution.swift
//  burin
//

import Foundation

extension L10n {
    enum Worktrees {
        static let title = String(localized: "Worktrees")
        static let noWorktrees = String(localized: "No worktrees")
        static let emptyHint = String(localized: "Create a worktree to work on multiple branches simultaneously.")
        static let mainWorktree = String(localized: "main worktree")
        static let current = String(localized: "current")
        static let open = String(localized: "Open")
        static let remove = String(localized: "Remove worktree")
        static let create = String(localized: "Create worktree")
        static let createNewBranch = String(localized: "Create new branch")
        static let branch = String(localized: "Branch:")
        static let base = String(localized: "Base:")
        static let createAndOpen = String(localized: "Create & Open")
        static let environmentProfile = String(localized: "Environment profile")
        static let openEnvironmentProfile = String(localized: "Open environment profile")
        static let syncManifest = String(localized: "Worktree sync")
        static let openSyncManifest = String(localized: "Open worktree sync manifest")
        static let syncManifestSavedSource = String(localized: "saved sync manifest")
        static let syncManifestDefaultSource = String(localized: "detected sync plan")
        static let syncManifestFallback = String(
            localized: "The editor is showing detected sync paths until the saved manifest is fixed."
        )
        static let environmentProfileSavedSource = String(localized: "saved profile")
        static let environmentProfileDetectedSource = String(localized: "detected profile")
        static let environmentProfileValidationOK = String(localized: "validation ok")
        static let environmentProfileValidationFailed = String(localized: "validation failed")
        static let environmentProfileFallback = String(
            localized: "The editor is showing detected project values until the saved profile is fixed."
        )
        static let environmentProfileFixSavedProfile = String(
            localized: "Fix the saved environment profile before saving worktree settings."
        )
        static func environmentProfileSummary(
            _ source: String,
            _ validation: String,
            _ setup: String,
            _ test: String,
            _ service: String
        ) -> String {
            String(
                localized: "\(source): \(validation). Setup \(setup), test \(test), service \(service)."
            )
        }
        static func environmentProfileCommandSummary(_ runnable: Int, _ total: Int) -> String {
            String(localized: "\(runnable)/\(total)")
        }
        static func syncManifestSummary(
            _ source: String,
            _ validation: String,
            _ enabled: Int,
            _ total: Int,
            _ skipped: Int
        ) -> String {
            String(
                localized: "\(source): \(validation). Syncing \(enabled)/\(total), skipped \(skipped)."
            )
        }
        static let lifecyclePlan = String(localized: "Worktree lifecycle")
        static let lifecycleEnabled = String(localized: "Enable lifecycle hooks")
        static let runSetupOnCreate = String(localized: "Run setup after create")
        static let runTeardownOnRemove = String(localized: "Run teardown before remove")
        static let openLifecyclePlan = String(localized: "Open lifecycle plan")
        static let openLifecycleReceipts = String(localized: "Open lifecycle receipts")
        static let runSetup = String(localized: "Run setup")
        static let runTeardown = String(localized: "Run teardown")
        static let confirmRunTeardown = String(localized: "Run teardown now?")
        static let confirmRunTeardownMessage = String(localized: "Run teardown commands in %@? These commands may delete worktree-local artifacts.")
        static let refreshProfile = String(localized: "Refresh")
        static let setupCommands = String(localized: "Setup commands")
        static let teardownCommands = String(localized: "Teardown commands")
        static let testCommands = String(localized: "Test commands")
        static let serviceCommands = String(localized: "Service commands")
        static let artifactPolicies = String(localized: "Disposable artifacts")
        static let concurrencyGuards = String(localized: "Concurrency and cache guards")
        static let noArtifactPolicies = String(localized: "No disposable artifact policy detected.")
        static let noConcurrencyGuards = String(localized: "No concurrency or cache guard detected.")
        static let setupCommand = String(localized: "Setup command")
        static let teardownCommand = String(localized: "Teardown command")
        static let testCommand = String(localized: "Test command")
        static let serviceCommand = String(localized: "Service command")
        static let artifactStrategyExclude = String(localized: "exclude")
        static let artifactStrategyIsolate = String(localized: "isolate per worktree")
        static let artifactStrategyInstall = String(localized: "install from lockfile")
        static let artifactStrategySync = String(localized: "sync from main")
        static let commandLabel = String(localized: "Label")
        static let commandBody = String(localized: "Command")
        static let commandWorkingDirectory = String(localized: "Working directory")
        static let commandTimeout = String(localized: "Timeout")
        static let addSetupCommand = String(localized: "Add setup command")
        static let addTeardownCommand = String(localized: "Add teardown command")
        static let removeCommand = String(localized: "Remove command")
        static let noLifecycleReceipts = String(localized: "No lifecycle receipts yet.")
        static let syncPending = String(localized: "Sync queued")
        static let syncComplete = String(localized: "Sync complete")
        static let syncFailed = String(localized: "Sync failed")
        static let setupRunning = String(localized: "Running setup")
        static let setupComplete = String(localized: "Setup complete")
        static let teardownRunning = String(localized: "Running teardown")
        static let teardownComplete = String(localized: "Teardown complete")
        static let setupFailed = String(localized: "Setup failed")
        static let teardownFailed = String(localized: "Teardown failed")
        static let removeTitle = String(localized: "Remove worktree")
        static let removeMessage = String(localized: "Remove worktree at %@?\nBranch: %@")
        static let mergeAndRemove = String(localized: "Merge learnings & remove")
        static let removeOnly = String(localized: "Remove only")
        static let revealCurrentRoot = String(localized: "Reveal Current Root")
        static let addWorkspaceRoot = String(localized: "Add Folder to Project...")
        static let reanchorWorkspace = String(localized: "Change Project Folder...")
        static let createNewWorktree = String(localized: "Create New Worktree...")
        static let manageWorktrees = String(localized: "Manage Worktrees...")
        static let switchWorktreesOrGitActions = String(localized: "Switch worktrees or open git actions")
        static let chooseWorktreeAccessibilityHint = String(
            localized: "Choose a linked worktree, create a new worktree, or open git actions"
        )
        static func workspacePickerHelp(_ name: String) -> String {
            String(localized: "Open workspace actions for \(name)")
        }
        static func worktreePickerHelp(_ branch: String) -> String {
            String(localized: "Switch worktree from \(branch)")
        }
    }

    enum TaskWorktrees {
        static let title = String(localized: "Delegated tasks")
        static func subtitle(_ count: Int) -> String {
            String(localized: "Delegated tasks: \(count)")
        }
        static let emptyTitle = String(localized: "No delegated tasks")
        static let emptyBody = String(localized: "Delegated worktrees and worker runs will appear here when the agent spins off isolated task execution.")
        static let untitledTask = String(localized: "Untitled delegated task")
        static let worktreeLabel = String(localized: "Worktree")
        static let noExecutionContext = String(localized: "No isolated execution metadata was recorded for this task.")
        static let openWorktree = String(localized: "Open worktree")
        static let openRunLog = String(localized: "Open run log")
        static let revealRunLog = String(localized: "Reveal run log")
        static let revealSnapshot = String(localized: "Reveal snapshot")
        static func changedFiles(_ count: Int) -> String {
            String(localized: "Changed files (\(count))")
        }
        static let worktreeUnavailable = String(localized: "This worktree is no longer available on disk.")
        static let noChangesDetected = String(localized: "No changed files detected.")
        static func moreChanges(_ count: Int) -> String {
            String(localized: "More changed files: \(count)")
        }
        static func artifacts(_ count: Int) -> String {
            String(localized: "Artifacts (\(count))")
        }
        static let openArtifact = String(localized: "Open")
        static func moreArtifacts(_ count: Int) -> String {
            String(localized: "More artifacts: \(count)")
        }
        static let cleanupPreserved = String(localized: "Preserved")
        static let cleanupPending = String(localized: "Cleanup pending")
        static let cleanupRemoved = String(localized: "Removed")
        static let cleanupMissing = String(localized: "Missing")
        static let cleanupUnavailable = String(localized: "No cleanup data")
        static func branch(_ branch: String) -> String {
            String(localized: "Branch: \(branch)")
        }
        static func branchFrom(_ branch: String, base: String) -> String {
            String(localized: "Branch: \(branch) from \(base)")
        }
        static func openExplorer(_ count: Int) -> String {
            String(localized: "Open delegated task explorer (\(count))")
        }
        static let reviewChanges = String(localized: "Review changes")
        static let noBranchToReview = String(localized: "Branch and base ref are required to review changes.")
    }

    enum DelegatedReview {
        static let title = String(localized: "Review delegated work")
        static let close = String(localized: "Close")
        static let openWorktree = String(localized: "Open worktree")
        static let refresh = String(localized: "Refresh")

        static let tabFiles = String(localized: "Files")
        static let tabCommits = String(localized: "Commits")
        static let tabArtifacts = String(localized: "Artifacts")

        static let metadataSection = String(localized: "Branch")
        static let baseLabel = String(localized: "Base")
        static let branchLabel = String(localized: "Branch")
        static let worktreeLabel = String(localized: "Worktree")
        static let targetRepoLabel = String(localized: "Apply to")
        static let noCommits = String(localized: "No commits between base and branch.")
        static let noFiles = String(localized: "No file-level changes detected.")
        static let noArtifacts = String(localized: "No artifacts recorded for this delegated task.")
        static let selectFilePrompt = String(localized: "Select a file to inspect its diff.")
        static let loadingDiff = String(localized: "Loading diff...")
        static let summaryStatsZero = String(localized: "No changes")
        static func summaryStats(_ files: Int, _ insertions: Int, _ deletions: Int) -> String {
            if files == 0 && insertions == 0 && deletions == 0 {
                return summaryStatsZero
            }
            return String(localized: "Files: \(files), +\(insertions) / -\(deletions)")
        }

        static let actionsHeader = String(localized: "Apply to current branch")
        static let strategyLabel = String(localized: "Strategy")
        static let strategySquash = String(localized: "Squash merge")
        static let strategyMerge = String(localized: "Merge commit")
        static let strategyCherryPick = String(localized: "Cherry-pick")
        static let strategySquashHint = String(localized: "Combine all commits into a single squash commit on the current branch.")
        static let strategyMergeHint = String(localized: "Create a non-fast-forward merge commit that preserves the worker history.")
        static let strategyCherryPickHint = String(localized: "Replay each worker commit on the current branch.")
        static let commitMessageLabel = String(localized: "Commit message")
        static let applyButton = String(localized: "Apply")
        static let applying = String(localized: "Applying...")
        static let exportPatch = String(localized: "Export patches")
        static let exportingPatch = String(localized: "Exporting patches...")
        static let openPullRequest = String(localized: "Open pull request")
        static let openingPullRequest = String(localized: "Opening pull request...")
        static let openPRLink = String(localized: "Open in browser")
        static let revealInFinder = String(localized: "Reveal in Finder")
        static let prTitleLabel = String(localized: "Title")
        static let prBodyLabel = String(localized: "Body")
        static let prDraftLabel = String(localized: "Open as draft")
        static let dismiss = String(localized: "Dismiss")

        static func applySuccess(_ strategy: String, _ branch: String) -> String {
            String(localized: "Applied \(branch) using \(strategy).")
        }
        static func exportSuccess(_ count: Int, _ directory: String) -> String {
            count == 1
                ? String(localized: "Exported one patch file to \(directory).")
                : String(localized: "Exported \(count) patch files to \(directory).")
        }
        static let prSuccess = String(localized: "Pull request created.")

        static let errorMissingMetadata = String(localized: "Worker branch and base ref are required for review actions.")
        static let errorDirtyWorkingTree = String(localized: "The target working tree has uncommitted changes. Commit, stash, or discard them before applying delegated work.")
    }

    enum PullRequests {
        static let title = String(localized: "Pull requests")
        static let clearAuthorFilter = String(localized: "Clear author filter")
        static let filterMenu = String(localized: "Filter pull requests")
        static let refresh = String(localized: "Refresh pull requests")
        static let loading = String(localized: "Loading pull requests...")
        static let retry = String(localized: "Retry")
        static let empty = String(localized: "No pull requests")
        static let commentsMayHaveMoved = String(localized: "New commits arrived. Check that your line comments are still on the right lines.")
        static let chatIsBusy = String(localized: "The chat is busy. Try again when it has finished.")
        static let chooseModel = String(localized: "Choose a model to continue.")
        static func filesMissing(_ count: Int) -> String {
            String(localized: "Files not shown by GitHub: \(count). You can comment or request changes, but not approve.")
        }
        static let draft = String(localized: "Draft")
        static func emptyForState(_ state: String) -> String {
            String(localized: "No \(state) PRs found")
        }
    }

    enum RunConfigurations {
        static let runSelected = String(localized: "Run selected configuration")
        static let noConfigurations = String(localized: "No configurations")
        static let editConfigurations = String(localized: "Edit configurations...")
        static let noConfig = String(localized: "No configuration")
        static let title = String(localized: "Run configurations")
        static let autoDetected = String(localized: "auto-detected")
        static let selectConfiguration = String(localized: "Select a configuration")
        static let name = String(localized: "Name:")
        static let namePlaceholder = String(localized: "Configuration name")
        static let type = String(localized: "Type:")
        static let command = String(localized: "Command:")
        static let commandPlaceholder = String(localized: "e.g., npm run dev")
        static let arguments = String(localized: "Arguments:")
        static let argumentsPlaceholder = String(localized: "Space-separated")
        static let workingDirectory = String(localized: "Working dir:")
        static let workingDirectoryPlaceholder = String(localized: "Project root")
        static let environmentVariables = String(localized: "Environment variables (KEY=VALUE, one per line):")
        static let add = String(localized: "Add configuration")
        static let remove = String(localized: "Remove selected configuration")
        static let close = String(localized: "Close run configurations")
    }

    enum Terminal {
        static let splitSingle = String(localized: "Single")
        static let splitHorizontal = String(localized: "Split Horizontal")
        static let splitVertical = String(localized: "Split Vertical")
        static let splitTerminal = String(localized: "Split Terminal")
        static let closeTab = String(localized: "Close Terminal Tab")
        static let rename = String(localized: "Rename...")
        static let close = String(localized: "Close")
        static let newTab = String(localized: "New Terminal Tab")
        static let namePlaceholder = String(localized: "Name")
    }

    enum Notebook {
        static let title = String(localized: "Pipeline notebook")
        static let addCell = String(localized: "Add cell")
        static let stop = String(localized: "Stop")
        static let runAll = String(localized: "Run all")
        static let clearOutputs = String(localized: "Clear outputs")
        static let reset = String(localized: "Reset")
        static let close = String(localized: "Close notebook")
        static let runCell = String(localized: "Run cell")
        static let deleteCell = String(localized: "Delete cell")
    }

    enum Debug {
        static let variables = String(localized: "VARIABLES")
        static let watch = String(localized: "WATCH")
        static let noVariables = String(localized: "No variables")
        static let notPaused = String(localized: "Not paused")
        static let addExpression = String(localized: "Add expression...")
        static let notAvailable = String(localized: "not available")
        static let continueExecution = String(localized: "Continue")
        static let pause = String(localized: "Pause")
        static let stepOver = String(localized: "Step Over")
        static let stepInto = String(localized: "Step Into")
        static let stepOut = String(localized: "Step Out")
        static let restart = String(localized: "Restart")
        static let stop = String(localized: "Stop")
    }

    enum Git {
        static func changedFiles(_ count: Int) -> String { String(localized: "\(count) changed") }
        static func worktreeFromBranch(_ base: String) -> String { String(localized: "(from \(base))") }
    }
}
