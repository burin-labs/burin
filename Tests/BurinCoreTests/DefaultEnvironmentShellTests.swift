import Foundation
import XCTest
@testable import BurinCore

final class DefaultEnvironmentShellTests: XCTestCase {
    func testActualShellDrainsMergedOutputAndRetainsNonzeroExit() async throws {
        let fixture = try SubprocessCaptureFixture(body: """
        sys.stdout.write("  " + "x" * 262144)
        sys.stdout.flush()
        sys.stderr.write("y" * 262144 + "  \\n")
        sys.stderr.flush()
        sys.exit(23)
        """)
        defer { fixture.remove() }

        let captured = await DefaultEnvironmentShell().run(
            "exec " + TemplateValidator.shellEscape(fixture.executable.path), timeoutSeconds: 3
        )
        let result = try XCTUnwrap(captured)

        XCTAssertEqual(result.exitCode, 23)
        XCTAssertTrue(result.output == String(repeating: "x", count: 262_144)
            + String(repeating: "y", count: 262_144), "Both complete streams must be merged and trimmed")
    }

    func testActualShellTimeoutStopsAChildThatRefusesTermAndRetainsDiagnostics() async throws {
        let fixture = try SubprocessCaptureFixture(body: """
        import signal
        with open("pid", "w") as target:
            target.write(str(os.getpid()))
        def refuse_term(signum, frame):
            sys.stderr.write("term-observed")
            sys.stderr.flush()
        signal.signal(signal.SIGTERM, refuse_term)
        sys.stderr.write("partial-shell-diagnostic:")
        sys.stderr.flush()
        threading.Event().wait()
        """)
        defer { fixture.remove() }
        let command = "cd " + TemplateValidator.shellEscape(fixture.directory.path)
            + " && exec " + TemplateValidator.shellEscape(fixture.executable.path)

        let captured = await DefaultEnvironmentShell().run(command, timeoutSeconds: 1)
        let result = try XCTUnwrap(captured)

        XCTAssertEqual(result.exitCode, -1, "Timeout is the shared owner's explicit failure status")
        XCTAssertTrue(result.output.contains("partial-shell-diagnostic:"))
        XCTAssertTrue(result.output.contains("term-observed"), "The child reached and refused TERM")
        XCTAssertFalse(result.output.contains("watchdog-expired"), "The owner must stop the child")
        fixture.assertWatchdogDidNotFire()
        try fixture.assertChildExited()
    }
}
