import Foundation
import XCTest

/// Own the fixture from its first listening address to the last child exit.
/// Both waits are bounded, even if the child dies before it prints an address.
public final class TestModelServer {
    public let endpoint: String
    private var pid: Int32?

    public init(receipt: URL, responsePlan: URL? = nil) throws {
        #if os(Linux) || os(macOS)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/privacy-model-server.py")
        var arguments = ["python3", script.path, receipt.path, String(ProcessInfo.processInfo.processIdentifier)]
        if let responsePlan { arguments.append(responsePlan.path) }
        let config = ProcessRunConfig(executableURL: URL(fileURLWithPath: "/usr/bin/env"), arguments: arguments)
        let stdout = receipt.appendingPathExtension("address")
        let stderr = receipt.appendingPathExtension("errors")
        let child = try TestProcessRunner.spawn(config, stdoutURL: stdout, stderrURL: stderr)
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            guard case .running = TestProcessRunner.poll(child) else {
                throw TestProcessError.launchFailed("The model fixture exited before binding")
            }
            if let line = try? String(contentsOf: stdout, encoding: .utf8), line.hasSuffix("\n"),
               let address = URL(string: line.trimmingCharacters(in: .newlines)),
               address.scheme == "http", address.host == "127.0.0.1", address.port != nil {
                endpoint = address.absoluteString
                pid = child
                return
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        _ = TestProcessRunner.waitForPOSIXProcess(child, timeout: 0, killGrace: 2)
        throw TestProcessError.timedOut(15)
        #else
        throw XCTSkip("The model fixture needs a POSIX host")
        #endif
    }

    public func close() {
        #if os(Linux) || os(macOS)
        guard let pid else { return }
        self.pid = nil
        if TestProcessRunner.waitForPOSIXProcess(pid, timeout: 0, killGrace: 2) == nil {
            XCTFail("The model fixture did not exit after termination")
        }
        #endif
    }

    deinit { close() }
}
