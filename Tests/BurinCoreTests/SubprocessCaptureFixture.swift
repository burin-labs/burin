import Foundation
import XCTest
@testable import BurinCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct SubprocessCaptureFixture {
    let directory: URL
    let executable: URL

    init(body: String) throws {
        #if os(Windows)
        throw XCTSkip("Executable Python fixtures require a POSIX shebang.")
        #else
        guard let python = ExecutableResolver.resolve("python3", includeCommonSearchPaths: false) else {
            throw XCTSkip("python3 is unavailable")
        }
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("burin-capture-\(UUID().uuidString)", isDirectory: true)
        executable = directory.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try """
            #!\(python)
            import os
            import signal
            import sys
            import threading

            # A Swift Linux worker thread's blocked signal mask is inherited by the child, so
            # TERM would stay pending and the child would never get to refuse it.
            signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGINT, signal.SIGTERM])

            def expire():
                try:
                    with open(os.path.join(os.path.dirname(__file__), "watchdog-expired"), "w") as receipt:
                        receipt.write("expired")
                    os.set_blocking(2, False)
                    os.write(2, b"watchdog-expired")
                finally:
                    os._exit(88)

            watchdog = threading.Timer(5, expire)
            watchdog.daemon = True
            watchdog.start()
            \(body)
            """.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        #endif
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    func assertWatchdogDidNotFire(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("watchdog-expired").path),
            "The subprocess owner must stop the child before its watchdog fires", file: file, line: line
        )
    }

    func assertChildExited(file: StaticString = #filePath, line: UInt = #line) throws {
        #if canImport(Darwin) || canImport(Glibc)
        let text = try String(contentsOf: directory.appendingPathComponent("pid"), encoding: .utf8)
        let pid = try XCTUnwrap(Int32(text), file: file, line: line)
        XCTAssertGreaterThan(pid, 0, file: file, line: line)
        guard pid > 0 else { return }
        let result = kill(pid, 0)
        let error = errno
        XCTAssertEqual(result, -1, "The child must be gone before the caller returns", file: file, line: line)
        XCTAssertEqual(error, ESRCH, "Child exit must be measured, not permission denied", file: file, line: line)
        #endif
    }
}
