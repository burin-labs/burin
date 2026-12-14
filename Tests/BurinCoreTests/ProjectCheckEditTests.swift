import Foundation
import XCTest
@testable import BurinCore

final class ProjectCheckEditTests: XCTestCase {
    func testEditingADecodedRowKeepsItsExecutionContextInTheMemoryRequest() throws {
        let payload = Data(#"{"intent":"test","state":"resolved","command":"make -f checks.mk test","cwd":"web","origin_text":"declared in CI, runs in web/","user_set":false,"gate":true}"#.utf8)
        let row = try JSONDecoder().decode(ProjectCheckRow.self, from: payload)
        var edit = ProjectCheckEdit(row: row)
        edit.command = "make -f checks.mk test-fast"
        XCTAssertEqual(edit.cwd, "web")
        XCTAssertTrue(edit.gate)
        XCTAssertEqual(edit.memoryRequest["command"], .string("make -f checks.mk test-fast"))
        XCTAssertEqual(edit.memoryRequest["cwd"], .string("web"))
        XCTAssertEqual(edit.memoryRequest["gate"], .bool(true))
    }

    func testANewRootCommandIsExplicitlyRepresentedWithoutReusingTheOldFolder() {
        let edit = ProjectCheckEdit(intent: .test, command: "make test")
        XCTAssertEqual(edit.memoryRequest["cwd"], .string(""))
        XCTAssertEqual(edit.memoryRequest["gate"], .bool(false))
    }
}
