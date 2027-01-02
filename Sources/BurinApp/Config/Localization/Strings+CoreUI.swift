//
//  Strings+CoreUI.swift
//  burin
//

import Foundation

extension L10n {
    enum Common {
        static let save = String(localized: "Save")
        static let cancel = String(localized: "Cancel")
        static let delete = String(localized: "Delete")
        static let create = String(localized: "Create")
        static let rename = String(localized: "Rename")
        static let close = String(localized: "Close")
        static let dismiss = String(localized: "Dismiss")
        static let reset = String(localized: "Reset")
        static let refresh = String(localized: "Refresh")
        static let install = String(localized: "Install")
        static let copyPath = String(localized: "Copy Path")
        static let copyRelativePath = String(localized: "Copy Relative Path")
        static let revealInFinder = String(localized: "Reveal in Finder")
    }

    /// Menu-bar chrome that is not a shortcut-bearing command: submenu
    /// headings, empty states, and items no other surface offers.
    ///
    /// Anything the user can also reach from the command palette, the Settings
    /// keybinding list, or the help center is named once in
    /// `spec/keybinding-catalog.json` and read through `CommandLabel` instead
    /// (#6365). Adding a command's name back here forks it.
    enum Menu {
        static let newWindow = String(localized: "New Window")
        static let checkForUpdates = String(localized: "Check for Updates\u{2026}")
        static let openRepoWithHandoff = String(localized: "Open Repo in New Window with Handoff...")
        static let recentProjects = String(localized: "Recent Projects")
        static let noRecentProjects = String(localized: "No Recent Projects")
        static let clearRecentProjects = String(localized: "Clear Recent Projects")
        static let showDebugBar = String(localized: "Show Debug Bar")
        static let burinHome = String(localized: "Burin Home")
        static let editRunConfigurations = String(localized: "Edit Run Configurations...")
        static let pull = String(localized: "Pull")
        static let manageWorktrees = String(localized: "Manage Worktrees...")
        static let browseExtensions = String(localized: "Browse Extensions...")
        static let planMode = String(localized: "Plan Mode...")
        static let showEngineVersion = String(localized: "Show Engine Version\u{2026}")
        static let revealProjectInFinder = String(localized: "Reveal Project in Finder")
        static let reviewAgentChanges = String(localized: "Review Agent Changes")
        static let analyzeProjectConventions = String(localized: "Analyze Project Conventions...")
        static let debugCurrentFile = String(localized: "Debug Current File")
        static let importPack = String(localized: "Import Pack\u{2026}")
    }

    enum FileTree {
        static let codeIntelligenceNeedsTrust = String(localized: "Code intelligence is off until you trust it.")
        static let openFolder = String(localized: "Open folder")
        static let openFolderToBegin = String(localized: "Open a folder to begin")
        static let openFolderHint = String(localized: "Choose a project folder to start browsing files")
        static let newFile = String(localized: "New File...")
        static let newFolder = String(localized: "New Folder...")
        static let rename = String(localized: "Rename...")
        static let duplicate = String(localized: "Duplicate")
        static let revealInFinder = String(localized: "Reveal in Finder")
        static let copyPath = String(localized: "Copy Path")
        static let copyRelativePath = String(localized: "Copy Relative Path")
        static let moveToTrash = String(localized: "Move to Trash")
        static let openCanvas = String(localized: "Open Canvas")
        static let newCanvas = String(localized: "New Canvas")
        static let fileNamePlaceholder = String(localized: "File name")
        static let folderNamePlaceholder = String(localized: "Folder name")
        static let renamePlaceholder = String(localized: "New name")
        static let loading = String(localized: "Loading…")
        static let loadingFolderContents = String(localized: "Loading folder contents")
        static let emptyFolder = String(localized: "Empty folder")
        static let emptyFolderHint = String(localized: "This folder does not contain any visible files")
        static let folderDeleteWarning = String(localized: "This folder and all its contents will be moved to the Trash.")
        static let fileDeleteWarning = String(localized: "This file will be moved to the Trash.")
        static func deleteConfirmation(_ name: String) -> String {
            String(localized: "Delete \"\(name)\"?")
        }
        static let operationFailedTitle = String(localized: "Operation Failed")
        static func createFileFailed(_ name: String) -> String {
            String(localized: "Could not create the file \"\(name)\". A file or folder with that name may already exist, or the location is not writable.")
        }
        static func createFolderFailed(_ name: String) -> String {
            String(localized: "Could not create the folder \"\(name)\". A file or folder with that name may already exist, or the location is not writable.")
        }
        static func renameFailed(_ name: String) -> String {
            String(localized: "Could not rename to \"\(name)\". An item with that name may already exist, or the location is not writable.")
        }
        static func deleteFailed(_ name: String) -> String {
            String(localized: "Could not move \"\(name)\" to the Trash. The item may be locked or the location is not writable.")
        }
    }

    enum FirstRunSetup {
        static let continueButton = String(localized: "Continue")
    }

    enum Welcome {
        static let appName = String(localized: "Burin Code")
        static let subtitle = String(localized: "Craft what you love.")
        static let openFolder = String(localized: "Open folder")
        static let newProject = String(localized: "New project")
        static let recentProjects = String(localized: "Recent projects")
        static let createWithAI = String(localized: "Create a project with AI")
        static let createWithAIHint = String(localized: "Open or create a folder, then ask Burin to:")
        static let customizeBurin = String(localized: "Customize Burin")
        static let keyboardHintOpen = String(localized: "\u{2318}O to open a folder")
        static let removeFromRecent = String(localized: "Remove from recent projects")
        static let customizeHelp = String(localized: "Open the setup wizard to customize your editor")
    }

    enum EngineBridge {
        static let restarting = String(localized: "Restarting Burin engine\u{2026}")
        static let crashedFallback = String(localized: "Burin engine bridge stopped unexpectedly.")
        static let retry = String(localized: "Retry")
    }

    enum Notifications {
        static let title = String(localized: "Notifications")
        static let markAllRead = String(localized: "Mark all read")
        static let clear = String(localized: "Clear")
        static let empty = String(localized: "No notifications")
        static let showDetails = String(localized: "Show details")
        static let hideDetails = String(localized: "Hide details")
        static let dismiss = String(localized: "Dismiss notification")
    }

    enum EmptyState {
        static let noFileSelected = String(localized: "No file selected")
        static let selectFile = String(localized: "Select a file from the sidebar")
        static let quickOpenHint = String(localized: "\u{2318}P to quick open")
        static let noProblemsFound = String(localized: "No problems found")
    }

    enum Dialog {
        static let create = String(localized: "Create")
        static let cancel = String(localized: "Cancel")
        static let delete = String(localized: "Delete")
        static let dontSave = String(localized: "Don’t Save")
        static let save = String(localized: "Save")
        static let newFile = String(localized: "New File")
        static let newFolder = String(localized: "New Folder")
        static let rename = String(localized: "Rename")
        static let deletedOnDisk = String(localized: "This file was deleted on disk. Save to recreate it.")
        static func saveChangesQuestion(_ fileName: String) -> String {
            String(localized: "Do you want to save changes to \(fileName)?")
        }
    }

    enum Settings {
        static let title = String(localized: "Settings")
        static let close = String(localized: "Close settings")
        static let general = String(localized: "General")
        static let agent = String(localized: "Agent")
        static let editor = String(localized: "Editor")
        static let modelsAndKeys = String(localized: "Models & keys")
        static let changeSpendingLimit = String(localized: "Change spending limit")
        static let tools = String(localized: "Tools")
        static let permissions = String(localized: "Permissions")
        static let skillTrust = String(localized: "Skill trust")
        static let keyboardShortcuts = String(localized: "Keyboard shortcuts")
        static let appearance = String(localized: "Appearance")
        static let environment = String(localized: "Environment")
        static let telemetry = String(localized: "Telemetry")
        static let advanced = String(localized: "Advanced")
        static let categories = String(localized: "Settings categories")
        static let appSection = String(localized: "Language and tips")
        static let appearanceAndAccessibility = String(localized: "Appearance & accessibility")
        static let toolsAndSkills = String(localized: "Tools & skills")
        static let permissionsAndPrivacy = String(localized: "Permissions & privacy")
        static let resetToDefaults = String(localized: "Reset to defaults")
        static let refresh = String(localized: "Refresh")
    }

    enum Tooltip {
        static let openFolder = String(localized: "Open Folder")
        static let splitRight = String(localized: "Split Editor Right")
        static let splitDown = String(localized: "Split Editor Down")
        static let markdownPreview = String(localized: "Toggle Markdown Preview")
        static let quickOpen = String(localized: "Quick Open")
        static let settings = String(localized: "Settings")
        static let resizeHandle = String(localized: "Drag to resize. Double-click to collapse or restore.")
    }

    enum PendingRequests {
        static func badge(_ count: Int) -> String {
            count > 99 ? "99+" : String(count)
        }

        static func label(_ count: Int) -> String {
            count == 1
                ? String(localized: "1 pending request")
                : String(localized: "\(count) pending requests")
        }
    }

    enum Accessibility {
        static let verticalResize = String(localized: "Vertical resize handle")
        static let horizontalResize = String(localized: "Horizontal resize handle")
        static let splitEditorRight = String(localized: "Split Editor Right")
        static let splitEditorDown = String(localized: "Split Editor Down")
        static let toggleMarkdownPreview = String(localized: "Toggle Markdown Preview")
        static let quickOpen = String(localized: "Quick Open")
        static let closeChat = String(localized: "Close chat")
        static let closeBanner = String(localized: "Dismiss banner")
        static let clearConversation = String(localized: "Clear conversation")
        static let switchToIDELayout = String(localized: "Switch to IDE layout")
        static let openMessageInEditor = String(localized: "Open message in editor")
        static let removeAttachedResource = String(localized: "Remove attached resource")
        static let toggleReplace = String(localized: "Show or hide replace options")
        static let closeFindReplace = String(localized: "Close find and replace")
        static let copyCode = String(localized: "Copy code")
        static let applyCode = String(localized: "Apply code")
        static let expanded = String(localized: "Expanded")
        static let collapsed = String(localized: "Collapsed")
        static func file(_ name: String) -> String { String(localized: "File: \(name)") }
        static func folder(_ name: String) -> String { String(localized: "Folder: \(name)") }
    }
}

extension L10n {
    enum LeaveProject {
        static let unsavedChanges = String(localized: "You have unsaved changes")
        static let changesWillBeLost = String(localized: "Your changes will be lost if you don’t save them.")
        static let stillWorking = String(localized: "The assistant is still working")
        static let stopsReply = String(localized: "The reply being written now will stop.")
        static let stopReply = String(localized: "Stop Reply")
        static let saveAll = String(localized: "Save All")
        static let chooseAnotherPlace = String(localized: "Choose another name or folder, or cancel and save that file first.")
        static func placeHasUnsavedChanges(_ fileName: String) -> String {
            String(localized: "\(fileName) is open with unsaved changes")
        }
    }

    enum FileLink {
        static func notOpened(_ fileName: String) -> String { String(localized: "\(fileName) was not opened") }
        static let needsItsProject = String(localized: "It is in no open project. Open its folder first with File > Open Folder...")
    }
}
