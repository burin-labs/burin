//
//  SettingsSearchIndexTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class SettingsSearchIndexTests: XCTestCase {
    func testLocalizedModelQueriesRetainUnicodeAndEnglishRegistryKeywords() {
        for (title, query) in [
            ("LLMモデル", "モデル"),
            ("模型与密钥", "模型"),
            ("모델 및 키", "모델"),
            ("Modèles et clés", "modeles")
        ] {
            let descriptor = SettingsRegistry.llmModel.enrichingSearchText(title: title)
            let index = SettingsSearchIndex(descriptors: [descriptor])
            XCTAssertEqual(index.search(query).first?.item.rowID, descriptor.key, query)
            XCTAssertEqual(index.search("model").first?.item.rowID, descriptor.key)
            XCTAssertTrue(index.search("unrelated").isEmpty)
        }
    }

    func testSearchIndexesDestinationsWithoutInventingASettingValue() {
        let item = SettingsSearchItem(rowID: "api-keys", category: .models, section: "API keys", title: "API keys")
        let index = SettingsSearchIndex(descriptors: [], additionalItems: [item])
        for query in ["api", "key", "api keys"] {
            XCTAssertEqual(index.search(query).first?.item, item)
        }
        XCTAssertTrue(index.search("unrelated").isEmpty)
    }

    func testGoldenQueriesReturnExpectedSettings() {
        let index = SettingsSearchIndex()

        let crashSettings = [SettingsRegistry.crashReporting.key, SettingsRegistry.recoveryCopies.key]
        XCTAssertEqual(index.search("crash").map(\.item.rowID), crashSettings)
        XCTAssertEqual(index.search("CRASH").map(\.item.rowID), crashSettings)
        XCTAssertEqual(index.search("crash").first?.item.category, .telemetry)
        XCTAssertEqual(index.search("font").map(\.item.rowID), [SettingsRegistry.font.key])
        XCTAssertEqual(index.search("definitely-not-a-setting"), [])
    }

    func testRepresentativeQueriesReturnExactRows() {
        let index = SettingsSearchIndex()

        XCTAssertEqual(index.search("dark").first?.item.rowID, SettingsRegistry.colorScheme.key)
        XCTAssertEqual(index.search("light").first?.item.rowID, SettingsRegistry.colorScheme.key)
        XCTAssertEqual(index.search("font").first?.item.rowID, SettingsRegistry.font.key)
        XCTAssertEqual(index.search("model").first?.item.rowID, SettingsRegistry.llmModel.key)
        XCTAssertEqual(index.search("agent follow").first?.item.rowID, SettingsRegistry.agentModeEnabled.key)
        XCTAssertEqual(
            index.search("mount permissions").first?.item.rowID,
            SettingsRegistry.defaultWorkspaceMountMode.key
        )
        XCTAssertEqual(index.search("crash reports").first?.item.rowID, SettingsRegistry.crashReporting.key)
        XCTAssertEqual(index.search("raw").first?.item.rowID, SettingsRegistry.sessionTranscriptFormat.key)
    }

    func testResultsAreRankedIndividualSettingsWithBreadcrumbs() {
        let index = SettingsSearchIndex()
        let hits = index.search("dark")

        XCTAssertFalse(hits.isEmpty)
        XCTAssertEqual(hits.first?.breadcrumb, "Appearance")
        XCTAssertEqual(hits.first?.title, "Appearance mode")
        // Color scheme (exact value label) ranks above terminal theme ("Always Dark").
        if hits.count > 1 {
            XCTAssertNotEqual(hits[1].item.rowID, SettingsRegistry.colorScheme.key)
        }
        XCTAssertGreaterThan(hits[0].score, hits.dropFirst().first?.score ?? 0)
    }

    func testLocalizedLabelsAndValueLabelsParticipateInMatching() {
        let base = SettingDescriptor(
            key: "burin_demoSetting",
            category: .appearance,
            section: "Demo",
            title: "Base title",
            help: "Base help",
            valueType: .string,
            defaultValue: .string("system")
        )
        let localized = base.enrichingSearchText(
            title: "Mode d'apparence",
            section: "Affichage",
            help: "Choisir Clair ou Sombre",
            synonyms: ["thème"],
            valueLabels: ["Clair", "Sombre"]
        )
        let index = SettingsSearchIndex(descriptors: [localized])

        XCTAssertEqual(index.search("sombre").first?.item.rowID, base.key)
        XCTAssertEqual(index.search("thème").first?.item.rowID, base.key)
        XCTAssertEqual(index.search("apparence").first?.item.rowID, base.key)
        XCTAssertEqual(index.search("affichage").first?.item.rowID, base.rowID)
        XCTAssertEqual(localized.section, "Affichage")
        XCTAssertEqual(localized.breadcrumb, "Appearance › Affichage")
    }

    func testSingleMatchReportsOneDescriptor() {
        let index = SettingsSearchIndex()

        XCTAssertEqual(index.search("captions").count, 1)
    }

    func testDiacriticInsensitiveMatching() {
        let descriptor = SettingDescriptor(
            key: "burin_cafeMode",
            category: .appearance,
            title: "Café mode",
            keywords: ["naïve"],
            valueType: .bool,
            defaultValue: .bool(false)
        )
        let index = SettingsSearchIndex(descriptors: [descriptor])

        // An un-accented query must match an accented title/keyword, and the
        // reverse, because the index folds diacritics before normalizing.
        XCTAssertEqual(index.search("cafe").map(\.item.rowID), [descriptor.key])
        XCTAssertEqual(index.search("café").map(\.item.rowID), [descriptor.key])
        XCTAssertEqual(index.search("naive").map(\.item.rowID), [descriptor.key])
    }

    func testEmptyQueryReturnsNoHits() {
        let index = SettingsSearchIndex()
        XCTAssertEqual(index.search("   "), [])
        XCTAssertEqual(index.search(""), [])
    }
}
