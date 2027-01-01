import AppKit
import SwiftTerm
import XCTest
@testable import BurinApp

/// What runs in a terminal ends with its tab or its window, not when the
/// terminal is out of view. Told by the shell's process number.
@MainActor
final class TerminalLifetimeTests: XCTestCase {
    func testATerminalKeepsRunningUntilItsTabCloses() throws {
        let window = try MountedEditorWindow()
        defer { window.close() }
        XCTAssertTrue(window.wait { window.fileSystem.rootPath != nil })
        window.settle(1)
        window.bringToFront()
        let tabs = window.services.terminalTabManager
        post(.newTerminalTab)
        window.settle(1)

        // Every run adds its shell's number.
        let record = window.directory.appendingPathComponent("shells")
        tabs.launch(.init(
            title: "Run", command: "echo $$ >> shells; echo kept-$((40 + 2))",
            workingDirectory: try XCTUnwrap(window.fileSystem.workspace).primary.path
        ))
        let run = try XCTUnwrap(tabs.sessions.last)
        XCTAssertTrue(window.wait { !shells(in: record).isEmpty }, "the command never ran")
        window.settle(1)
        let shell = try XCTUnwrap(shells(in: record).first)
        let other = try XCTUnwrap(tabs.sessions.first)

        func check(_ step: String) {
            window.settle(1.5)
            XCTAssertEqual(shells(in: record), [shell], "\(step): the command ran again")
            XCTAssertEqual(kill(shell, 0), 0, "\(step): the shell ended")
            let shown = terminals(in: window.hosting).filter { text(of: $0).contains("kept-42") }
            XCTAssertEqual(shown.count, 1, "\(step): the output is gone")
        }
        check("start")

        post(.toggleTerminal)
        window.settle(1)
        XCTAssertTrue(terminals(in: window.hosting).isEmpty, "the panel was not hidden")
        post(.toggleTerminal)
        check("hide and show")
        let terminal = try XCTUnwrap(terminals(in: window.hosting).first)
        XCTAssertTrue(terminal.window?.firstResponder === terminal, "showing the panel must give its terminal the keyboard")

        post(.showHarnLogs)
        window.settle(1)
        XCTAssertTrue(terminals(in: window.hosting).isEmpty, "the panel did not change to Output")
        post(.newTerminalTab)
        check("Output and back")

        tabs.setActiveSession(id: other.id)
        window.settle(1)
        tabs.setActiveSession(id: run.id)
        check("another terminal and back")

        tabs.splitSessionId = other.id
        for mode in [SplitMode.horizontal, .vertical] {
            tabs.splitMode = mode
            check("split \(mode)")
            XCTAssertEqual(terminals(in: window.hosting).count, 2)
        }
        tabs.setActiveSession(id: other.id)
        check("the other half chosen")
        tabs.setActiveSession(id: run.id)
        tabs.splitMode = .single
        tabs.splitSessionId = nil
        check("no split")

        tabs.updateDefaultWorkingDirectory(NSTemporaryDirectory())
        check("another project")

        tabs.removeSession(id: run.id)
        XCTAssertTrue(window.wait(10) { kill(shell, 0) != 0 }, "the closed tab's shell still runs")
    }

    /// macOS can keep a closed window and its views. A server in there would go
    /// on unseen and hold its port.
    func testClosingTheWindowEndsItsTerminals() throws {
        let window = try MountedEditorWindow()
        defer { window.close() }
        XCTAssertTrue(window.wait { window.fileSystem.rootPath != nil })
        window.settle(1)
        window.bringToFront()
        post(.newTerminalTab)
        window.settle(1)
        let record = window.directory.appendingPathComponent("shells")
        let tabs = window.services.terminalTabManager
        // The second one is out of view when the window closes.
        for count in 1...2 {
            tabs.launch(.init(
                title: "Run", command: "echo $$ >> shells; sleep 600 & echo $! >> shells; sleep 600",
                workingDirectory: window.directory.path
            ))
            XCTAssertTrue(window.wait { shells(in: record).count == 2 * count }, "the command never ran")
        }
        let processes = shells(in: record)
        defer { processes.forEach { kill($0, SIGKILL) } }
        XCTAssertTrue(processes.allSatisfy { kill($0, 0) == 0 })

        window.closeKeepingViews()
        XCTAssertTrue(window.wait(10) { processes.allSatisfy { kill($0, 0) != 0 } }, "a closed window's shell or job still runs")
    }

    private func post(_ name: Notification.Name) { NotificationCenter.default.post(name: name, object: nil) }

    private func shells(in record: URL) -> [pid_t] {
        ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { pid_t($0) }
    }

    private func terminals(in view: NSView) -> [TerminalView] {
        (view as? TerminalView).map { [$0] } ?? view.subviews.flatMap(terminals)
    }

    private func text(of terminal: TerminalView) -> String {
        String(decoding: terminal.getBufferAsData(), as: UTF8.self)
    }
}
