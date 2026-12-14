//
//  HarnVMBridge+Stderr.swift
//  BurinCore
//
//  Quiet-by-default Harn stderr mirroring: redact, line-buffer, filter routine
//  ACP lifecycle/info, and keep warnings/errors on process stderr.
//

import Foundation

extension HarnVMBridge {
    private static let harnStderrLogger = BurinLogger(
        subsystem: "com.burin.code",
        category: "harn-vm"
    )

    /// Tie confinement evidence, including an absent report, to its runtime PID.
    func logProcessConfinement(_ initialized: ACPValue, pid: Int32) {
        guard mirrorHarnStderrVerbose else { return }
        let receipt = ACPValue.object([
            "pid": .int(Int(pid)),
            "processConfinement": initialized["agentCapabilities"]?["_meta"]?["harn"]?["processConfinement"] ?? .null
        ])
        guard let data = try? JSONEncoder().encode(receipt),
              let json = String(data: data, encoding: .utf8) else { return }
        emitMirroredHarnStderrLine(Self.redactSensitiveHeaders("ACP process confinement: \(json)"))
    }

    func startStderrCapture() {
        pipeReaders.start(
            handle: stderrPipe.fileHandleForReading,
            label: "harn-vm-bridge.stderr",
            onEndOfFile: { [weak self] in
                // Flush any trailing partial line once the pipe closes.
                self?.serialQueue.async { [weak self] in
                    self?.flushStderrMirrorBuffer()
                }
            },
            onData: { [weak self] data in
                self?.serialQueue.async { [weak self] in
                    guard let self else { return }
                    self.stderrBuffer = Self.stderrTail(self.stderrBuffer + data)
                    // F26: redact Authorization / Bearer headers before any host
                    // emission. Quiet launches mirror warnings/errors only;
                    // routine ACP lifecycle/info goes to BurinLogger.
                    self.mirrorRedactedHarnStderr(data)
                }
            }
        )
    }

    private func mirrorRedactedHarnStderr(_ data: Data) {
        stderrMirrorBuffer.append(data)
        while let newlineIndex = stderrMirrorBuffer.firstIndex(of: UInt8(ascii: "\n")) {
            let lineData = stderrMirrorBuffer[stderrMirrorBuffer.startIndex..<newlineIndex]
            stderrMirrorBuffer = Data(
                stderrMirrorBuffer[stderrMirrorBuffer.index(after: newlineIndex)...]
            )
            let line = String(data: lineData, encoding: .utf8) ?? ""
            emitMirroredHarnStderrLine(Self.redactSensitiveHeaders(line))
        }
        // A runaway line without a newline is emitted in pieces rather than held.
        if stderrMirrorBuffer.count > Self.stderrTailBytes { flushStderrMirrorBuffer() }
    }

    /// Stderr is retained only as a tail for failure reports. A runtime that logs
    /// steadily for a long session must not grow it, and the newest lines are the
    /// ones that explain a failure. The cut lands after a newline when one exists.
    static let stderrTailBytes = 256 * 1024

    static func stderrTail(_ data: Data) -> Data {
        guard data.count > stderrTailBytes else { return data }
        let tail = data.suffix(stderrTailBytes)
        guard let newline = tail.firstIndex(of: UInt8(ascii: "\n")) else { return Data(tail) }
        return Data(tail[tail.index(after: newline)...])
    }

    /// The crash text a pending request fails with: the runtime's last lines,
    /// then why it ended.
    static func exitFailureText(stderr: String, reason: String, lineCount: Int = 20) -> String {
        let lines = stderr.split(separator: "\n", omittingEmptySubsequences: true).suffix(lineCount)
        return lines.isEmpty ? reason : lines.joined(separator: "\n") + "\n" + reason
    }

    private func flushStderrMirrorBuffer() {
        guard !stderrMirrorBuffer.isEmpty else { return }
        let line = String(data: stderrMirrorBuffer, encoding: .utf8) ?? ""
        stderrMirrorBuffer = Data()
        emitMirroredHarnStderrLine(Self.redactSensitiveHeaders(line))
    }

    private func emitMirroredHarnStderrLine(_ redactedLine: String) {
        switch Self.harnStderrEmission(for: redactedLine, verbose: mirrorHarnStderrVerbose) {
        case .processStderr(let line):
            writeToStandardError("[harn-vm] \(line)\n")
        case .unifiedLog(let line):
            // Debug keeps suppressed lifecycle lines off default Linux
            // StreamLogHandler stderr while remaining available in Console /
            // sink subscribers when debug logging is enabled.
            Self.harnStderrLogger.debug(line)
        case .none:
            break
        }
    }
}
