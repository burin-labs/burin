//
//  TestbenchTape.swift
//  BurinApp
//
//  Finds a project's recorded runs on disk, and hides secrets and hidden
//  reasoning in what a recording shows. `RunTimeline` reads the runs.
//

import BurinCore
import Crypto
import Foundation

public struct TestbenchTapeSummary: Identifiable, Sendable, Equatable {
    public var id: String { path }
    public let path: String
    public let displayName: String
    public let runID: String
    public let modifiedAt: Date?
    /// The Studio run file beside the tape, which names the run's task.
    let studioRun: StudioRunFile?
    /// The run's check, cost and wall time, once it has ended.
    let studioResult: StudioRunResult?
    /// Whether the run was still going when it was listed.
    let isRunning: Bool

    /// From the file system alone: listing runs never parses a recording.
    public init(url: URL) {
        path = url.path
        displayName = url.lastPathComponent
        runID = url.deletingLastPathComponent().lastPathComponent
        modifiedAt = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        studioRun = StudioRunFile.load(tapePath: url.path)
        studioResult = StudioRunResult.load(tapePath: url.path)
        isRunning = studioRun?.isRunning == true
    }
}

public enum TestbenchTapeDiscovery {
    /// Where a project's recorded runs are kept: Burin's own folder. A recorded
    /// run belongs to the person who recorded it. The folder is named for the
    /// project's real path, so each worktree has its own runs, and a project
    /// that moved starts a new list.
    public static func folder(projectRoot: String) -> URL {
        let project = URL(fileURLWithPath: projectRoot).resolvingSymlinksInPath()
        let path = (project.path as NSString).standardizingPath
        let hash = SHA256.hash(data: Data(path.utf8)).prefix(6).hexEncodedString()
        let name = "\(project.lastPathComponent.prefix(40))-\(hash)"
        return URL(fileURLWithPath: BurinPlatformPaths.burinFile("studio/runs"), isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    /// The folder to delete for the run at `tapePath`: one directly among the
    /// project's recorded runs, with no link in the way that leads elsewhere.
    static func deletableRun(tapePath: String, projectRoot: String) -> URL? {
        let run = URL(fileURLWithPath: tapePath).deletingLastPathComponent()
        let home = URL(fileURLWithPath: BurinPlatformPaths.burinDirectory, isDirectory: true).resolvingSymlinksInPath()
        let expected = home.appendingPathComponent("studio/runs/\(folder(projectRoot: projectRoot).lastPathComponent)")
            .appendingPathComponent(run.lastPathComponent)
        return run.resolvingSymlinksInPath().path == expected.path ? expected : nil
    }

    public static func discover(projectRoot: String) -> [TestbenchTapeSummary] {
        let root = folder(projectRoot: projectRoot)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        let urls = discoverTapeURLs(under: root)
        return urls.map(TestbenchTapeSummary.init(url:)).sorted { lhs, rhs in
            switch (lhs.modifiedAt, rhs.modifiedAt) {
            case let (l?, r?): return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs.path < rhs.path
            }
        }
    }

    public static func discoverTapeURLs(under root: URL) -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var urls: [URL] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            if name == "tape.bin" || name.hasSuffix(".tape") || name.hasSuffix(".testbench-tape") {
                urls.append(url)
            }
        }
        return urls
    }
}

public enum TestbenchTapeError: LocalizedError, Equatable {
    case emptyTape
    case invalidHeader

    public var errorDescription: String? {
        switch self {
        case .emptyTape:
            return String(localized: "This recording is empty.")
        case .invalidHeader:
            return String(localized: "This recording's header is invalid.")
        }
    }
}

public enum TestbenchPayloadRedactor {
    public static func redact(_ payload: [String: HarnValue]) -> [String: HarnValue] {
        payload.mapValuesWithKeys { key, value in
            redact(value, key: key)
        }
    }

    public static func redact(_ value: HarnValue) -> HarnValue {
        redact(value, key: nil)
    }

    fileprivate static func redact(_ value: HarnValue, key: String?) -> HarnValue {
        // A count under a key like `input_tokens` is not a secret.
        if let key, isSensitiveKey(key), !value.isScalarCount {
            return .string("[redacted]")
        }
        if let key, isHiddenReasoningKey(key) {
            return .string("[hidden]")
        }
        switch value {
        case .dict(let dict):
            return .dict(dict.mapValuesWithKeys { childKey, child in
                redact(child, key: childKey)
            })
        case .list(let items):
            return .list(items.map { redact($0, key: key) })
        case .string(let text):
            return .string(redactText(text) ?? text)
        default:
            return value
        }
    }

    fileprivate static func redactText(_ text: String?) -> String? {
        guard let text else { return nil }
        return CredentialSecretValueRedactor.redactValues(in: text)
    }

    private static func isSensitiveKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        let compact = lowered.filter { $0 != "_" && $0 != "-" }
        if compact == "protectedvalues" { return true }
        return ["secret", "token", "password", "credential", "api_key", "apikey", "authorization"]
            .contains { lowered.contains($0) }
    }

    private static func isHiddenReasoningKey(_ key: String) -> Bool {
        let lowered = key.lowercased()
        return lowered.contains("thinking") || lowered.contains("reasoning") || lowered.contains("hidden_chain")
    }
}

private extension Dictionary where Key == String, Value == HarnValue {
    func mapValuesWithKeys(_ transform: (String, HarnValue) -> HarnValue) -> [String: HarnValue] {
        var out: [String: HarnValue] = [:]
        for (key, value) in self {
            out[key] = transform(key, value)
        }
        return out
    }
}

private extension HarnValue {
    var isScalarCount: Bool {
        switch self {
        case .int, .float, .bool: return true
        default: return false
        }
    }
}
