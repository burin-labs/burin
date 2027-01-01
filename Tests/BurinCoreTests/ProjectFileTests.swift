import Foundation
@testable import BurinCore
import XCTest

/// Writing a project's files through links, and keeping what a save must keep.
final class ProjectFileTests: XCTestCase {
    private var base = ""
    private var root = ""
    private var outside = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        base = fm.temporaryDirectory.appendingPathComponent("project-file-\(UUID().uuidString)").path
        root = base + "/project"
        outside = base + "/outside"
        try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        try fm.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try put("secret", outside + "/secret.txt")
        try put("old", root + "/real.txt")
    }

    override func tearDown() { try? fm.removeItem(atPath: base) }

    private func put(_ text: String, _ path: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    private func link(_ name: String, to target: String) throws {
        try fm.createSymbolicLink(atPath: root + "/" + name, withDestinationPath: target)
    }

    private func target(_ name: String) -> String? { try? fm.destinationOfSymbolicLink(atPath: root + "/" + name) }

    private func leftovers(in folder: String? = nil) throws -> [String] {
        try fm.contentsOfDirectory(atPath: folder ?? root).filter { $0.hasPrefix(".burin-") }
    }

    @discardableResult
    private func run(_ tool: String, _ arguments: String...) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "\(tool) \(arguments)")
        return String(bytes: data, encoding: .utf8) ?? ""
    }

    // MARK: - A person

    func testAPersonsSaveGoesThroughALink() throws {
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try link("first", to: "second")
        try link("second", to: "real.txt")
        try link("linked", to: "folder")
        try link("away", to: outside + "/secret.txt")
        try link("missing", to: "folder/new/made.txt")

        for name in ["first", "linked/inside.txt", "away", "missing"] {
            try ProjectFile.write("text of \(name)", to: root + "/" + name, by: .person())
        }

        XCTAssertEqual(read(root + "/real.txt"), "text of first")
        XCTAssertEqual(read(root + "/folder/inside.txt"), "text of linked/inside.txt")
        XCTAssertEqual(read(outside + "/secret.txt"), "text of away")
        XCTAssertEqual(read(root + "/folder/new/made.txt"), "text of missing")
        XCTAssertEqual(
            ["first", "second", "linked", "away", "missing"].map(target),
            ["second", "real.txt", "folder", outside + "/secret.txt", "folder/new/made.txt"]
        )
    }

    func testALinkThatLeadsToItselfIsAnError() throws {
        try link("loop", to: "loop")
        XCTAssertThrowsError(try ProjectFile.write("x", to: root + "/loop", by: .person()))
        XCTAssertEqual(target("loop"), "loop")
    }

    func testAReadOnlyFileIsOverwrittenOnlyWhenAgreedAndStaysReadOnly() throws {
        let path = root + "/real.txt"
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)

        XCTAssertThrowsError(try ProjectFile.write("new", to: path, by: .person())) {
            XCTAssertEqual($0 as? ProjectFile.Failure, .readOnly(path))
        }
        XCTAssertEqual(read(path), "old")

        try ProjectFile.write("new", to: path, by: .person(replacingReadOnly: true))
        XCTAssertEqual(read(path), "new")
        XCTAssertEqual(try fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o444)
    }

    func testASaveKeepsPermissionsAttributesAndAccessLists() throws {
        let path = root + "/real.txt"
        try fm.setAttributes([.posixPermissions: 0o751], ofItemAtPath: path)
        #if os(macOS)
        try run("/usr/bin/xattr", "-w", "com.apple.metadata:_kMDItemUserTags", "Red", path)
        try run("/bin/chmod", "+a", "everyone deny writeextattr", path)
        let before = try run("/bin/ls", "-le", path).split(separator: "\n").last
        #endif

        try ProjectFile.write("new", to: path, by: .person())

        XCTAssertEqual(read(path), "new")
        let attributes = try fm.attributesOfItem(atPath: path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o751)
        XCTAssertLessThan(abs(try XCTUnwrap(attributes[.modificationDate] as? Date).timeIntervalSinceNow), 60)
        #if os(macOS)
        XCTAssertEqual(try run("/usr/bin/xattr", "-p", "com.apple.metadata:_kMDItemUserTags", path), "Red\n")
        XCTAssertEqual(before?.contains("deny writeextattr"), true)
        XCTAssertEqual(try run("/bin/ls", "-le", path).split(separator: "\n").last, before)
        #endif
    }

    func testAFailedSaveLeavesTheOldTextAndNothingElse() throws {
        struct Stop: Error {}
        try fm.linkItem(atPath: root + "/real.txt", toPath: root + "/twin.txt")
        try put("single", root + "/single.txt")

        for (name, text) in [("single.txt", "single"), ("real.txt", "old")] {
            let path = root + "/" + name
            // In place, the copy is written first. Stop in the file itself.
            let stop: @Sendable (ProjectFile.Step) throws -> Void = { step in
                let isTouched = try String(contentsOfFile: path, encoding: .utf8) != text
                if step == .isHalfWritten, isTouched || name == "single.txt" { throw Stop() }
            }
            XCTAssertThrowsError(try ProjectFile.$onStep.withValue(stop, operation: {
                try ProjectFile.write("something longer", to: path, by: .person())
            })) { XCTAssertTrue($0 is Stop) }
            XCTAssertEqual(read(root + "/" + name), text)
        }
        XCTAssertEqual(try leftovers(), [])
    }

    func testAFileWithTwoNamesKeepsBothForAPerson() throws {
        try fm.linkItem(atPath: root + "/real.txt", toPath: root + "/twin.txt")
        // What a crash at this point would leave: the old text, complete.
        nonisolated(unsafe) var copies: [String] = []
        let folder = root
        try ProjectFile.$onStep.withValue({ step in
            guard step == .isHalfWritten else { return }
            let names = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasPrefix(".burin-") }
            copies += names.compactMap { try? String(contentsOfFile: folder + "/" + $0, encoding: .utf8) }
        }, operation: {
            try ProjectFile.write("new text", to: root + "/real.txt", by: .person())
        })
        XCTAssertTrue(copies.contains("old"))
        XCTAssertEqual(read(root + "/real.txt"), "new text")
        XCTAssertEqual(read(root + "/twin.txt"), "new text")
        XCTAssertEqual(try leftovers(), [])
    }

    // MARK: - The assistant

    private func write(_ name: String, _ text: String = "new") -> (String, Bool) {
        CoreToolExecutor(projectRoot: root).writeFile(["path": name, "content": text, "overwrite": true])
    }

    func testTheAssistantIsSentToTheRealFileInsteadOfFollowingALink() throws {
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try put("KEY=1", root + "/.env")
        try link("notes.txt", to: ".env")
        try link("linked", to: "folder")

        let (message, failed) = write("notes.txt")
        XCTAssertTrue(failed)
        XCTAssertTrue(message.contains("the real path is .env. Repeat the call with the path .env."), message)
        XCTAssertEqual(read(root + "/.env"), "KEY=1")
        XCTAssertEqual(target("notes.txt"), ".env")

        let (inFolder, folderFailed) = write("linked/a.txt")
        XCTAssertTrue(folderFailed)
        XCTAssertTrue(inFolder.contains("Repeat the call with the path folder/a.txt."), inFolder)
        XCTAssertFalse(fm.fileExists(atPath: root + "/folder/a.txt"))

        // The path it was told works, and is judged as what it is.
        XCTAssertFalse(write("folder/a.txt").1)
        XCTAssertEqual(read(root + "/folder/a.txt"), "new")
    }

    func testTheAssistantCannotReachOutsideThroughALink() throws {
        try link("away.txt", to: outside + "/secret.txt")
        try link("awayFolder", to: outside)
        try link("unmade.txt", to: outside + "/unmade.txt")
        // Where this leads depends on where the first link leads.
        try fm.createDirectory(atPath: outside + "/deep", withIntermediateDirectories: true)
        try link("deep", to: outside + "/deep")
        try fm.createSymbolicLink(atPath: outside + "/deep/up", withDestinationPath: "../secret.txt")

        let tools = CoreToolExecutor(projectRoot: root)
        for name in ["away.txt", "awayFolder/secret.txt", "awayFolder/new/x.txt", "unmade.txt", "deep/up"] {
            let (message, failed) = write(name)
            XCTAssertTrue(failed, name)
            XCTAssertTrue(message.contains("outside the project directory"), "\(name): \(message)")
        }
        XCTAssertTrue(tools.deleteFile(["path": "awayFolder/secret.txt"]).1)
        XCTAssertTrue(tools.moveFile(["path": "real.txt", "new_path": "awayFolder/real.txt"]).1)
        XCTAssertTrue(tools.createDirectory(["path": "awayFolder/made"]).1)
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: outside)), ["secret.txt", "deep"])
    }

    /// Every operation that changes files, as the assistant's session calls it.
    func testNoCallReachesOutsideThroughDotsOrALinkInTheMiddle() async throws {
        for folder in [root + "/folder/below", outside + "/deep"] {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try put("secret", outside + "/deep/secret.txt")
        try link("folder/away", to: outside)
        // Two levels down in the project, so that `..` from it means elsewhere.
        try link("short", to: "folder/below")
        // A neighbor whose name starts with the project's.
        try fm.createDirectory(atPath: root + "-other", withIntermediateDirectories: true)
        try put("secret", root + "-other/secret.txt")

        let paths = [
            "../outside/secret.txt", "folder/../../outside/secret.txt", "../project-other/secret.txt",
            root + "/../outside/secret.txt", "folder/away/deep/secret.txt", "folder/away/../outside/secret.txt",
            "folder/./away/secret.txt", "short/../../../outside/secret.txt"
        ]
        let hash = CoreToolExecutor.contentHashLabel(Data("secret".utf8))
        for withExecutor in [true, false] {
            let host = makeHost(withExecutor: withExecutor)
            for path in paths {
                let calls: [(String, [String: Any])] = [
                    ("write_text", ["path": path, "content": "new"]),
                    ("compare_swap_text", ["path": path, "content": "new", "expected_hash": hash]),
                    ("delete", ["path": path]),
                    ("move", ["path": path, "new_path": "taken.txt"]),
                    ("move", ["path": "real.txt", "new_path": path + ".moved"]),
                    ("create_directory", ["path": path + ".made"])
                ]
                for (operation, parameters) in calls {
                    let result = try await host.dispatchHostCall(
                        capability: "workspace", operation: operation, params: parameters
                    ) as? [String: Any]
                    let what = "\(operation) \(parameters), executor: \(withExecutor)"
                    XCTAssertEqual(result?["success"] as? Bool, false, what)
                    XCTAssertEqual((result?["message"] as? String)?.isEmpty, false, what)
                }
            }
        }

        XCTAssertEqual(
            [outside + "/secret.txt", outside + "/deep/secret.txt", root + "-other/secret.txt"].map(read),
            ["secret", "secret", "secret"]
        )
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: outside)), ["secret.txt", "deep"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "-other"), ["secret.txt"])
        XCTAssertEqual(read(root + "/real.txt"), "old")

        // `..` that stays inside is an ordinary path.
        XCTAssertFalse(write("folder/../real.txt").1)
        XCTAssertEqual(read(root + "/real.txt"), "new")
    }

    /// Someone puts a link in the path after it was checked.
    func testALinkSwappedInAfterTheCheckIsNotFollowed() throws {
        let (root, outside) = (root, outside)
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try put("inside", root + "/folder/secret.txt")
        for folder in [root + "/folder", outside] {
            try fm.createDirectory(atPath: folder + "/deep", withIntermediateDirectories: true)
            try put("deep secret", folder + "/deep/secret.txt")
        }

        let swapFolder: @Sendable (ProjectFile.Step) throws -> Void = { step in
            guard step == .willOpenFolder else { return }
            try FileManager.default.moveItem(atPath: root + "/folder", toPath: root + "/moved")
            try FileManager.default.createSymbolicLink(atPath: root + "/folder", withDestinationPath: outside)
        }
        for path in ["folder/secret.txt", "folder/deep/secret.txt"] {
            let result = ProjectFile.$onStep.withValue(swapFolder) { write(path) }
            XCTAssertTrue(result.1, path)
            try fm.removeItem(atPath: root + "/folder")
            try fm.moveItem(atPath: root + "/moved", toPath: root + "/folder")
        }
        XCTAssertEqual([read(outside + "/secret.txt"), read(outside + "/deep/secret.txt")], ["secret", "deep secret"])

        // And later still, when the new file is about to take its place.
        let swapLater: @Sendable (ProjectFile.Step) throws -> Void = { step in
            if step == .willReplace { try swapFolder(.willOpenFolder) }
        }
        let second = ProjectFile.$onStep.withValue(swapLater) { write("folder/secret.txt") }
        XCTAssertFalse(second.1, second.0)
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
        XCTAssertEqual(read(root + "/moved/secret.txt"), "new")

        let swapFile: @Sendable (ProjectFile.Step) throws -> Void = { step in
            guard step == .willReplace else { return }
            try FileManager.default.removeItem(atPath: root + "/real.txt")
            try FileManager.default.createSymbolicLink(atPath: root + "/real.txt", withDestinationPath: outside + "/secret.txt")
        }
        _ = ProjectFile.$onStep.withValue(swapFile) { write("real.txt") }
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
        XCTAssertEqual(read(root + "/real.txt"), "new")
    }

    /// Its other name can be anywhere, which no check of the path shows.
    func testTheAssistantNeverWritesIntoAFileThatHasAnotherName() throws {
        try fm.linkItem(atPath: outside + "/secret.txt", toPath: root + "/twin.txt")
        let (message, failed) = write("twin.txt")
        XCTAssertFalse(failed)
        XCTAssertTrue(message.contains("another name"), message)
        XCTAssertFalse(write("real.txt").0.contains("another name"))
        XCTAssertEqual(read(root + "/twin.txt"), "new")
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
    }

    func testTheAssistantIsToldThatAFileIsReadOnly() throws {
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: root + "/real.txt")
        let (message, failed) = write("real.txt")
        XCTAssertTrue(failed)
        XCTAssertTrue(message.contains("real.txt is read-only."), message)
        XCTAssertEqual(read(root + "/real.txt"), "old")
    }

    /// A project that is itself opened through a link is not a link inside it.
    func testAProjectOpenedThroughALinkCanBeWritten() throws {
        try fm.createSymbolicLink(atPath: base + "/alias", withDestinationPath: root)
        let tools = CoreToolExecutor(projectRoot: base + "/alias")
        for path in ["real.txt", base + "/alias/real.txt", root + "/real.txt"] {
            let (message, failed) = tools.writeFile(["path": path, "content": path, "overwrite": true])
            XCTAssertFalse(failed, message)
            XCTAssertEqual(read(root + "/real.txt"), path)
        }
    }
}

// MARK: - One reading of the path

extension ProjectFileTests {
    private func makeHost(withExecutor: Bool, trash: (@Sendable (URL) throws -> Void)? = nil) -> HarnHostServer {
        let environment = MinimalAgentEnvironment(projectRoot: root)
        if withExecutor {
            let executor = CoreToolExecutor(projectRoot: root)
            #if canImport(AppKit)
            let base = base
            executor.trashHandler = { url in
                try trash?(url)
                let bin = base + "/bin-" + UUID().uuidString
                try FileManager.default.moveItem(atPath: url.path, toPath: bin)
                return URL(fileURLWithPath: bin)
            }
            #endif
            environment.toolExecutor = executor
        }
        let delegate = MinimalAgentDelegate()
        let context = AgentContext(projectRoot: root, task: "test")
        context.hostCallbacks = HostCallbackRegistry()
        return HarnHostServer(
            context: context, environment: environment, delegate: delegate,
            pipelineBridge: HarnPipelineBridge(agentDelegate: delegate, startTime: Date())
        )
    }

    private func call(_ host: HarnHostServer, _ operation: String, _ parameters: [String: Any]) async throws -> (Bool, String) {
        let result = try await host.dispatchHostCall(
            capability: "workspace", operation: operation, params: parameters
        ) as? [String: Any]
        return (result?["success"] as? Bool ?? false, result?["message"] as? String ?? "")
    }

    /// `docs/link/../x` is `docs/x` to a reader and `hidden/x` to the system.
    func testDotsAfterALinkChangeNeitherFile() async throws {
        for folder in ["docs", "hidden/deep"] {
            try fm.createDirectory(atPath: root + "/" + folder, withIntermediateDirectories: true)
        }
        try put("same", root + "/docs/x")
        try put("same", root + "/hidden/x")
        try link("docs/link", to: "../hidden/deep")
        let hash = CoreToolExecutor.contentHashLabel(Data("same".utf8))
        let path = "docs/link/../x"

        for withExecutor in [true, false] {
            let host = makeHost(withExecutor: withExecutor)
            for (operation, parameters) in [
                ("write_text", ["path": path, "content": "new", "overwrite": true]),
                ("compare_swap_text", ["path": path, "content": "new", "expected_hash": hash]),
                ("delete", ["path": path]),
                ("move", ["path": path, "new_path": "taken"]),
                ("move", ["path": "real.txt", "new_path": "docs/link/../y"]),
                ("create_directory", ["path": "docs/link/../made"])
            ] as [(String, [String: Any])] {
                let (succeeded, message) = try await call(host, operation, parameters)
                XCTAssertFalse(succeeded, "\(operation), executor: \(withExecutor)")
                XCTAssertTrue(message.contains("Repeat the call with the path hidden/"), "\(operation): \(message)")
            }
        }
        XCTAssertEqual([read(root + "/docs/x"), read(root + "/hidden/x")], ["same", "same"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: root)), ["real.txt", "docs", "hidden"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: root + "/docs")), ["x", "link"])
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: root + "/hidden")), ["x", "deep"])
    }

    /// With and without a slash after it, and wherever it leads.
    func testDeletingOrMovingALinkLeavesWhatItLeadsTo() async throws {
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try put("inside", root + "/folder/kept.txt")
        for withExecutor in [true, false] {
            let host = makeHost(withExecutor: withExecutor)
            for destination in ["folder", outside, "missing"] {
                for path in ["linked", "linked/", "linked//"] {
                    let what = "\(path) to \(destination), executor: \(withExecutor)"
                    try link("linked", to: destination)
                    let moved = try await call(host, "move", ["path": path, "new_path": "renamed"])
                    XCTAssertTrue(moved.0, "\(what): \(moved.1)")
                    XCTAssertNil(target("linked"), what)
                    XCTAssertEqual(target("renamed"), destination, what)
                    for rest in ["linked", "renamed"] { try? fm.removeItem(atPath: root + "/" + rest) }

                    try link("linked", to: destination)
                    let deleted = try await call(host, "delete", ["path": path])
                    XCTAssertTrue(deleted.0, "\(what): \(deleted.1)")
                    XCTAssertNil(target("linked"), what)
                    XCTAssertEqual(read(root + "/folder/kept.txt"), "inside", what)
                    XCTAssertEqual(read(outside + "/secret.txt"), "secret", what)
                    try? fm.removeItem(atPath: root + "/linked")
                }
            }
        }
    }

    /// The folder becomes a link to another one right before the change.
    func testASwapBeforeADeleteOrMoveDoesNotReachTheOtherFolder() async throws {
        let (root, outside) = (root, outside)
        for withExecutor in [true, false] {
            for operation in ["delete", "move"] {
                for name in ["secret.txt", "deep"] {
                    let what = "\(operation) \(name), executor: \(withExecutor)"
                    for folder in [root + "/folder", outside] {
                        try? fm.removeItem(atPath: folder)
                        try fm.createDirectory(atPath: folder + "/deep", withIntermediateDirectories: true)
                        try put("secret", folder + "/secret.txt")
                        try put("secret", folder + "/deep/below.txt")
                    }
                    let host = makeHost(withExecutor: withExecutor)
                    let swap: @Sendable (ProjectFile.Step) throws -> Void = { step in
                        guard step == .willRemove else { return }
                        try FileManager.default.moveItem(atPath: root + "/folder", toPath: root + "/moved")
                        try FileManager.default.createSymbolicLink(atPath: root + "/folder", withDestinationPath: outside)
                    }
                    let result = try await ProjectFile.$onStep.withValue(swap) {
                        try await call(host, operation, ["path": "folder/" + name, "new_path": "taken"])
                    }
                    XCTAssertEqual(read(outside + "/secret.txt"), "secret", what)
                    XCTAssertEqual(read(outside + "/deep/below.txt"), "secret", what)
                    XCTAssertTrue(result.0, "\(what): \(result.1)")
                    XCTAssertFalse(fm.fileExists(atPath: root + "/moved/" + name), what)
                    for rest in ["moved", "folder", "taken"] { try? fm.removeItem(atPath: root + "/" + rest) }
                }
            }
        }
    }

    #if canImport(AppKit)
    /// The Trash is given a path. What it took by mistake is put back.
    func testTheTrashPutsBackWhatItTookFromAnotherFolder() async throws {
        let (root, outside) = (root, outside)
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try put("inside", root + "/folder/secret.txt")
        let host = makeHost(withExecutor: true) { _ in
            try FileManager.default.moveItem(atPath: root + "/folder", toPath: root + "/moved")
            try FileManager.default.createSymbolicLink(atPath: root + "/folder", withDestinationPath: outside)
        }
        let result = try await call(host, "delete", ["path": "folder/secret.txt"])
        XCTAssertFalse(result.0)
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
        XCTAssertEqual(read(root + "/moved/secret.txt"), "inside")
    }
    #endif

    #if canImport(AppKit)
    func testTheTrashTellsANewFileFromTheWrongOne() throws {
        let (root, outside, bin) = (root, outside, base + "/bin")
        // Another program makes the file again at once. The delete still worked.
        try ToolPath("real.txt", roots: [root]).moveToTrash { url in
            try FileManager.default.moveItem(atPath: url.path, toPath: bin)
            try Data("made again".utf8).write(to: url)
            return URL(fileURLWithPath: bin)
        }
        XCTAssertEqual([read(bin), read(root + "/real.txt")], ["old", "made again"])

        // The wrong one went, and cannot be put back: that has to be said,
        // also when nobody knows where it went.
        for (name, place) in [("folder", bin + "-gone"), ("second", nil)] {
            try fm.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
            try put("inside", root + "/" + name + "/secret.txt")
            let path = try ToolPath(name + "/secret.txt", roots: [root])
            let losing: (URL) throws -> URL? = { url in
                try FileManager.default.moveItem(atPath: root + "/" + name, toPath: root + "/moved-" + name)
                try FileManager.default.createSymbolicLink(atPath: root + "/" + name, withDestinationPath: outside)
                // Somebody's file outside the project, which the first round removed.
                try Data("outside".utf8).write(to: url)
                try FileManager.default.removeItem(at: url)
                return place.map { URL(fileURLWithPath: $0) }
            }
            XCTAssertThrowsError(try path.moveToTrash(with: losing)) {
                XCTAssertTrue($0.localizedDescription.contains("went to the Trash"), $0.localizedDescription)
            }
        }
    }
    #endif

    /// The system stops reading a name there.
    func testANulInAPathReachesNoOtherFile() throws {
        for path in ["real.txt\0.md", root + "/real.txt\0.md"] {
            XCTAssertThrowsError(try ToolPath(path, roots: [root]))
        }
        XCTAssertThrowsError(try ProjectFile.write("new", to: root + "/real.txt\0.md", by: .person()))
        XCTAssertEqual(read(root + "/real.txt"), "old")
    }

    func testTheProjectFolderSwappedBeforeItIsOpenedIsNotWritten() throws {
        let (root, outside) = (root, outside)
        let swap: @Sendable (ProjectFile.Step) throws -> Void = { step in
            guard step == .willOpenFolder else { return }
            try FileManager.default.moveItem(atPath: root, toPath: root + "-moved")
            try FileManager.default.createSymbolicLink(atPath: root, withDestinationPath: outside)
        }
        try ProjectFile.$onStep.withValue(swap) {
            XCTAssertThrowsError(try ToolPath("secret.txt", roots: [root]).write(Data("new".utf8)))
        }
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
    }

    func testAHalfDeletedFolderIsReportedAsSuch() throws {
        let locked = root + "/folder/b"
        try fm.createDirectory(atPath: locked, withIntermediateDirectories: true)
        try put("x", root + "/folder/a")
        try put("x", locked + "/x")
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: locked)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked) }
        XCTAssertThrowsError(try ToolPath("folder", roots: [root]).remove()) { error in
            // The names come in no fixed order, so "a" can still be there.
            let isPart = error.localizedDescription.contains("Only part")
            XCTAssertEqual(isPart, read(root + "/folder/a") == nil, error.localizedDescription)
        }
        XCTAssertEqual(read(locked + "/x"), "x")
    }

    func testAFolderThatLostItsNameIsNotReportedAsDeleted() throws {
        let root = root
        try fm.createDirectory(atPath: root + "/folder", withIntermediateDirectories: true)
        try put("x", root + "/folder/x")
        let takeTheName: @Sendable (ProjectFile.Step) throws -> Void = { step in
            guard step == .isSetAside else { return }
            try Data("new".utf8).write(to: URL(fileURLWithPath: root + "/folder"))
            throw CocoaError(.fileWriteNoPermission)
        }
        try ProjectFile.$onStep.withValue(takeTheName) {
            XCTAssertThrowsError(try ToolPath("folder", roots: [root]).remove()) { error in
                let other = try? FileManager.default.contentsOfDirectory(atPath: root).first { read(root + "/\($0)/x") == "x" }
                XCTAssertTrue(error.localizedDescription.hasPrefix("Nothing in folder was deleted"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(other ?? "no folder has the file"), error.localizedDescription)
            }
        }
        XCTAssertEqual(read(root + "/folder"), "new")
    }

    /// Links inside a deleted folder go with it, and what they lead to stays.
    func testDeletingAFolderForGoodDoesNotFollowLinksInIt() async throws {
        try fm.createDirectory(atPath: root + "/folder/a/b", withIntermediateDirectories: true)
        try put("x", root + "/folder/a/b/x")
        try link("folder/a/away", to: outside)
        let result = try await call(makeHost(withExecutor: false), "delete", ["path": "folder/"])
        XCTAssertTrue(result.0, result.1)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root), ["real.txt"])
        XCTAssertEqual(read(outside + "/secret.txt"), "secret")
    }

    func testAMoveNeverReplacesAndCanChangeOnlyTheCase() async throws {
        try put("other", root + "/other.txt")
        for withExecutor in [true, false] {
            let host = makeHost(withExecutor: withExecutor)
            let taken = try await call(host, "move", ["path": "real.txt", "new_path": "other.txt"])
            XCTAssertFalse(taken.0)
            XCTAssertEqual([read(root + "/real.txt"), read(root + "/other.txt")], ["old", "other"])
            let renamed = try await call(host, "move", ["path": "other.txt", "new_path": "Other.txt"])
            XCTAssertTrue(renamed.0, renamed.1)
            XCTAssertTrue(try fm.contentsOfDirectory(atPath: root).contains("Other.txt"))
            try fm.moveItem(atPath: root + "/Other.txt", toPath: root + "/other.txt")
        }
    }

    func testTheProjectFolderItselfCannotBeDeletedOrMoved() async throws {
        for withExecutor in [true, false] {
            let host = makeHost(withExecutor: withExecutor)
            for path in [".", "./", root, root + "/", "missing/.."] {
                let deleted = try await call(host, "delete", ["path": path])
                let moved = try await call(host, "move", ["path": path, "new_path": "taken"])
                XCTAssertFalse(deleted.0 || moved.0, path)
            }
        }
        XCTAssertEqual(read(root + "/real.txt"), "old")
    }

    /// A Mac volume usually takes a path in any case, and so does Burin.
    func testAPathInAnotherCaseStillBelongsToTheProject() throws {
        try fm.createDirectory(atPath: root + "/Folder", withIntermediateDirectories: true)
        try put("old", root + "/Folder/File.txt")
        let other = base + "/PROJECT/folder/file.txt"
        try XCTSkipUnless(fm.fileExists(atPath: other), "This volume tells the cases apart")
        let tools = CoreToolExecutor(projectRoot: root)
        XCTAssertNil(tools.validatePathInProject(other))
        XCTAssertNil(tools.validatePathInProject(base + "/PROJECT/folder/new.txt"))
        for path in [other, "folder/FILE.txt"] {
            let (message, failed) = tools.writeFile(["path": path, "content": path, "overwrite": true])
            XCTAssertFalse(failed, message)
            XCTAssertEqual(read(root + "/Folder/File.txt"), path)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root + "/Folder"), ["File.txt"])
    }
}
