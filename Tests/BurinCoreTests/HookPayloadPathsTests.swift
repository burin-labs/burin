//
//  HookPayloadPathsTests.swift
//  BurinCoreTests
//
//  Locks in the order semantics of the shared candidate-path extractor
//  every hook surface relies on.
//

import XCTest
@testable import BurinCore

final class HookPayloadPathsTests: XCTestCase {
    func testCandidatesPreserveExplicitPathsArrayThenTopLevelThenNested() {
        let candidates = HookPayloadPaths.candidates(from: [
            "paths": ["one", "two"],
            "path": "top-path",
            "file": "top-file",
            "tool_input": ["path": "nested-path", "folder": "nested-folder"]
        ])
        XCTAssertEqual(
            candidates,
            ["one", "two", "top-path", "top-file", "nested-path", "nested-folder"]
        )
    }

    func testCandidatesSkipEmptyAndMissingValues() {
        let candidates = HookPayloadPaths.candidates(from: [
            "paths": ["", "kept"],
            "path": "",
            "file_path": "real",
            "tool_input": ["source_path": ""]
        ])
        XCTAssertEqual(candidates, ["kept", "real"])
    }

    func testStringContextOnlyReadsCanonicalKeys() {
        let candidates = HookPayloadPaths.candidates(from: [
            "path": "p",
            "extra": "ignored",
            "folder": "f"
        ])
        XCTAssertEqual(candidates, ["p", "f"])
    }

    func testCandidatesPickUpAlternateNestedKeys() {
        let candidates = HookPayloadPaths.candidates(from: [
            "tool_args": ["file": "args-file"],
            "arguments": ["folder": "args-folder"]
        ])
        XCTAssertEqual(candidates, ["args-file", "args-folder"])
    }
}
