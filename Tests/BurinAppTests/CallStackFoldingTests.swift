//
//  CallStackFoldingTests.swift
//  BurinAppTests
//

import XCTest
import LSPClient
@testable import BurinApp

@MainActor
final class CallStackFoldingTests: XCTestCase {
    private func frame(_ id: Int, path: String?) -> DAPStackFrame {
        DAPStackFrame(
            id: id,
            name: "frame\(id)",
            source: path.map { DAPSource(name: nil, path: $0) },
            line: 1,
            column: 1
        )
    }

    func testLibraryClassification() {
        XCTAssertTrue(
            DebugSidebarView.isLibraryFrame(frame(1, path: "/project/pipelines/lib/foo.harn"))
        )
        XCTAssertTrue(
            DebugSidebarView.isLibraryFrame(frame(2, path: nil)),
            "empty source → library (stdlib synthetic frame)"
        )
        XCTAssertFalse(
            DebugSidebarView.isLibraryFrame(frame(3, path: "/project/pipelines/mode/auto.harn"))
        )
    }

    func testFoldCollapsesConsecutiveLibraryFrames() {
        let frames = [
            frame(1, path: "/p/pipelines/mode/auto.harn"),
            frame(2, path: "/p/pipelines/lib/a.harn"),
            frame(3, path: "/p/pipelines/lib/b.harn"),
            frame(4, path: "/p/pipelines/mode/other.harn"),
            frame(5, path: nil)
        ]
        let groups = DebugSidebarView.groupFrames(frames, fold: true)
        XCTAssertEqual(groups.count, 4, "[user, library(2), user, library(1)]")
        if case .user(let f) = groups[0] {
            XCTAssertEqual(f.id, 1)
        } else {
            XCTFail("expected user frame first")
        }
        if case .library(let xs) = groups[1] {
            XCTAssertEqual(xs.count, 2)
        } else {
            XCTFail("expected library group")
        }
    }

    func testUnfoldedReturnsEveryFrame() {
        let frames = (1...5).map { frame($0, path: $0 % 2 == 0 ? "/p/pipelines/lib/x.harn" : "/p/pipelines/mode/y.harn") }
        let groups = DebugSidebarView.groupFrames(frames, fold: false)
        XCTAssertEqual(groups.count, frames.count)
        for g in groups {
            if case .library = g {
                XCTFail("fold=false should never emit library groups")
            }
        }
    }
}
