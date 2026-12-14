//
//  SettingsRegistryInvariantTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore
import AcceptanceSupport

final class SettingsRegistryInvariantTests: XCTestCase {
    func testRegisteredSearchControlsHaveUniqueKeysAndBreadcrumbs() {
        let keys = SettingsRegistry.all.map(\.key)
        XCTAssertEqual(Set(keys).count, keys.count, "duplicate searchable control keys")

        for descriptor in SettingsRegistry.all {
            XCTAssertEqual(descriptor.rowID, descriptor.key)
            XCTAssertFalse(
                descriptor.section.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "\(descriptor.key) is missing a section breadcrumb"
            )
            XCTAssertFalse(descriptor.breadcrumb.isEmpty)
        }
    }

    func testDescriptorsUseKnownCategories() {
        let expectedCategories = Set([
            SettingCategory.agent,
            .models,
            .editor,
            .appearance,
            .accessibility,
            .tools,
            .permissions,
            .skillTrust,
            .userProfile,
            .keyboard,
            .environment,
            .notifications,
            .privacy,
            .telemetry,
            .advanced
        ])
        XCTAssertEqual(Set(SettingCategory.allCases), expectedCategories)

        for descriptor in SettingsRegistry.all {
            XCTAssertTrue(
                expectedCategories.contains(descriptor.category),
                "\(descriptor.key) uses an unknown settings category"
            )
        }
    }

    func testDescriptorsHaveNonEmptyTitles() {
        for descriptor in SettingsRegistry.all {
            XCTAssertFalse(
                descriptor.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "\(descriptor.key) is missing a title"
            )
        }
    }

    func testDefaultValuesMatchDeclaredValueTypes() {
        for descriptor in SettingsRegistry.all {
            XCTAssertEqual(
                descriptor.defaultValue.valueType,
                descriptor.valueType,
                "\(descriptor.key) declares \(descriptor.valueType) but defaults to \(descriptor.defaultValue.valueType)"
            )
        }
    }

    func testKeysAreNamespacedOrExplicitlyLegacy() {
        for descriptor in SettingsRegistry.all {
            let isNamespaced = descriptor.key.hasPrefix("burin_") || descriptor.key.hasPrefix("burin.")
            XCTAssertTrue(
                isNamespaced
                    || SettingsRegistry.legacyUnnamespacedKeys.contains(descriptor.key)
                    || SettingsRegistry.sharedConfigKeys.contains(descriptor.key),
                """
                \(descriptor.key) must use the burin namespace, or be listed in \
                legacyUnnamespacedKeys (an old UserDefaults key) or sharedConfigKeys \
                (a path into ~/.burin/config.json that the TUI reads too)
                """
            )
        }
    }

    func testDescriptorLookupUsesRegisteredKeys() {
        for descriptor in SettingsRegistry.all {
            XCTAssertEqual(SettingsRegistry.descriptor(forKey: descriptor.key), descriptor)
        }
    }

    func testRecoveryCopiesPreserveTheExistingStorageContract() {
        XCTAssertEqual(SettingsRegistry.recoveryCopies.key, "burin_autoSaveEnabled")
        XCTAssertEqual(SettingsRegistry.recoveryCopies.defaultValue, .bool(true))
        XCTAssertEqual(SettingsRegistry.recoveryCopies.category, .editor)
    }

    func testTelemetryDescriptorsUseTelemetryCategory() {
        let telemetryDescriptors = [
            SettingsRegistry.crashReporting,
            SettingsRegistry.otelEnabled,
            SettingsRegistry.otelEndpoint,
            SettingsRegistry.otelServiceName
        ]

        for descriptor in telemetryDescriptors {
            XCTAssertEqual(
                descriptor.category,
                .telemetry,
                "\(descriptor.key) should be grouped under telemetry settings"
            )
            XCTAssertNotEqual(descriptor.category, .advanced)
        }
    }

    func testBoolHelperHonorsDescriptorDefaultAndStoredOverrides() {
        let suiteName = "SettingsRegistryInvariantTests.\(UUID().uuidString)"
        guard let defaults = TestUserDefaults.suite(suiteName) else {
            return XCTFail("failed to create isolated UserDefaults suite")
        }
        defer {
            defaults.removePersistentDomain(forName: suiteName)
        }

        XCTAssertTrue(SettingsRegistry.bool(
            for: SettingsRegistry.enableWebTools,
            userDefaults: defaults
        ))

        defaults.set(false, forKey: SettingsRegistry.enableWebTools.key)
        XCTAssertFalse(SettingsRegistry.bool(
            for: SettingsRegistry.enableWebTools,
            userDefaults: defaults
        ))
    }
}
