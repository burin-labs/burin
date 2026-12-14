//
//  DAPAdapterInstaller.swift
//  burin
//
//  Drives installing a missing DAP adapter (debugpy, dlv, js-debug, etc.).
//  Runs the per-OS install command from the catalog in a Process and
//  streams every stdout/stderr line into HarnLogStream so the Output tab
//  shows progress live. Never installs silently — the caller surfaces
//  DebugAdapterInstallSheet for explicit confirmation before calling
//  `run()`.
//
//  Detection (whether the adapter is currently installed) lives in
//  BurinCore so the CLI and eval harness share it.
//

import Foundation
import BurinCore
import LSPClient

@MainActor
final class DAPAdapterInstaller: ObservableObject {
    static let shared = DAPAdapterInstaller()

    enum State: Equatable {
        case idle
        case running
        case succeeded
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var logLines: [String] = []

    private var process: Process?
    private let logger = BurinLogger(subsystem: "com.burin.ide", category: "dap-install")

    /// Run the install command for a given language. Returns true on
    /// success. Streams stdout/stderr into `HarnLogStream` under a
    /// synthetic session id so the Output tab shows progress.
    @discardableResult
    func run(
        for config: DAPLanguageConfig,
        host: HostOS = .current,
        sessionId: UUID = UUID()
    ) async -> Bool {
        guard state != .running else { return false }
        guard let command = config.installCommands.command(for: host), !command.isEmpty else {
            state = .failed(String(localized: "No install recipe for \(config.adapterName) on this OS."))
            return false
        }

        state = .running
        logLines = []
        appendLog("$ \(command)", sessionId: sessionId)

        let ok = await spawn(command: command, sessionId: sessionId)
        state = ok ? .succeeded : .failed(String(localized: "Install command exited with a non-zero status."))
        return ok
    }

    func cancel() {
        if let p = process, p.isRunning {
            p.terminate()
        }
        process = nil
        if state == .running {
            state = .failed(String(localized: "Cancelled."))
        }
    }

    // MARK: - Private

    private func spawn(command: String, sessionId: UUID) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-l", "-c", command]

            let stdout = Pipe()
            let stderr = Pipe()
            p.standardOutput = stdout
            p.standardError = stderr

            stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor in self?.appendLog(text, sessionId: sessionId) }
            }
            stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
                let data = handle.availableData
                guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
                Task { @MainActor in self?.appendLog(text, sessionId: sessionId, isError: true) }
            }

            p.terminationHandler = { proc in
                stdout.fileHandleForReading.readabilityHandler = nil
                stderr.fileHandleForReading.readabilityHandler = nil
                continuation.resume(returning: proc.terminationStatus == 0)
            }

            self.process = p
            do {
                try ChildProcessLaunch.launch(p)
            } catch {
                logger.error("Failed to spawn install process: \(error.localizedDescription)")
                continuation.resume(returning: false)
            }
        }
    }

    private func appendLog(_ text: String, sessionId: UUID, isError: Bool = false) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for line in lines where !line.isEmpty {
            logLines.append(line)
            if logLines.count > 2000 { logLines.removeFirst(logLines.count - 2000) }
            HarnLogStream.shared.append(
                sessionId: sessionId,
                source: .burinLogger("dap-install"),
                level: isError ? .error : .info,
                message: line
            )
        }
    }
}
