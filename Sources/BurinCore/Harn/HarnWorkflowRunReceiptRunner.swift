//
//  HarnWorkflowRunReceiptRunner.swift
//  BurinCore
//
//  Materializes a deterministic local run receipt for a portable Harn
//  workflow bundle by invoking `harn workflow run --bundle ... --json
//  --receipt-out ...`. Burin only parses enough of the receipt to render
//  a status surface; the full JSON is persisted next to the bundle for
//  later inspection or diffing.
//

import Foundation

public struct HarnWorkflowRunReceiptOptions: Sendable, Equatable {
    public var triggerId: String?
    public var eventId: String?
    public var receiptOutPath: String?
    public var timeoutSeconds: TimeInterval

    public init(
        triggerId: String? = nil,
        eventId: String? = nil,
        receiptOutPath: String? = nil,
        timeoutSeconds: TimeInterval = 30
    ) {
        self.triggerId = triggerId
        self.eventId = eventId
        self.receiptOutPath = receiptOutPath
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct HarnWorkflowRunReceipt: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let receiptType: String
    public let bundleId: String
    public let bundleVersion: String
    public let workflowId: String
    public let workflowVersion: Int
    public let graphDigest: String
    public let runId: String
    public let triggerId: String?
    public let eventIds: [String]
    public let status: String
    public let executedNodes: [HarnWorkflowExecutedNode]

    public init(
        schemaVersion: Int,
        receiptType: String,
        bundleId: String,
        bundleVersion: String,
        workflowId: String,
        workflowVersion: Int,
        graphDigest: String,
        runId: String,
        triggerId: String?,
        eventIds: [String],
        status: String,
        executedNodes: [HarnWorkflowExecutedNode]
    ) {
        self.schemaVersion = schemaVersion
        self.receiptType = receiptType
        self.bundleId = bundleId
        self.bundleVersion = bundleVersion
        self.workflowId = workflowId
        self.workflowVersion = workflowVersion
        self.graphDigest = graphDigest
        self.runId = runId
        self.triggerId = triggerId
        self.eventIds = eventIds
        self.status = status
        self.executedNodes = executedNodes
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schemaVersion, receiptType, bundleId, bundleVersion, workflowId, workflowVersion, graphDigest,
            runId, triggerId, eventIds, status, executedNodes
    }
}

public struct HarnWorkflowExecutedNode: Codable, Sendable, Equatable, Identifiable {
    public var id: String { nodeId }
    public let nodeId: String
    public let kind: String
    public let promptCapsule: String?
    public let status: String

    public init(nodeId: String, kind: String, promptCapsule: String?, status: String) {
        self.nodeId = nodeId
        self.kind = kind
        self.promptCapsule = promptCapsule
        self.status = status
    }

    enum CodingKeys: String, SnakeCaseCodingKey { case nodeId, kind, promptCapsule, status }
}

public struct HarnWorkflowRunReceiptResult: Sendable, Equatable {
    public let receipt: HarnWorkflowRunReceipt
    public let receiptJSON: Data
    public let savedTo: String?
    public let exitCode: Int32

    public init(receipt: HarnWorkflowRunReceipt, receiptJSON: Data, savedTo: String?, exitCode: Int32) {
        self.receipt = receipt
        self.receiptJSON = receiptJSON
        self.savedTo = savedTo
        self.exitCode = exitCode
    }
}

public enum HarnWorkflowRunReceiptError: Error, LocalizedError, Equatable {
    case harnBinaryNotFound
    case bundleNotFound(String)
    case processLaunchFailed(String)
    case commandTimedOut(String)
    case commandFailed(exitCode: Int32, stderr: String)
    case invalidReceiptJSON(String)

    public var errorDescription: String? {
        switch self {
        case .harnBinaryNotFound:
            return "Could not locate the harn binary. Run ./scripts/fetch-harn.sh or set BURIN_HARN_BINARY."
        case let .bundleNotFound(path):
            return "Workflow bundle not found: \(path)"
        case let .processLaunchFailed(message):
            return "Failed to launch harn workflow run: \(message)"
        case let .commandTimedOut(command):
            return "Timed out running \(command)"
        case let .commandFailed(exitCode, stderr):
            return stderr.isEmpty
                ? "harn workflow run exited \(exitCode)"
                : "harn workflow run exited \(exitCode): \(stderr)"
        case let .invalidReceiptJSON(message):
            return "Failed to parse harn workflow run receipt JSON: \(message)"
        }
    }
}

public final class HarnWorkflowRunReceiptRunner: Sendable {
    private let requireTrust: @Sendable (String) throws -> Void

    public init(
        requireTrust: @escaping @Sendable (String) throws -> Void = WorkspaceTrustStore.shared.requireProjectPrograms(in:)
    ) {
        self.requireTrust = requireTrust
    }

    public func runBundle(
        at bundlePath: String,
        projectRoot: String,
        options: HarnWorkflowRunReceiptOptions = HarnWorkflowRunReceiptOptions(),
        config: HarnVMConfig = HarnVMConfig()
    ) throws -> HarnWorkflowRunReceiptResult {
        try requireTrust(projectRoot)
        guard let binaryPath = HarnVMBridge.findHarnBinary(config: config) else {
            throw HarnWorkflowRunReceiptError.harnBinaryNotFound
        }

        let resolvedBundlePath = resolve(path: bundlePath, relativeTo: projectRoot)
        guard FileManager.default.fileExists(atPath: resolvedBundlePath) else {
            throw HarnWorkflowRunReceiptError.bundleNotFound(bundlePath)
        }

        var arguments = ["workflow", "run", "--bundle", resolvedBundlePath, "--json"]
        if let triggerId = options.triggerId, !triggerId.isEmpty {
            arguments += ["--trigger-id", triggerId]
        }
        if let eventId = options.eventId, !eventId.isEmpty {
            arguments += ["--event-id", eventId]
        }
        let resolvedReceiptPath = options.receiptOutPath.map {
            resolve(path: $0, relativeTo: projectRoot)
        }
        if let resolvedReceiptPath {
            try ensureDirectoryExists(for: resolvedReceiptPath)
            arguments += ["--receipt-out", resolvedReceiptPath]
        }

        let result = try runProcess(
            executable: binaryPath,
            arguments: arguments,
            currentDirectory: projectRoot,
            timeout: options.timeoutSeconds
        )

        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if result.exitCode != 0, stdout.isEmpty {
            throw HarnWorkflowRunReceiptError.commandFailed(
                exitCode: result.exitCode,
                stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        let receipt: HarnWorkflowRunReceipt
        do {
            receipt = try HarnJsonEnvelopeDecoder.decode(HarnWorkflowRunReceipt.self, from: stdout)
        } catch {
            throw HarnWorkflowRunReceiptError.invalidReceiptJSON(error.localizedDescription)
        }
        let receiptJSON = (try? JSONEncoder().encode(receipt)) ?? Data(stdout.utf8)

        return HarnWorkflowRunReceiptResult(
            receipt: receipt,
            receiptJSON: receiptJSON,
            savedTo: resolvedReceiptPath,
            exitCode: result.exitCode
        )
    }

    private func ensureDirectoryExists(for filePath: String) throws {
        let directory = (filePath as NSString).deletingLastPathComponent
        guard !directory.isEmpty else { return }
        try FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true
        )
    }

    private func resolve(path: String, relativeTo projectRoot: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return expanded
        }
        return URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(expanded)
            .standardizedFileURL
            .path
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        currentDirectory: String,
        timeout: TimeInterval
    ) throws -> SubprocessDrainResult {
        switch SubprocessDrain.capture(
            executable: executable,
            arguments: arguments,
            currentDirectory: currentDirectory,
            environment: ProcessInfo.processInfo.environment,
            timeout: timeout
        ) {
        case .success(let result):
            return result
        case .failure(let failure):
            switch failure.error {
            case .launchFailed(let message):
                throw HarnWorkflowRunReceiptError.processLaunchFailed(message)
            case .timedOut(_, let command):
                let detail = [command, failure.output.stdout, failure.output.stderr]
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                throw HarnWorkflowRunReceiptError.commandTimedOut(detail)
            default:
                throw failure.error
            }
        }
    }
}

public extension HarnWorkflowRunReceipt {
    /// Render a compact text summary of the receipt suitable for host/TUI listings.
    func compactText() -> String {
        var lines: [String] = [
            "Receipt \(receiptType)",
            "Bundle \(bundleId) v\(bundleVersion), workflow \(workflowId) v\(workflowVersion)",
            "Status \(status), run \(runId)"
        ]
        if let triggerId, !triggerId.isEmpty {
            lines.append("Trigger \(triggerId)")
        }
        if !eventIds.isEmpty {
            lines.append("Events \(eventIds.joined(separator: ", "))")
        }
        if !executedNodes.isEmpty {
            lines.append("")
            lines.append("Executed nodes")
            for node in executedNodes {
                let capsule = node.promptCapsule.map { ", prompt \($0)" } ?? ""
                lines.append("- \(node.nodeId) [\(node.kind)] \(node.status)\(capsule)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
