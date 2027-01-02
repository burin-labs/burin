import BurinCompanionKit
import BurinCore
import Foundation
import XCTest
@testable import BurinApp

/// The device only learns about a prototype through this watcher, so a file
/// the agent writes must reach `onChange` with its page, and a file over the
/// size cap must never be sent. Folder events come from `ManualFileSystemEvents`:
/// a loaded CI Mac's event service can hold a write's event for over a minute.
@MainActor
final class CompanionPrototypesTests: XCTestCase {
    func testAWrittenPrototypeIsReportedWithItsPageAndOversizedOnesAreNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("prototypes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let events = ManualFileSystemEvents()
        let prototypes = CompanionPrototypes()
        prototypes.makeWatcher = { _ in FileSystemWatcher(events: events) }
        var reports: [(PrototypeList, [PrototypeArtifact])] = []
        prototypes.onChange = { reports.append(($0, $1)) }
        prototypes.watch(projectRoot: root.path)

        let directory = root.appendingPathComponent(PrototypeRequest.directory)
        try String(repeating: "x", count: PrototypeArtifact.maxBytes + 1)
            .write(to: directory.appendingPathComponent("huge.html"), atomically: true, encoding: .utf8)
        try "<!doctype html><title>Checkout</title><p>hi</p>"
            .write(to: directory.appendingPathComponent("p1.html"), atomically: true, encoding: .utf8)
        // The initial scan, which runs after these writes, finds p1. No folder
        // event is reported, so no later scan can run on its own.
        try await waitUntil { reports.contains { $0.1.contains { $0.id == "p1" } } }
        let report = try XCTUnwrap(reports.last { $0.1.contains { $0.id == "p1" } }, "the watcher never reported the written prototype")
        XCTAssertEqual(report.0.prototypes.map(\.id), ["p1"])
        XCTAssertEqual(report.0.prototypes.first?.title, "Checkout")
        XCTAssertFalse(reports.contains { $0.1.contains { $0.id == "huge" } })

        // A second prototype checks the watcher wiring: with the initial scan
        // finished, it can only arrive through the folder event.
        let p2 = directory.appendingPathComponent("p2.html")
        try "<title>Later</title>".write(to: p2, atomically: true, encoding: .utf8)
        events.report([p2.path])
        try await waitUntil { reports.contains { $0.1.contains { $0.id == "p2" } } }
        XCTAssertEqual(reports.last?.0.prototypes.map(\.id).sorted(), ["p1", "p2"])

        let (list, pages) = await prototypes.snapshot()
        XCTAssertEqual(list.projectID, root.path)
        XCTAssertEqual(pages.map(\.id).sorted(), ["p1", "p2"])
        XCTAssertEqual(pages.first?.projectID, root.path, "a page is scoped to its project like the list")
    }

    /// Switching projects while the first project's scan is still running
    /// must still send the second project's prototypes.
    func testSwitchingProjectsMidScanSendsTheNewProjectsPrototypes() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prototypes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("a"), second = base.appendingPathComponent("b")
        for (root, id) in [(first, "pa"), (second, "pb")] {
            let directory = root.appendingPathComponent(PrototypeRequest.directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try "<title>\(id)</title>".write(to: directory.appendingPathComponent("\(id).html"), atomically: true, encoding: .utf8)
        }

        // No folder events at all, so only the scans can report either project.
        let prototypes = CompanionPrototypes()
        prototypes.makeWatcher = { _ in FileSystemWatcher(events: ManualFileSystemEvents()) }
        var reports: [PrototypeList] = []
        prototypes.onChange = { list, _ in reports.append(list) }
        prototypes.watch(projectRoot: first.path)
        prototypes.watch(projectRoot: second.path)

        try await waitUntil { reports.contains { $0.projectID == second.path && !$0.prototypes.isEmpty } }
        XCTAssertEqual(reports.last?.projectID, second.path)
        XCTAssertEqual(reports.last?.prototypes.map(\.id), ["pb"])
    }

    /// Following a project with no prototypes must still tell devices, or
    /// they keep showing the last project's.
    func testFollowingAnEmptyProjectReportsAnEmptyList() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prototypes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let empty = base.appendingPathComponent("empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        let prototypes = CompanionPrototypes()
        var reports: [PrototypeList] = []
        prototypes.onChange = { list, _ in reports.append(list) }
        prototypes.watch(projectRoot: empty.path)
        XCTAssertEqual(reports, [PrototypeList(projectID: empty.path, prototypes: [])])
    }

    /// A linked folder belongs to somebody else: nothing is made in it, and
    /// devices get none of its pages.
    func testALinkedFolderIsNeitherFilledNorSent() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("prototypes-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        for (linked, page) in [(".burin", "prototypes/page.html"), (PrototypeRequest.directory, "page.html")] {
            let root = base.appendingPathComponent(UUID().uuidString), other = base.appendingPathComponent(UUID().uuidString)
            let link = root.appendingPathComponent(linked), file = other.appendingPathComponent(page)
            for folder in [link, file].map({ $0.deletingLastPathComponent() }) + [other] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try "<title>Not ours</title>".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
            let before = try FileManager.default.subpathsOfDirectory(atPath: other.path).sorted()

            let prototypes = CompanionPrototypes()
            prototypes.makeWatcher = { _ in
                XCTFail("\(linked) is a link, so its files are not watched")
                return FileSystemWatcher(events: ManualFileSystemEvents())
            }
            prototypes.watch(projectRoot: root.path)

            let (list, pages) = await prototypes.snapshot()
            XCTAssertTrue(list.prototypes.isEmpty && pages.isEmpty, linked)
            XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: other.path).sorted(), before, linked)
        }
    }

    /// Waits, bounded, for the scan the watcher started to report.
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
