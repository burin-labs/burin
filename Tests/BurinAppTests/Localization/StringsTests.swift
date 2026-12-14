import XCTest
@testable import BurinApp

/// Tests for L10n centralized string constants.
final class StringsTests: XCTestCase {

    /// `L10n.Menu` now holds only menu-bar chrome. The names of commands the
    /// user can also reach from the palette, Settings, or the help center moved
    /// to `spec/keybinding-catalog.json` and are read through `CommandLabel`
    /// (#6365), which is why the entries this used to cover are gone.
    func testMenuStringsNotEmpty() {
        XCTAssertFalse(L10n.Menu.recentProjects.isEmpty)
        XCTAssertFalse(L10n.Menu.openRepoWithHandoff.isEmpty)
        XCTAssertFalse(L10n.Menu.manageWorktrees.isEmpty)
        XCTAssertFalse(L10n.Menu.browseExtensions.isEmpty)
        XCTAssertFalse(L10n.Menu.importPack.isEmpty)
    }

    func testFileTreeStringsNotEmpty() {
        XCTAssertFalse(L10n.FileTree.openFolder.isEmpty)
        XCTAssertFalse(L10n.FileTree.openFolderToBegin.isEmpty)
        XCTAssertFalse(L10n.FileTree.rename.isEmpty)
        XCTAssertFalse(L10n.FileTree.moveToTrash.isEmpty)
        XCTAssertFalse(L10n.FileTree.openFolderHint.isEmpty)
        XCTAssertFalse(L10n.FileTree.fileNamePlaceholder.isEmpty)
        XCTAssertFalse(L10n.FileTree.folderNamePlaceholder.isEmpty)
        XCTAssertFalse(L10n.FileTree.renamePlaceholder.isEmpty)
        XCTAssertFalse(L10n.FileTree.loading.isEmpty)
        XCTAssertFalse(L10n.FileTree.loadingFolderContents.isEmpty)
        XCTAssertFalse(L10n.FileTree.emptyFolder.isEmpty)
        XCTAssertFalse(L10n.FileTree.emptyFolderHint.isEmpty)
        XCTAssertTrue(L10n.FileTree.deleteConfirmation("main.swift").contains("main.swift"))
    }

    func testDialogStringsNotEmpty() {
        XCTAssertFalse(L10n.Dialog.create.isEmpty)
        XCTAssertFalse(L10n.Dialog.cancel.isEmpty)
        XCTAssertFalse(L10n.Dialog.delete.isEmpty)
        XCTAssertFalse(L10n.Dialog.save.isEmpty)
        XCTAssertFalse(L10n.Dialog.dontSave.isEmpty)
        XCTAssertTrue(L10n.Dialog.saveChangesQuestion("main.swift").contains("main.swift"))
    }

    func testAccessibilityStringInterpolation() {
        let fileLabel = L10n.Accessibility.file("main.swift")
        XCTAssertTrue(fileLabel.contains("main.swift"))

        let folderLabel = L10n.Accessibility.folder("Sources")
        XCTAssertTrue(folderLabel.contains("Sources"))
    }

    func testAgentDiffHelpersProduceMeaningfulText() {
        XCTAssertFalse(L10n.AgentDiff.agentChanges.isEmpty)
        XCTAssertTrue(L10n.AgentDiff.fileCount(1).contains("1"))
        XCTAssertTrue(L10n.AgentDiff.fileCount(3).contains("3"))
        XCTAssertTrue(L10n.AgentDiff.pending(2).contains("2"))
        XCTAssertTrue(L10n.AgentDiff.accepted(1).contains("1"))
        XCTAssertTrue(L10n.AgentDiff.rejected(4).contains("4"))
        XCTAssertFalse(L10n.AgentDiff.reviewCarefullyHint.isEmpty)
    }

    func testChatStringHelpersIncludeDynamicValues() {
        XCTAssertTrue(L10n.Chat.step(4).contains("4"))
        XCTAssertTrue(L10n.Chat.fill(2, 5).contains("2"))
        XCTAssertTrue(L10n.Chat.fill(2, 5).contains("5"))
        XCTAssertTrue(L10n.Chat.rejected(3).contains("3"))
    }

    func testOnboardingStringsNotEmpty() {
        XCTAssertFalse(L10n.Onboarding.skipSetup.isEmpty)
        XCTAssertFalse(L10n.Onboarding.welcomeTitle.isEmpty)
        XCTAssertFalse(L10n.Onboarding.importTitle.isEmpty)
        XCTAssertFalse(L10n.Onboarding.profileTitle.isEmpty)
        XCTAssertFalse(L10n.Onboarding.appearanceTitle.isEmpty)
        XCTAssertFalse(L10n.Onboarding.readyTitle.isEmpty)
        XCTAssertTrue(L10n.Onboarding.size(14).contains("14"))
        XCTAssertFalse(L10n.Onboarding.featureTooltip(.showMinimap).isEmpty)
    }

    func testFindReplaceChromeStringsNotEmpty() {
        XCTAssertFalse(L10n.FindReplaceChrome.searchHint.isEmpty)
        XCTAssertFalse(L10n.FindReplaceChrome.previousHint.isEmpty)
        XCTAssertFalse(L10n.FindReplaceChrome.nextHint.isEmpty)
        XCTAssertFalse(L10n.FindReplaceChrome.closeHint.isEmpty)
        XCTAssertFalse(L10n.FindReplaceChrome.replaceHint.isEmpty)
        XCTAssertFalse(L10n.FindReplaceChrome.replaceCurrentHint.isEmpty)
        XCTAssertFalse(L10n.FindReplaceChrome.replaceAllHint.isEmpty)
        XCTAssertTrue(L10n.FindReplaceChrome.replacedCount(3).contains("3"))
    }

    func testEditorHelperStringsNotEmpty() {
        XCTAssertFalse(L10n.EditorHelpers.renameSymbol.isEmpty)
        XCTAssertFalse(L10n.EditorHelpers.newNamePlaceholder.isEmpty)
        XCTAssertFalse(L10n.EditorHelpers.goToLine.isEmpty)
        XCTAssertFalse(L10n.EditorHelpers.go.isEmpty)
        XCTAssertTrue(L10n.EditorHelpers.references(4).contains("4"))
        XCTAssertTrue(L10n.EditorHelpers.lineNumberPlaceholder(120).contains("120"))
        XCTAssertTrue(L10n.EditorHelpers.lineOutOfRange(120).contains("120"))
    }

    func testStatusBarExtendedStringsNotEmpty() {
        XCTAssertFalse(L10n.StatusBarExt.revealProjectRootHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.acpNotebookHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.previousLocationHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.nextLocationHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.openAIPanelHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.pendingEditsHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.checkpointsHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.notificationsHint.isEmpty)
        XCTAssertFalse(L10n.StatusBarExt.aboutHint.isEmpty)
        XCTAssertTrue(L10n.StatusBarExt.currentModelHelp("Claude").contains("Claude"))
        XCTAssertTrue(L10n.StatusBarExt.notificationsHelp(4).contains("4"))
    }

    func testNavigationChromeStringsNotEmpty() {
        XCTAssertFalse(L10n.OutlineExt.title.isEmpty)
        XCTAssertFalse(L10n.OutlineExt.collapse.isEmpty)
        XCTAssertFalse(L10n.OutlineExt.expand.isEmpty)
        XCTAssertFalse(L10n.OutlineExt.toggleHint.isEmpty)
        XCTAssertTrue(L10n.OutlineExt.jumpToSymbol("AppDelegate").contains("AppDelegate"))

        XCTAssertFalse(L10n.CommandPaletteExt.openFileHint.isEmpty)
        XCTAssertFalse(L10n.CommandPaletteExt.runActionHint.isEmpty)
        XCTAssertTrue(L10n.CommandPaletteExt.openFileFrom("Sources/BurinApp").contains("Sources/BurinApp"))

        XCTAssertFalse(L10n.GitStatus.commitChanges.isEmpty)
        XCTAssertFalse(L10n.GitStatus.viewProjectDiff.isEmpty)
        XCTAssertFalse(L10n.GitStatus.manageWorktrees.isEmpty)
        XCTAssertTrue(L10n.GitStatus.branch("main").contains("main"))
        XCTAssertTrue(L10n.GitStatus.branchFrom("feature", base: "main").contains("main"))

        XCTAssertFalse(L10n.SplitEditor.emptyPane.isEmpty)
        XCTAssertFalse(L10n.SplitEditor.selectFile.isEmpty)
        XCTAssertFalse(L10n.SplitEditor.splitRightHint.isEmpty)
        XCTAssertFalse(L10n.SplitEditor.closePaneHint.isEmpty)
    }

    func testProjectSearchAndUntitledStringsNotEmpty() {
        XCTAssertFalse(L10n.ProjectSearch.searchPlaceholder.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.allFiles.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.fileTypeFilter.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.editAllHelp.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.closeHint.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.filtersHint.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.noResults.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.includePlaceholder.isEmpty)
        XCTAssertFalse(L10n.ProjectSearch.excludePlaceholder.isEmpty)
        XCTAssertTrue(L10n.ProjectSearch.replaceConfirmation(occurrences: 3, files: 2).contains("3"))
        XCTAssertFalse(L10n.UntitledDraft.saveAsHint.isEmpty)
    }
}
