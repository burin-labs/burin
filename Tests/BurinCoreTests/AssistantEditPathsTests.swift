import Foundation
@testable import BurinCore
import XCTest

private struct Layout: Decodable {
    let folders: [String], files: [String: String], links: [String: String]
}

private struct Case: Decodable {
    let name: String, path: String, result: String
    let open: String?, file: String?, target: String?
}

private struct Cases: Decodable {
    let project: String, layout: Layout, messages: [String: String], cases: [Case]
}

/// The cases this app shares with the terminal host.
final class AssistantEditPathsTests: XCTestCase {
    private let fm = FileManager.default

    /// Every file's text and every link's target below a folder.
    private func contents(of base: String) throws -> [String: String] {
        var found: [String: String] = [:]
        for name in try fm.subpathsOfDirectory(atPath: base) {
            let path = base + "/" + name
            found[name] = (try? fm.destinationOfSymbolicLink(atPath: path))
                ?? (try? String(contentsOfFile: path, encoding: .utf8)) ?? "a folder"
        }
        return found
    }

    func testEveryCase() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("test-fixtures/assistant-edit-paths.json")
        let shared = try JSONDecoder().decode(Cases.self, from: Data(contentsOf: file))
        XCTAssertFalse(shared.cases.isEmpty)
        for item in shared.cases {
            let base = fm.temporaryDirectory.appendingPathComponent("edit-paths-\(UUID().uuidString)").path
            defer { try? fm.removeItem(atPath: base) }
            func full(_ text: String) -> String { text.replacingOccurrences(of: "{base}", with: base) }
            for folder in shared.layout.folders {
                try fm.createDirectory(atPath: base + "/" + folder, withIntermediateDirectories: true)
            }
            for (path, text) in shared.layout.files {
                try Data(text.utf8).write(to: URL(fileURLWithPath: base + "/" + path))
            }
            for (path, target) in shared.layout.links {
                try fm.createSymbolicLink(atPath: base + "/" + path, withDestinationPath: full(target))
            }
            var expected = try contents(of: base)

            let tools = CoreToolExecutor(projectRoot: base + "/" + (item.open ?? shared.project))
            let path = full(item.path)
            let (message, failed) = tools.writeFile(["path": path, "content": "new", "overwrite": true])

            XCTAssertEqual(failed, item.result != "written", "\(item.name): \(message)")
            switch item.result {
            case "written": expected[try XCTUnwrap(item.file)] = "new"
            case "link":
                let text = try XCTUnwrap(shared.messages["link"])
                    .replacingOccurrences(of: "{path}", with: path)
                    .replacingOccurrences(of: "{target}", with: try XCTUnwrap(item.target))
                XCTAssertEqual(message, text, item.name)
            default:
                XCTAssertTrue(message.contains(try XCTUnwrap(shared.messages[item.result])), "\(item.name): \(message)")
            }
            XCTAssertEqual(try contents(of: base), expected, item.name)
        }
    }
}
