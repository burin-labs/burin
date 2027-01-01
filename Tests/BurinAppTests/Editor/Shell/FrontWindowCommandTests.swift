import AcceptanceSupport
import BurinCore
import XCTest
@testable import BurinApp

/// With two projects open, a menu command works in the window in front only.
@MainActor
final class FrontWindowCommandTests: XCTestCase {
    private var windows: [MountedEditorWindow] = []
    private var remotes: URL!

    override func setUp() async throws {
        remotes = FileManager.default.temporaryDirectory
            .appendingPathComponent("Remotes-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: remotes, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for window in windows.reversed() { window.close() }
        windows = []
        try? FileManager.default.removeItem(at: remotes)
    }

    /// Real repositories, each with a remote in a folder of its own.
    func testPushSendsOnlyTheProjectInFront() throws {
        let one = try openRepository("one")
        let two = try openRepository("two")
        XCTAssertEqual(try pushed(), ["first", "first"])

        two.bringToFront()
        try push { try self.pushed()[1] == "second" }
        XCTAssertEqual(try pushed(), ["first", "second"], "Push also sent the project behind")

        try commit("third", in: two.directory)
        one.bringToFront()
        try push { try self.pushed()[0] == "second" }
        XCTAssertEqual(try pushed(), ["second", "second"], "Push also sent the project behind")

        // The window closed last had the keyboard last.
        try commit("third", in: one.directory)
        two.bringToFront()
        two.closeKeepingViews()
        try push { try self.pushed()[0] == "third" }
        XCTAssertEqual(try pushed(), ["third", "second"], "Push also sent the project of a closed window")
    }

    /// Explain and Edit with Assistant ask the editors for their selection.
    func testOnlyTheEditorInFrontAnswersForItsSelection() throws {
        for name in ["one", "two"] {
            let window = try MountedEditorWindow(files: ["\(name).txt": "text of \(name)"])
            windows.append(window)
            window.settle(1)
            window.open("\(name).txt")
            try XCTUnwrap(window.textView).selectAll(nil)
        }
        for answer in [Notification.Name.editorSelectionResult, .editorSelectionForInlineEdit] {
            let request: Notification.Name = answer == .editorSelectionResult ? .getEditorSelection : .getEditorSelectionForInlineEdit
            for (window, name) in zip(windows, ["one", "two"]) {
                window.bringToFront()
                // The window would send an answer to the assistant.
                let observed = Answers(to: answer)
                NotificationCenter.default.post(name: request, object: nil)
                window.settle(0.2)
                XCTAssertEqual(observed.texts, ["text of \(name)"])
            }
        }
    }

    // MARK: -

    private final class Answers: NSObject {
        private(set) var texts: [String] = []

        init(to name: Notification.Name) {
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(take), name: name, object: nil)
        }

        @objc private func take(_ notification: Notification) {
            texts.append(notification.userInfo?["selection"] as? String ?? "")
        }
    }

    private func openRepository(_ name: String) throws -> MountedEditorWindow {
        let remote = remotes.appendingPathComponent("\(name).git").path
        try git(["init", "-q", "--bare", "-b", "main", remote], in: remotes)
        let window = try MountedEditorWindow { directory in
            try self.git(["init", "-q", "-b", "main"], in: directory)
            try self.git(["remote", "add", "origin", remote], in: directory)
            try self.commit("first", in: directory)
            try self.git(["push", "-q", "-u", "origin", "main"], in: directory)
            try self.commit("second", in: directory)
            // Burin does not push from a folder that is not trusted.
            WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: directory.path)
        }
        windows.append(window)
        XCTAssertTrue(window.wait(600) {
            window.services.conversation.projectRoot == window.directory.path && window.services.conversation.openingWorkspace == nil
        }, "the project never finished opening")
        return window
    }

    /// Chooses Push, waits for the project in front, and then long enough to
    /// see another one being sent.
    private func push(until isPushed: () throws -> Bool) throws {
        MenuCommand.perform(.gitPush, keyWindow: nil)
        let window = try XCTUnwrap(windows.first)
        XCTAssertTrue(window.wait(60) { (try? isPushed()) == true }, "the project in front was not pushed")
        window.settle(2)
    }

    /// The last commit each remote has.
    private func pushed() throws -> [String] {
        try ["one", "two"].map {
            try git(["log", "-1", "--format=%s", "main"], in: remotes.appendingPathComponent("\($0).git"))
        }
    }

    private func commit(_ message: String, in directory: URL) throws {
        try message.write(to: directory.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try git(["add", "notes.txt"], in: directory)
        try git([
            "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false",
            "commit", "-q", "-m", message
        ], in: directory)
    }

    @discardableResult
    private func git(_ arguments: [String], in directory: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let text = String(bytes: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
