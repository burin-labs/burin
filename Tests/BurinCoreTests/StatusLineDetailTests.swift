//
//  StatusLineDetailTests.swift
//  BurinCoreTests
//
//  `tui.statusLine` is written by the TUI and the IDE: the spelling must match
//  the Rust twin and a write must keep the other surface's keys.
//

import Foundation
import XCTest
@testable import BurinCore

final class StatusLineDetailTests: XCTestCase {

    func testSpellingMatchesTheTerminalAppAndTheFloorKeepsLiveChips() {
        XCTAssertEqual(StatusLineDetail.allCases.map(\.rawValue), ["simplified", "standard"])
        XCTAssertEqual(StatusLineDetail.default, .standard)
        for item in StatusLineItem.allCases {
            XCTAssertTrue(StatusLineDetail.standard.shows(item))
            XCTAssertEqual(
                StatusLineDetail.simplified.shows(item),
                item.priority >= StatusLineItem.simplifiedPriorityFloor
            )
        }
    }

    func testTheLeafRoundTripsAndKeepsTheTerminalAppsKeys() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("status-line-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("config.json").path

        XCTAssertEqual(StatusLineDetailSettings.load(path: path), .standard, "absent file is the default")

        try #"{"tui":{"statusLine":"verbose","transcriptDensity":"full"},"lane":{"x":1}}"#
            .write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertEqual(StatusLineDetailSettings.load(path: path), .standard, "unknown spelling is the default")

        try StatusLineDetailSettings.persist(.simplified, path: path)
        XCTAssertEqual(StatusLineDetailSettings.load(path: path), .simplified)

        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tui = try XCTUnwrap(root["tui"] as? [String: Any])
        XCTAssertEqual(tui["transcriptDensity"] as? String, "full", "sibling leaf survives")
        XCTAssertEqual((root["lane"] as? [String: Any])?["x"] as? Int, 1, "sibling block survives")
    }
}
