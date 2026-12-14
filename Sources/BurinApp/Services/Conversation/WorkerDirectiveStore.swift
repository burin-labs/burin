//
//  WorkerDirectiveStore.swift
//  burin
//
//  File-backed log of WorkerDirectives, persisted under
//  `<projectRoot>/.burin/worker-directives/<workerId>.jsonl`. Cooperative
//  cancellation also drops a `<workerId>.cancel` sentinel that pipelines can
//  poll at safe checkpoints.
//

import Foundation
import BurinCore

final class WorkerDirectiveStore {
    private let projectRoot: String
    private let directoryURL: URL
    private let queue = DispatchQueue(label: "burin.workerDirectiveStore")
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(projectRoot: String) {
        self.projectRoot = projectRoot
        self.directoryURL = URL(fileURLWithPath: projectRoot, isDirectory: true)
            .appendingPathComponent(".burin", isDirectory: true)
            .appendingPathComponent("worker-directives", isDirectory: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
    }

    /// Appends a directive to the worker's log. Returns the persisted
    /// directive (with normalized fields) or nil if persistence failed —
    /// callers should still update in-memory state when persistence fails so
    /// the user's intent is honored visually.
    @discardableResult
    func append(_ directive: WorkerDirective) -> WorkerDirective? {
        queue.sync {
            do {
                try ensureDirectoryExists()
                let url = logURL(for: directive.workerId)
                let data = try encoder.encode(directive)
                try appendLine(data: data, to: url)
                if directive.kind == .cancel {
                    try writeCancelMarker(for: directive)
                }
                return directive
            } catch {
                return nil
            }
        }
    }

    func directives(for workerId: String) -> [WorkerDirective] {
        queue.sync {
            let url = logURL(for: workerId)
            guard let data = try? Data(contentsOf: url) else { return [] }
            guard let text = String(data: data, encoding: .utf8) else { return [] }
            var entries: [WorkerDirective] = []
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let lineData = line.data(using: .utf8) else { continue }
                if let entry = try? decoder.decode(WorkerDirective.self, from: lineData) {
                    entries.append(entry)
                }
            }
            return entries.sorted { $0.issuedAt < $1.issuedAt }
        }
    }

    func hasCancelMarker(for workerId: String) -> Bool {
        queue.sync {
            FileManager.default.fileExists(atPath: cancelMarkerURL(for: workerId).path)
        }
    }

    /// Route through the `.burin/` owner rather than `createDirectory` on a
    /// hand-built path: `withIntermediateDirectories` would otherwise create
    /// `.burin` itself with the default umask, leaving the project's session
    /// state world-readable (#5747).
    private func ensureDirectoryExists() throws {
        try BurinGitignoreManager.ensureProjectBurinSubdirectory(
            projectRoot: projectRoot,
            relativePath: "worker-directives"
        )
    }

    private func logURL(for workerId: String) -> URL {
        directoryURL.appendingPathComponent("\(sanitized(workerId)).jsonl")
    }

    private func cancelMarkerURL(for workerId: String) -> URL {
        directoryURL.appendingPathComponent("\(sanitized(workerId)).cancel")
    }

    private func writeCancelMarker(for directive: WorkerDirective) throws {
        let url = cancelMarkerURL(for: directive.workerId)
        let payload = try encoder.encode(directive)
        try payload.write(to: url, options: .atomic)
    }

    private func appendLine(data: Data, to url: URL) throws {
        var line = data
        line.append(0x0A) // newline

        if FileManager.default.fileExists(atPath: url.path) {
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
        } else {
            try line.write(to: url, options: .atomic)
        }
    }

    private func sanitized(_ workerId: String) -> String {
        workerId
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .replacingOccurrences(of: " ", with: "_")
    }
}
