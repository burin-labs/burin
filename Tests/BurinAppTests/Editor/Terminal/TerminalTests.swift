import Foundation
import AppKit
import Darwin
import SwiftTerm
import XCTest
@testable import BurinApp

@MainActor
final class TerminalTests: XCTestCase {

    // MARK: - PTY startup

    func testTerminalProcessEnvironmentUsesBurinProjection() {
        let environment = TerminalProcessEnvironment.build(
            inherited: [
                "LANG": "en_GB.UTF-8",
                "PATH": "/usr/bin:/bin",
                "TERM_PROGRAM": "Apple_Terminal",
                "TERM_PROGRAM_VERSION": "999"
            ],
            overrides: ["BURIN_TEST": "present"],
            isDarkTheme: true
        )

        XCTAssertEqual(environment["TERM"], "xterm-256color")
        XCTAssertEqual(environment["LANG"], "en_GB.UTF-8")
        XCTAssertEqual(environment["COLORFGBG"], "15;0")
        XCTAssertEqual(environment["BURIN_TEST"], "present")
        XCTAssertNil(environment["TERM_PROGRAM"])
        XCTAssertNil(environment["TERM_PROGRAM_VERSION"])
        XCTAssertEqual(
            TerminalProcessEnvironment.entries(environment),
            [
                "BURIN_TEST=present",
                "COLORFGBG=15;0",
                "LANG=en_GB.UTF-8",
                "PATH=/usr/bin:/bin",
                "TERM=xterm-256color"
            ]
        )
    }

    func testZoomKeepsTheTerminalsTextAndPlace() throws {
        let terminal = TerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 300))
        terminal.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        terminal.feed(text: (1...400).map { "line \($0)\r\n" }.joined())
        let rows = terminal.terminalDimensions.rows

        PTYTerminalViewRepresentable.change(terminal, to: .monospacedSystemFont(ofSize: 20.5, weight: .regular))
        XCTAssertLessThan(terminal.terminalDimensions.rows, rows)
        XCTAssertEqual(terminal.scrollPosition, 1, accuracy: 0.01, "The prompt scrolled out of view.")

        terminal.scroll(toPosition: 0.5)
        PTYTerminalViewRepresentable.change(terminal, to: .monospacedSystemFont(ofSize: 10.5, weight: .regular))
        XCTAssertEqual(terminal.scrollPosition, 0.5, accuracy: 0.05, "The reader lost their place.")
        let text = String(decoding: terminal.getBufferAsData(), as: UTF8.self)
        XCTAssertTrue(text.contains("line 1\n") && text.contains("line 400\n"), "Text was lost.")
    }

    func testCleanZshPTYStartsWithSelfErasingPartialLineMarker() throws {
        let temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-zsh-startup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: false
        )
        defer { try? FileManager.default.removeItem(at: temporaryDirectory) }

        let environment = TerminalProcessEnvironment.build(
            inherited: ProcessInfo.processInfo.environment,
            overrides: ["ZDOTDIR": temporaryDirectory.path],
            isDarkTheme: true
        )
        let startupBytes = try captureZshStartup(environment: environment)
        let styledPartialLineMarker = Data([0x1b, 0x5b, 0x31, 0x6d, 0x1b, 0x5b, 0x37, 0x6d, 0x25])

        XCTAssertTrue(
            startupBytes.starts(with: styledPartialLineMarker),
            "A clean zsh PTY should prove that zsh, not SwiftTerm, emits the initial `%` marker"
        )
        XCTAssertTrue(
            startupBytes.contains(Data("% ".utf8)),
            "The capture must reach zsh's interactive prompt, not merely start the child process"
        )
    }

    func testTerminalProcessLaunchWaitsForUsableLayoutAndFiresOnce() {
        let container = TerminalContainerView(frame: .zero)
        let terminal = NSView(frame: .zero)
        terminal.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.topAnchor.constraint(equalTo: container.topAnchor),
            terminal.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            terminal.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        var launchCount = 0
        container.startProcessWhenLaidOut(in: terminal) {
            XCTAssertGreaterThan(terminal.bounds.width, 0)
            XCTAssertGreaterThan(terminal.bounds.height, 0)
            launchCount += 1
        }

        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(launchCount, 0, "A zero-frame SwiftTerm view must not launch its PTY")

        container.frame.size = NSSize(width: 640, height: 320)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(launchCount, 1)

        container.frame.size = NSSize(width: 800, height: 400)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(launchCount, 1, "Later resizes must not relaunch the shell")
    }

    // MARK: - TerminalSession (PTY-based)

    func testSessionShellDefault() {
        let session = TerminalSession(name: "Test", workingDirectory: "/tmp")
        // Should default to $SHELL or /bin/zsh
        XCTAssertFalse(session.shellPath.isEmpty)
        XCTAssertTrue(session.shellPath.hasSuffix("sh") || session.shellPath.hasSuffix("bash") || session.shellPath.hasSuffix("zsh"))
    }

    func testSessionRelaunchResetsAliveStateAndNonce() {
        let session = TerminalSession(name: "Test", workingDirectory: "/tmp")
        let originalNonce = session.launchNonce
        session.isAlive = false

        session.relaunch()

        XCTAssertTrue(session.isAlive)
        XCTAssertNotEqual(session.launchNonce, originalNonce)
    }

    // MARK: - TerminalTabManager

    func testTabManagerInitialState() {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        XCTAssertEqual(manager.sessions.count, 1)
        XCTAssertNotNil(manager.activeSessionId)
    }

    func testAddSession() {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        manager.addSession()
        XCTAssertEqual(manager.sessions.count, 2)
        // New session becomes active
        XCTAssertEqual(manager.activeSessionId, manager.sessions.last?.id)
    }

    func testRemoveSession() {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        manager.addSession()
        let secondId = manager.sessions[1].id
        manager.removeSession(id: secondId)
        XCTAssertEqual(manager.sessions.count, 1)
    }

    func testRemoveLastSessionCreatesNew() {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        let firstId = manager.sessions[0].id
        manager.removeSession(id: firstId)
        // Should still have one session (auto-created)
        XCTAssertEqual(manager.sessions.count, 1)
        XCTAssertNotEqual(manager.sessions[0].id, firstId)
    }

    func testSetActiveSession() {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        manager.addSession()
        let firstId = manager.sessions[0].id
        manager.setActiveSession(id: firstId)
        XCTAssertEqual(manager.activeSessionId, firstId)
    }

    func testSessionInheritsWorkingDirectory() {
        let manager = TerminalTabManager(workingDirectory: "/Users/test/project")
        XCTAssertEqual(manager.sessions[0].workingDirectory, "/Users/test/project")
        manager.addSession()
        XCTAssertEqual(manager.sessions[1].workingDirectory, "/Users/test/project")
    }

    // MARK: - Update default working directory

    func testUpdateDefaultWorkingDirectory() {
        let manager = TerminalTabManager(workingDirectory: NSHomeDirectory())
        XCTAssertEqual(manager.sessions[0].workingDirectory, NSHomeDirectory())

        // Existing sessions still using the previous default should be retargeted.
        manager.updateDefaultWorkingDirectory("/Users/test/new-project")
        XCTAssertEqual(manager.sessions[0].workingDirectory, "/Users/test/new-project")

        // New sessions should also use the new directory.
        manager.addSession()
        XCTAssertEqual(manager.sessions.last?.workingDirectory, "/Users/test/new-project")
    }

    func testUpdateDefaultWorkingDirectoryPreservesCustomSessionDirectories() {
        let manager = TerminalTabManager(workingDirectory: NSHomeDirectory())
        manager.sessions[0].workingDirectory = "/tmp/custom"

        manager.updateDefaultWorkingDirectory("/Users/test/new-project")

        XCTAssertEqual(manager.sessions[0].workingDirectory, "/tmp/custom")
        manager.addSession()
        XCTAssertEqual(manager.sessions.last?.workingDirectory, "/Users/test/new-project")
    }

    func testDefaultWorkingDirectoryFallback() {
        // When initialized without a project root, should use home directory
        let manager = TerminalTabManager()
        XCTAssertEqual(manager.sessions[0].workingDirectory, NSHomeDirectory())
    }
}

private enum PTYCaptureError: Error {
    case forkFailed(Int32)
    case noStartupOutput
}

private func captureZshStartup(environment: [String: String]) throws -> Data {
    let arguments = makeCStringVector(["-zsh", "-l"])
    let environmentEntries = makeCStringVector(TerminalProcessEnvironment.entries(environment))
    defer {
        freeCStringVector(arguments)
        freeCStringVector(environmentEntries)
    }

    var ptyController: Int32 = -1
    var windowSize = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
    let child = forkpty(&ptyController, nil, nil, &windowSize)
    guard child >= 0 else { throw PTYCaptureError.forkFailed(errno) }

    if child == 0 {
        execve("/bin/zsh", arguments, environmentEntries)
        _exit(127)
    }

    defer {
        close(ptyController)
        kill(child, SIGTERM)
        var status: Int32 = 0
        waitpid(child, &status, 0)
    }

    let currentFlags = fcntl(ptyController, F_GETFL)
    _ = fcntl(ptyController, F_SETFL, currentFlags | O_NONBLOCK)

    var startup = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    let deadline = Date().addingTimeInterval(3)
    var lastReadAt: Date?
    while Date() < deadline {
        let count = buffer.withUnsafeMutableBytes { bytes in
            Darwin.read(ptyController, bytes.baseAddress, bytes.count)
        }
        if count > 0 {
            startup.append(contentsOf: buffer.prefix(Int(count)))
            lastReadAt = Date()
            continue
        }

        if let lastReadAt, Date().timeIntervalSince(lastReadAt) >= 0.2 {
            break
        }
        usleep(10_000)
    }

    guard !startup.isEmpty else { throw PTYCaptureError.noStartupOutput }
    return startup
}

private func makeCStringVector(_ strings: [String]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
    let vector = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
    for (index, string) in strings.enumerated() {
        vector[index] = strdup(string)
    }
    vector[strings.count] = nil
    return vector
}

private func freeCStringVector(_ vector: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
    var index = 0
    while let entry = vector[index] {
        free(entry)
        index += 1
    }
    vector.deallocate()
}
