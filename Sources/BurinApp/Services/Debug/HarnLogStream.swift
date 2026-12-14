//
//  HarnLogStream.swift
//  burin
//
//  Unified log ring-buffer for Harn-related output: VM stderr,
//  BurinLogger entries tagged with Harn categories, and DAP output events.
//  Backed by an `@MainActor` observable store so the Logs tab can render
//  live without each source re-implementing its own pub/sub.
//

import Foundation
import SwiftUI
import BurinCore

/// Source of a `HarnLogEntry` — kept coarse so the UI filter is easy to grok.
enum HarnLogSource: Hashable {
    case vmStderr
    case burinLogger(String)  // category
    case dapOutput(String)    // DAP output category: "stdout" / "stderr" / "console" / "telemetry"
}

enum HarnLogLevel: String, CaseIterable {
    case debug, info, warn, error
}

struct HarnLogEntry: Identifiable {
    let id = UUID()
    let timestamp: Date
    let sessionId: UUID?
    let source: HarnLogSource
    let level: HarnLogLevel
    let message: String
}

@MainActor
final class HarnLogStream: ObservableObject {
    static let shared = HarnLogStream()

    @Published private(set) var entries: [HarnLogEntry] = []
    private let capacity: Int

    init(capacity: Int = 10_000) {
        self.capacity = capacity
    }

    func append(
        timestamp: Date = Date(),
        sessionId: UUID? = nil,
        source: HarnLogSource,
        level: HarnLogLevel = .info,
        message: String
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        entries.append(HarnLogEntry(
            timestamp: timestamp,
            sessionId: sessionId,
            source: source,
            level: level,
            message: trimmed
        ))
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }

    func clear() {
        entries.removeAll()
    }

    func exportToFile(at url: URL) throws {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = []
        for entry in entries {
            let ts = formatter.string(from: entry.timestamp)
            let source = describe(source: entry.source)
            lines.append("[\(ts)] [\(entry.level.rawValue.uppercased())] [\(source)] \(entry.message)")
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func describe(source: HarnLogSource) -> String {
        switch source {
        case .vmStderr: return "vm.stderr"
        case .burinLogger(let cat): return "logger.\(cat)"
        case .dapOutput(let cat): return "dap.\(cat)"
        }
    }
}
