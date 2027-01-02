import Foundation
import AppKit
import Darwin
import SwiftTerm
import class SwiftUI.NSHostingView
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

    func testAShellStartsOnceAndOnlyAtAUsableSize() {
        let session = TerminalSession(name: "Test", workingDirectory: "/tmp")
        let container = TerminalContainerView(frame: .zero)
        container.show(session.terminal) { session.startShell(isDarkTheme: true) }
        container.layoutSubtreeIfNeeded()
        XCTAssertFalse(session.terminal.hasStarted, "A terminal without a size must not start its shell")

        container.frame.size = NSSize(width: 640, height: 320)
        container.layoutSubtreeIfNeeded()
        let shell = session.terminal.process.shellPid
        XCTAssertGreaterThan(shell, 0)

        container.frame.size = .zero
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(session.terminal.frame.width, 640, "Without a width its text wraps at every letter")

        container.frame.size = NSSize(width: 800, height: 400)
        container.layoutSubtreeIfNeeded()
        XCTAssertEqual(session.terminal.process.shellPid, shell)

        // `end()` signals this number, and another program can have it by then.
        session.terminal.send(txt: "exit\n")
        let end = Date().addingTimeInterval(15)
        while session.isAlive, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        XCTAssertFalse(session.isAlive, "the shell never exited")
        XCTAssertEqual(session.terminal.process.shellPid, 0)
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

    func testTheKeyboardStaysInItsTerminalThroughSplitAndRelaunch() {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        let first = manager.sessions[0]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalPaneView(tabManager: manager))
        defer {
            manager.endAll()
            window.close()
        }
        func showAll(keyboardIn session: TerminalSession) {
            let end = Date().addingTimeInterval(15)
            while !manager.sessions.allSatisfy(\.terminal.hasStarted), Date() < end {
                window.contentView?.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            XCTAssertTrue(manager.sessions.allSatisfy(\.terminal.hasStarted), "a terminal was never shown")
            XCTAssertTrue(window.firstResponder === session.terminal, "the keyboard went to \(String(describing: window.firstResponder))")
        }
        showAll(keyboardIn: first)
        manager.split(.vertical)
        showAll(keyboardIn: first)
        manager.split(.horizontal)
        showAll(keyboardIn: first)
        XCTAssertEqual(manager.shownSessions.map(\.id), [first.id, manager.sessions.last?.id])
        XCTAssertEqual(manager.sessions.count, 2)

        // A relaunched terminal is another view, which takes over the keyboard if the old one had it.
        let second = manager.sessions[1]
        second.relaunch()
        showAll(keyboardIn: first)
        window.makeFirstResponder(second.terminal)
        second.relaunch()
        showAll(keyboardIn: second)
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

    func testAUsedTerminalKeepsItsFolderInAnotherProject() throws {
        let manager = TerminalTabManager(workingDirectory: "/tmp")
        let used = manager.sessions[0].terminal
        let window = FrontWindow(
            contentRect: CGRect(x: 0, y: 0, width: 640, height: 320), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = used
        XCTAssertTrue(window.makeFirstResponder(used))
        // The last command again, without typing a letter: arrow up, Return.
        for (key, code) in [("\u{F700}", UInt16(126)), ("\r", 36)] {
            NSApplication.shared.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code
            )))
        }

        manager.updateDefaultWorkingDirectory("/Users/test/new-project")

        XCTAssertEqual(manager.sessions[0].workingDirectory, "/tmp")
        XCTAssertTrue(manager.sessions[0].terminal === used)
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
