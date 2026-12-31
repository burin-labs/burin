//
//  SettingsSearchNavigationTests.swift
//  BurinAppTests
//

import XCTest
import BurinCore
@testable import BurinApp

final class SettingsSearchNavigationTests: XCTestCase {
    func testAPIKeySearchSelectsTheVisibleCredentialSection() {
        let index = SettingsSearchCorpus.makeIndex()
        for query in ["api", "key", "api keys"] {
            let selection = SettingsSearchNavigation.selection(for: query, index: index)
            let hit = selection.selectedHit
            XCTAssertEqual(hit?.rowID, SettingsDestination.apiKeys.rowID)
            XCTAssertEqual(hit?.title, SettingsL10n.APIKeys.apiKeys)
            XCTAssertEqual(hit?.item.category, .models)
            XCTAssertEqual(selection.highlightedRowID, SettingsDestination.apiKeys.rowID)
        }
    }

    func testRowsWithoutARegistrySettingAreFoundAndOpenTheirTab() {
        let index = SettingsSearchCorpus.makeIndex()
        let samples: [String: (row: SettingsRow, tab: SettingsView.SettingsTab)] = [
            "Reduce motion": (.reduceMotion, .appearance),
            "A turn finishes": (.notifyTurnComplete, .general),
            "Show cost in chat": (.showCostInChat, .advanced),
            "Live rule diagnostics": (.liveRuleDiagnostics, .editor),
            "Approval mode": (.approvalMode, .agent),
            "MCP servers": (.mcpServers, .tools)
        ]
        for (query, expected) in samples {
            let selection = SettingsSearchNavigation.selection(for: query, index: index)
            let hit = selection.selectedHit
            XCTAssertEqual(hit?.rowID, expected.row.rawValue, query)
            XCTAssertEqual(selection.highlightedRowID, expected.row.rawValue, query)
            XCTAssertEqual(hit.map { SettingsView.SettingsTab(rowID: $0.rowID, category: $0.item.category) }, expected.tab, query)
        }

        let registryRowIDs = Set(SettingsRegistry.all.map(\.rowID))
        for row in SettingsRow.allCases {
            XCTAssertFalse(registryRowIDs.contains(row.rawValue), "\(row) shares a scroll anchor with a setting")
            let hit = index.search(row.searchItem.title).first
            XCTAssertEqual(hit?.rowID, row.rawValue, "\(row) is not the top result for its own title")
            XCTAssertEqual(hit?.item.category, row.category, "\(row)")
        }
    }

    func testRecoveryCopiesAreFoundByTheirVisibleNameAndAutoSaveAlias() {
        let index = SettingsSearchCorpus.makeIndex()
        for query in ["auto save", "autosave", "recovery copies", "when leaving Burin"] {
            let hit = index.search(query).first
            XCTAssertEqual(hit?.rowID, SettingsRegistry.recoveryCopies.rowID)
            XCTAssertEqual(hit?.title, SettingsL10n.EditorSettings.recoveryCopies)
            XCTAssertEqual(hit?.item.category, .editor)
        }
    }

    func testSelectionAutoSelectsTopRankedHitAndDeepLinksRow() {
        let index = SettingsSearchCorpus.makeIndex()
        let selection = SettingsSearchNavigation.selection(for: "dark", index: index)

        XCTAssertEqual(selection.hits.first?.item.rowID, SettingsRegistry.colorScheme.key)
        XCTAssertEqual(selection.selectedHit?.rowID, SettingsRegistry.colorScheme.rowID)
        XCTAssertEqual(selection.highlightedRowID, SettingsRegistry.colorScheme.rowID)
        XCTAssertFalse(selection.showsEmptyState)
    }

    func testEmptyResultsProduceCoherentEmptyState() {
        let index = SettingsSearchCorpus.makeIndex()
        let selection = SettingsSearchNavigation.selection(
            for: "definitely-not-a-setting",
            index: index
        )

        XCTAssertTrue(selection.showsEmptyState)
        XCTAssertNil(selection.selectedHit)
        XCTAssertNil(selection.highlightedRowID)
    }

    func testKeyboardMoveCyclesHits() {
        let index = SettingsSearchCorpus.makeIndex()
        var selection = SettingsSearchNavigation.selection(for: "theme", index: index)
        XCTAssertGreaterThanOrEqual(selection.hits.count, 2)

        selection = SettingsSearchNavigation.moveSelection(selection, delta: 1)
        XCTAssertEqual(selection.selectedIndex, 1)
        XCTAssertEqual(selection.highlightedRowID, selection.hits[1].rowID)

        selection = SettingsSearchNavigation.moveSelection(selection, delta: -1)
        XCTAssertEqual(selection.selectedIndex, 0)
        XCTAssertEqual(selection.highlightedRowID, selection.hits[0].rowID)
    }

    func testAnnouncementIncludesTitleAndBreadcrumb() {
        let hit = SettingsSearchHit(item: SettingsSearchItem(descriptor: SettingsRegistry.colorScheme), score: 1)
        let announcement = SettingsSearchNavigation.announcement(for: hit)
        XCTAssertTrue(announcement.contains(SettingsRegistry.colorScheme.title))
        XCTAssertTrue(announcement.contains("Appearance"))
    }

    func testLocalizedCorpusKeepsRepresentativeQueries() {
        let index = SettingsSearchCorpus.makeIndex()
        XCTAssertEqual(index.search("dark").first?.item.rowID, SettingsRegistry.colorScheme.key)
        XCTAssertEqual(
            index.search("mount permissions").first?.item.rowID,
            SettingsRegistry.defaultWorkspaceMountMode.key
        )
        XCTAssertEqual(
            index.search("file access").first?.item.rowID,
            SettingsRegistry.defaultWorkspaceMountMode.key
        )
        let fileAccess = index.search("file access").first
        XCTAssertEqual(fileAccess?.title, SettingsL10n.Agent.defaultMountMode)
        XCTAssertEqual(fileAccess?.breadcrumb, SettingCategory.agent.displayName)
        XCTAssertEqual(fileAccess?.help, SettingsL10n.Agent.defaultMountModeHelp)
        XCTAssertEqual(
            index.search("agent follow").first?.item.rowID,
            SettingsRegistry.agentModeEnabled.key
        )
        XCTAssertEqual(
            index.search("file tree captions").first?.item.rowID,
            SettingsRegistry.fileTreeCaptions.key
        )
        XCTAssertEqual(
            index.search("file blurbs").first?.item.rowID,
            SettingsRegistry.fileTreeCaptions.key
        )
    }
}
