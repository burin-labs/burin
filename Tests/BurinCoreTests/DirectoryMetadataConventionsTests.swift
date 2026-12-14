//
//  DirectoryMetadataConventionsTests.swift
//  BurinCoreTests
//

import XCTest
@testable import BurinCore

final class DirectoryMetadataConventionsTests: XCTestCase {

    // MARK: - Convention field inheritance

    func testResolveConventions_inheritsFromParent() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.errorHandlingPattern = "Returns Result<T, Error>"
        store.entries["."] = root

        let resolved = store.resolve(directory: "src/handlers")
        XCTAssertEqual(resolved.errorHandlingPattern, "Returns Result<T, Error>")
    }

    func testResolveConventions_childOverridesParent() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.codePatterns = ["Use dependency injection"]
        root.errorHandlingPattern = "Returns Result<T, Error>"
        store.entries["."] = root

        var child = DirectoryMetadata()
        child.codePatterns = ["Route handlers return { data, error } objects"]
        store.entries["src/routes"] = child

        let resolved = store.resolve(directory: "src/routes")
        XCTAssertEqual(resolved.codePatterns, ["Route handlers return { data, error } objects"])
        XCTAssertEqual(resolved.errorHandlingPattern, "Returns Result<T, Error>", "Should inherit non-overridden fields")
    }

    func testAvailableHelpers_notCompacted() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.availableHelpers = ["func globalHelper()"]
        store.entries["."] = root

        var child = DirectoryMetadata()
        child.availableHelpers = ["func globalHelper()"]  // Same as parent
        store.entries["pkg"] = child

        store.compact()

        // availableHelpers should NOT be compacted even if matching parent
        XCTAssertNotNil(store.entries["pkg"]?.availableHelpers,
            "availableHelpers should survive compaction — it's directory-specific")
    }

    func testAntiPatterns_mergedFromChild() {
        var store = DirectoryMetadataStore()
        var root = DirectoryMetadata()
        root.antiPatterns = ["Do NOT use global state"]
        store.entries["."] = root

        var child = DirectoryMetadata()
        child.antiPatterns = ["Do NOT mock the database"]
        store.entries["tests"] = child

        let resolved = store.resolve(directory: "tests")
        XCTAssertEqual(resolved.antiPatterns, ["Do NOT mock the database"],
            "Child antiPatterns should override parent")
    }

    // MARK: - isEmpty

    func testIsEmpty_falseWithConventionFields() {
        var meta = DirectoryMetadata()
        XCTAssertTrue(meta.isEmpty)

        meta.errorHandlingPattern = "Throws on invalid input"
        XCTAssertFalse(meta.isEmpty)

        meta = DirectoryMetadata()
        meta.availableHelpers = ["func helper()"]
        XCTAssertFalse(meta.isEmpty)

        meta = DirectoryMetadata()
        meta.coChangeFiles = ["config.json"]
        XCTAssertFalse(meta.isEmpty)
    }

    // MARK: - Merge

    func testMerge_allNewFields() {
        var base = DirectoryMetadata()

        var overlay = DirectoryMetadata()
        overlay.errorHandlingPattern = "Throws"
        overlay.codePatterns = ["Pattern A"]
        overlay.antiPatterns = ["Anti A"]
        overlay.availableHelpers = ["func h()"]
        overlay.coChangeFiles = ["a.ts"]

        base.merge(from: overlay)

        XCTAssertEqual(base.errorHandlingPattern, "Throws")
        XCTAssertEqual(base.codePatterns, ["Pattern A"])
        XCTAssertEqual(base.antiPatterns, ["Anti A"])
        XCTAssertEqual(base.availableHelpers, ["func h()"])
        XCTAssertEqual(base.coChangeFiles, ["a.ts"])
    }

    // MARK: - Serialization roundtrip

    func testCodable_roundtripsNewFields() throws {
        var meta = DirectoryMetadata()
        meta.errorHandlingPattern = "Returns Result<T, E>"
        meta.codePatterns = ["P1", "P2"]
        meta.antiPatterns = ["Anti1"]
        meta.availableHelpers = ["func h(t)"]
        meta.coChangeFiles = ["schema.ts"]

        let data = try JSONEncoder().encode(meta)
        let decoded = try JSONDecoder().decode(DirectoryMetadata.self, from: data)

        XCTAssertEqual(decoded.errorHandlingPattern, "Returns Result<T, E>")
        XCTAssertEqual(decoded.codePatterns, ["P1", "P2"])
        XCTAssertEqual(decoded.antiPatterns, ["Anti1"])
        XCTAssertEqual(decoded.availableHelpers, ["func h(t)"])
        XCTAssertEqual(decoded.coChangeFiles, ["schema.ts"])
    }
}
