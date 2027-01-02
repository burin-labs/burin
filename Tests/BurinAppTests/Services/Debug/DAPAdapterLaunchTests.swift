//
//  DAPAdapterLaunchTests.swift
//  BurinAppTests
//
//  Covers language selection and adapter failures through DebugManager,
//  including a deterministic subprocess that rejects launch/configuration.
//

import AcceptanceSupport
import SwiftUI
import XCTest
import LSPClient
@testable import BurinApp
@testable import BurinCore

@MainActor
final class DAPAdapterLaunchTests: XCTestCase {
    private var folder = ""

    override func setUp() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("debug-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folder = url.path
        WorkspaceTrustStore.shared.setTrustLevel(.trusted, forProjectRoot: folder)
    }

    override func tearDown() async throws {
        WorkspaceTrustStore.shared.forget(projectRoot: folder)
        try? FileManager.default.removeItem(atPath: folder)
    }

    private let eventAdapter = #"""
    import json, signal, sys
    if sys.argv[1] == 'hung':
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        signal.alarm(30)
    seq = 0
    def send(message):
        global seq
        seq += 1
        payload = json.dumps(dict(message, seq=seq)).encode()
        sys.stdout.buffer.write(('Content-Length: %d\r\n\r\n' % len(payload)).encode() + payload)
        sys.stdout.buffer.flush()
    while True:
        headers = {}
        while True:
            line = sys.stdin.buffer.readline()
            if not line: sys.exit(0)
            if line == b'\r\n': break
            key, value = line.decode().split(':', 1)
            headers[key.lower()] = value.strip()
        request = json.loads(sys.stdin.buffer.read(int(headers['content-length'])))
        command = request['command']
        body = {}
        if command == 'setBreakpoints':
            body['breakpoints'] = [{'id': 41, 'verified': False, 'line': 3}]
        if command == 'harnPing':
            with open('pings', 'a') as file: file.write('ping\n')
            if sys.argv[1] == 'hung': continue
        send({'type': 'response', 'request_seq': request['seq'], 'command': command,
              'success': command != 'harnPing', 'body': body})
        if command == 'initialize': send({'type': 'event', 'event': 'initialized'})
        if command == 'configurationDone':
            send({'type': 'event', 'event': 'breakpoint', 'body': {
                'reason': 'changed', 'breakpoint': {'id': 41, 'verified': True, 'line': 7}}})
            send({'type': 'event', 'event': 'output', 'body': {'output': 'breakpoint sent'}})
        if command == 'disconnect': break
    """#

    private func launch(_ manager: DebugManager, behavior: String) async {
        let config = DebugAdapterConfig(adapterPath: "/usr/bin/python3", adapterArgs: ["-u", "-c", eventAdapter, behavior], type: "test")
        let args = DebugLaunchConfig(program: "test", args: [], cwd: folder, env: [:], stopOnEntry: false, type: "test")
        await manager.startSession(
            config: config, projectRoot: folder, launchArgs: args,
            client: DebugAdapterClient(heartbeatInterval: .milliseconds(250))
        )
    }

    func testTheAdapterMovesTheBreakpointItVerifiedLater() async throws {
        let manager = DebugManager()
        let path = folder + "/file.harn"
        let disabled = DebugManager.DebugBreakpoint(line: 2, enabled: false)
        let enabled = DebugManager.DebugBreakpoint(line: 3, condition: "x > 0")
        manager.breakpoints[path] = [disabled, enabled]
        await launch(manager, behavior: "responding")
        await TestWait.until("the adapter's event", limit: 5) { manager.outputLog.contains { $0.text == "breakpoint sent" } }
        await TestWait.until("the verified breakpoint on line 7", limit: 2) {
            manager.breakpoints[path]?.last?.line == 7 && manager.breakpoints[path]?.last?.verified == true
        }
        await manager.stopSession()
        let points = try XCTUnwrap(manager.breakpoints[path])
        XCTAssertEqual(points.map(\.id), [disabled.id, enabled.id])
        XCTAssertFalse(points[0].verified)
        XCTAssertEqual(points[1].condition, "x > 0")
    }

    func testTwoUnansweredPingsOfferToEndTheSession() async throws {
        let manager = DebugManager()
        await launch(manager, behavior: "hung")
        let client = try XCTUnwrap(manager.client)
        let pid = await client.processIdentifier
        let adapter = try XCTUnwrap(pid)
        await TestWait.until("the adapter's launch", limit: 5) { manager.outputLog.contains { $0.text == "breakpoint sent" } }
        let pings = URL(fileURLWithPath: folder).appendingPathComponent("pings")
        await TestWait.until("the second ping", limit: 12) {
            (try? String(contentsOf: pings, encoding: .utf8)) == "ping\nping\n"
        }
        await TestWait.until("a way to end the session", limit: 7) {
            manager.statusMessage.contains("stopped responding")
        }
        XCTAssertTrue(manager.isDebugging)
        XCTAssertTrue(manager.isUnresponsive)
        XCTAssertEqual(manager.outputLog.filter { $0.text == DebugManager.unresponsiveMessage }.count, 1)
        AccessibilityProbe.enable(for: self)
        let bar = DebugBarView(
            debugManager: manager, showSessionPane: .constant(false), isSessionPaneVisible: false,
            onPlay: {}, onRerun: {}, canPlay: true
        )
        let view = NSHostingView(rootView: bar)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1280, height: 32),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.contentView = view
        defer { window.contentView = nil }
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(AccessibilityProbe.elements(DebugManager.unresponsiveMessage, asValue: true, in: view).isEmpty)
        let label = L10n.withShortcut(L10n.Debug.stop, for: .debugStop)
        let stop = try XCTUnwrap(AccessibilityProbe.elements(label, in: view).first)
        XCTAssertTrue(stop.accessibilityPerformPress())
        await TestWait.until("the debugger process to end", limit: 3) {
            !manager.isDebugging && kill(adapter, 0) != 0
        }
        XCTAssertFalse(manager.isDebugging)
        XCTAssertFalse(manager.isUnresponsive)
        XCTAssertTrue(manager.statusMessage.isEmpty)
    }

    func testAnAdapterThatRejectsHarnPingIsStillResponding() async throws {
        let manager = DebugManager()
        await launch(manager, behavior: "responding")
        let pings = URL(fileURLWithPath: folder).appendingPathComponent("pings")
        await TestWait.until("the third ping after two rejected ones", limit: 4) {
            (try? String(contentsOf: pings, encoding: .utf8))?.split(separator: "\n").count ?? 0 >= 3
        }
        XCTAssertFalse(manager.isUnresponsive)
        await manager.stopSession()
    }

    func testInvalidSavedPrivacyRefusesBeforeReplacingTheActiveDebugSession() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("debug-privacy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("debug.harn")
        try "fn main() {}".write(to: script, atomically: true, encoding: .utf8)
        let settings = root.appendingPathComponent("config.json")
        try #"{"privacy":{"inferenceReach":"unrecognized","allowTrainingDiscounts":false}}"#
            .write(to: settings, atomically: true, encoding: .utf8)

        let manager = DebugManager.shared
        let activeID = UUID()
        let originalID = manager.activeDebugSessionId
        let originalDebugging = manager.isDebugging
        manager.activeDebugSessionId = activeID
        manager.isDebugging = true
        defer {
            manager.activeDebugSessionId = originalID
            manager.isDebugging = originalDebugging
        }

        let result = await manager.startHarn(
            filePath: script.path,
            projectRoot: root.path,
            privacyProfilePath: settings.path
        )

        guard case .privacyConfigurationInvalid = result else {
            return XCTFail("Expected saved privacy refusal before adapter or provider resolution, got \(result)")
        }
        XCTAssertEqual(manager.activeDebugSessionId, activeID)
        XCTAssertTrue(manager.isDebugging)
    }

    func testRejectedLaunchAndConfigurationKeepTheirFailureAfterCleanup() async throws {
        let adapter = #"""
        import json, sys
        seq = 0
        def send(message):
            global seq
            seq += 1
            message['seq'] = seq
            payload = json.dumps(message).encode()
            sys.stdout.buffer.write(('Content-Length: %d\r\n\r\n' % len(payload)).encode() + payload)
            sys.stdout.buffer.flush()
        while True:
            headers = {}
            while True:
                line = sys.stdin.buffer.readline()
                if not line: sys.exit(0)
                if line == b'\r\n': break
                key, value = line.decode().split(':', 1)
                headers[key.lower()] = value.strip()
            request = json.loads(sys.stdin.buffer.read(int(headers['content-length'])))
            command = request['command']
            rejected = command == sys.argv[1]
            send({'type': 'response', 'request_seq': request['seq'], 'command': command,
                  'success': not rejected, 'message': 'fixture rejected ' + command, 'body': {}})
            if command == 'initialize': send({'type': 'event', 'event': 'initialized'})
            if command == 'disconnect': break
        """#
        for rejectedCommand in ["launch", "configurationDone"] {
            let manager = DebugManager.shared
            let entry = HarnSessionEntry(kind: .debugLaunch, label: "rejected launch", projectRoot: folder)
            HarnSessionRegistry.shared.register(entry)
            manager.activeDebugSessionId = entry.id
            defer { HarnSessionRegistry.shared.remove(id: entry.id) }
            await manager.startSession(
                config: DebugAdapterConfig(adapterPath: "/usr/bin/python3", adapterArgs: ["-u", "-c", adapter, rejectedCommand], type: "test"),
                projectRoot: folder,
                launchArgs: DebugLaunchConfig(program: "test", args: [], cwd: folder, env: [:], stopOnEntry: false, type: "test")
            )
            let terminal = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                HarnSessionRegistry.shared.entry(id: entry.id)?.state == .failed
            }, object: nil)
            await fulfillment(of: [terminal], timeout: 5)
            let failed = try XCTUnwrap(HarnSessionRegistry.shared.entry(id: entry.id))
            XCTAssertEqual(failed.state, .failed, rejectedCommand)
            let reason = failed.failureReason ?? ""
            XCTAssertFalse(reason.isEmpty)
            XCTAssertTrue(reason.contains("fixture rejected \(rejectedCommand)"), reason)
            XCTAssertTrue(manager.outputLog.contains { $0.text == reason })
            XCTAssertNil(manager.activeDebugSessionId)
            XCTAssertFalse(manager.isDebugging)
            await manager.stopSession()
        }
    }

    /// The adapter and the program it debugs are both deaf to a polite stop, and
    /// the program is in a session of its own, as a debugger may start it.
    func testTakingTrustAwayEndsTheDebuggerAndTheProgram() async throws {
        let adapter = #"""
        import json, os, signal, subprocess, sys
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        def send(message):
            payload = json.dumps(dict(message, seq=1)).encode()
            sys.stdout.buffer.write(('Content-Length: %d\r\n\r\n' % len(payload)).encode() + payload)
            sys.stdout.buffer.flush()
        while True:
            headers = {}
            while True:
                line = sys.stdin.buffer.readline()
                if not line: os.execv('/bin/sh', ['/bin/sh', '-c', 'while \#(StandInProgram.testIsRunning); do sleep 0.05; done'])
                if line == b'\r\n': break
                key, value = line.decode().split(':', 1)
                headers[key.lower()] = value.strip()
            request = json.loads(sys.stdin.buffer.read(int(headers['content-length'])))
            command = request['command']
            if command == 'launch':
                program = subprocess.Popen(['/bin/sh', '-c', "trap '' TERM HUP INT; while \#(StandInProgram.testIsRunning); do sleep 0.05; done"],
                                           start_new_session=True)
                with open('programs.part', 'w') as file: file.write('%d %d' % (os.getpid(), program.pid))
                os.rename('programs.part', 'programs')
            if command == 'disconnect': continue
            send({'type': 'response', 'request_seq': request['seq'], 'command': command, 'success': True, 'body': {}})
            if command == 'initialize': send({'type': 'event', 'event': 'initialized'})
        """#
        let manager = DebugManager.shared
        await manager.startSession(
            config: DebugAdapterConfig(adapterPath: "/usr/bin/python3", adapterArgs: ["-u", "-c", adapter], type: "test"),
            projectRoot: folder,
            launchArgs: DebugLaunchConfig(program: "test", args: [], cwd: folder, env: [:], stopOnEntry: false, type: "test")
        )
        let note = URL(fileURLWithPath: folder).appendingPathComponent("programs")
        var programs: [Int32] = []
        defer { programs.forEach { kill($0, SIGKILL) } }
        func wait(_ seconds: TimeInterval, for isTrue: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !isTrue(), Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
            return isTrue()
        }
        let started = await wait(20) {
            programs = ((try? String(contentsOf: note, encoding: .utf8)) ?? "").split(separator: " ").compactMap { Int32($0) }
            return programs.count == 2
        }
        XCTAssertTrue(started, "the program to debug never ran")
        XCTAssertTrue(manager.isDebugging)
        let lines = manager.outputLog.count

        WorkspaceTrustStore(filePath: WorkspaceTrustStore.shared.path).setTrustLevel(.untrusted, forProjectRoot: folder)
        let ended = await wait(2) { programs.allSatisfy { kill($0, 0) != 0 } }
        XCTAssertTrue(ended, "the debugger or its program goes on")
        let stopped = await wait(2) { !manager.isDebugging }
        XCTAssertTrue(stopped, "debugging goes on")
        let told = manager.outputLog.dropFirst(lines).filter { $0.text.contains("no longer trusted") }
        XCTAssertEqual(told.count, 1)
        XCTAssertNil(manager.client)
    }

    func testFailedAdapterStartKeepsItsFailureAfterCleanup() async throws {
        let manager = DebugManager.shared
        let entry = HarnSessionEntry(kind: .debugLaunch, label: "missing adapter", projectRoot: folder)
        HarnSessionRegistry.shared.register(entry)
        manager.activeDebugSessionId = entry.id
        defer { HarnSessionRegistry.shared.remove(id: entry.id) }

        let missing = "/tmp/missing-debug-adapter-\(UUID().uuidString)"
        await manager.startSession(
            config: DebugAdapterConfig(adapterPath: missing, adapterArgs: [], type: "test"),
            projectRoot: folder,
            launchArgs: DebugLaunchConfig(program: "test", args: [], cwd: folder, env: [:], stopOnEntry: false, type: "test")
        )

        let failed = try XCTUnwrap(HarnSessionRegistry.shared.entry(id: entry.id))
        XCTAssertEqual(failed.state, .failed)
        let reason = try XCTUnwrap(failed.failureReason)
        XCTAssertTrue(reason.hasPrefix("Failed to start debug session:"))
        XCTAssertTrue(manager.outputLog.contains { $0.text == reason })
        XCTAssertNil(manager.activeDebugSessionId)
        XCTAssertFalse(manager.isDebugging)
    }

    func testUnreadableFileReturnsFileUnreadable() async {
        let manager = DebugManager.shared
        let result = await manager.startForLanguage(
            filePath: "/tmp/__definitely-does-not-exist__.py",
            projectRoot: folder
        )
        if case .fileUnreadable = result {
            // ok
        } else {
            XCTFail("Expected .fileUnreadable, got \(result)")
        }
    }

    func testUnknownExtensionReturnsUnsupportedLanguage() async throws {
        let projectRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dap-adapter-launch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        let tmp = projectRoot.appendingPathComponent("placeholder.xyznobody")
        try "placeholder".write(to: tmp, atomically: true, encoding: .utf8)

        let result = await DebugManager.shared.startForLanguage(
            filePath: tmp.path,
            projectRoot: projectRoot.path
        )
        if case .unsupportedLanguage(let ext) = result {
            XCTAssertEqual(ext, "xyznobody")
        } else {
            XCTFail("Expected .unsupportedLanguage, got \(result)")
        }
    }
}
