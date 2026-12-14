//
//  CoverageService.swift
//  burin
//
//  Collects test coverage data from language-specific coverage tools,
//  normalizes into a unified model, and provides compact context for
//  system prompt injection. Watches coverage artifacts for auto-refresh.
//
//  Supported formats:
//  - Swift: xccov JSON (swift test --enable-code-coverage)
//  - JS/TS: Istanbul/NYC JSON (jest --coverage --coverageReporters=json)
//  - Python: coverage.py JSON (coverage json)
//  - Go: go cover profile (go test -coverprofile=coverage.out)
//  - Rust: llvm-cov JSON (cargo llvm-cov --json)
//

import Foundation
import os
import BurinCore

private let coverageLog = Logger(subsystem: "com.burin.code", category: "Coverage")

/// Accumulator for per-file coverage parsing
struct CoverageFileData {
    var covered: Int
    var total: Int
    var uncovered: [Int]
}

// MARK: - Coverage Data Model

/// Normalized per-file coverage record.
struct FileCoverage: Codable, Identifiable {
    var id: String { filePath }
    let filePath: String                // relative to project root
    var linesCovered: Int = 0
    var linesTotal: Int = 0
    var branchesCovered: Int = 0
    var branchesTotal: Int = 0
    /// Lines that are NOT covered (1-based line numbers).
    var uncoveredLines: [Int] = []

    var lineCoveragePercent: Double {
        guard linesTotal > 0 else { return 0 }
        return Double(linesCovered) / Double(linesTotal) * 100
    }

    var branchCoveragePercent: Double {
        guard branchesTotal > 0 else { return 0 }
        return Double(branchesCovered) / Double(branchesTotal) * 100
    }
}

/// Full project coverage snapshot.
struct CoverageSnapshot: Codable {
    var files: [FileCoverage]
    var timestamp: Date
    var source: String // e.g. "xccov", "istanbul", "coverage.py", "go-cover", "llvm-cov"

    var totalLinesCovered: Int { files.reduce(0) { $0 + $1.linesCovered } }
    var totalLinesTotal: Int { files.reduce(0) { $0 + $1.linesTotal } }

    var overallLineCoveragePercent: Double {
        guard totalLinesTotal > 0 else { return 0 }
        return Double(totalLinesCovered) / Double(totalLinesTotal) * 100
    }
}

// MARK: - Coverage Service

@MainActor
final class CoverageService: ObservableObject {
    static let shared = CoverageService()

    @Published private(set) var snapshot: CoverageSnapshot?
    @Published private(set) var isCollecting = false

    private var projectRoot: String = ""
    private var fileWatcherSource: DispatchSourceFileSystemObject?

    private init() {}

    func configure(projectRoot: String) {
        self.projectRoot = projectRoot
    }

    // MARK: - Collection

    /// Collect coverage data from available coverage artifacts.
    /// Tries each adapter in order and uses the first that succeeds.
    func collect() {
        guard !projectRoot.isEmpty else { return }
        isCollecting = true

        Task {
            let result = await collectCoverage(root: projectRoot)
            self.snapshot = result
            self.isCollecting = false

            // Persist for agent access
            if let result {
                persistSnapshot(result)
            }
        }
    }

    private func collectCoverage(root: String) async -> CoverageSnapshot? {
        // Try each adapter in priority order
        if let snap = await parseXccov(root: root) { return snap }
        if let snap = await parseIstanbul(root: root) { return snap }
        if let snap = parseCoveragePy(root: root) { return snap }
        if let snap = parseGoCover(root: root) { return snap }
        if let snap = await parseLlvmCov(root: root) { return snap }
        return nil
    }

    // MARK: - Swift: xccov

    private func parseXccov(root: String) async -> CoverageSnapshot? {
        // swift test generates .build/debug/codecov/*.json
        let codecovDir = root + "/.build/debug/codecov"
        let fm = FileManager.default
        guard fm.fileExists(atPath: codecovDir) else { return nil }
        let items: [String]
        do {
            items = try fm.contentsOfDirectory(atPath: codecovDir)
        } catch {
            coverageLog.error("Failed to enumerate xccov coverage directory \(codecovDir, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
        guard let jsonFile = items.first(where: { $0.hasSuffix(".json") }) else { return nil }

        let path = codecovDir + "/" + jsonFile
        guard let data = fm.contents(atPath: path),
              let json = decodeJSONObject(from: data, path: path),
              let dataSection = json["data"] as? [[String: Any]] else { return nil }

        var files: [FileCoverage] = []
        for entry in dataSection {
            guard let fileEntries = entry["files"] as? [[String: Any]] else { continue }
            for fileEntry in fileEntries {
                guard let filename = fileEntry["filename"] as? String,
                      let summary = fileEntry["summary"] as? [String: Any],
                      let lines = summary["lines"] as? [String: Any] else { continue }

                let covered = lines["covered"] as? Int ?? 0
                let total = lines["count"] as? Int ?? 0
                let branchCovered = (summary["branches"] as? [String: Any])?["covered"] as? Int ?? 0
                let branchTotal = (summary["branches"] as? [String: Any])?["count"] as? Int ?? 0

                let relative = relativize(filename, root: root)

                // Extract uncovered lines from segments
                var uncovered: [Int] = []
                if let segments = fileEntry["segments"] as? [[Any]] {
                    for seg in segments {
                        if seg.count >= 3,
                           let line = seg[0] as? Int,
                           let hits = seg[2] as? Int,
                           hits == 0 {
                            uncovered.append(line)
                        }
                    }
                }

                files.append(FileCoverage(
                    filePath: relative,
                    linesCovered: covered,
                    linesTotal: total,
                    branchesCovered: branchCovered,
                    branchesTotal: branchTotal,
                    uncoveredLines: uncovered
                ))
            }
        }

        guard !files.isEmpty else { return nil }
        return CoverageSnapshot(files: files, timestamp: Date(), source: "xccov")
    }

    // MARK: - JS/TS: Istanbul / NYC

    private func parseIstanbul(root: String) async -> CoverageSnapshot? {
        // Jest/Vitest generate coverage/coverage-final.json or coverage/coverage-summary.json
        let candidates = [
            root + "/coverage/coverage-final.json",
            root + "/coverage/coverage-summary.json"
        ]

        for candidatePath in candidates {
            guard let data = FileManager.default.contents(atPath: candidatePath),
                  let json = decodeJSONObject(from: data, path: candidatePath) else { continue }

            // coverage-final.json format: { "filepath": { s: {}, b: {}, f: {}, statementMap: {}, ... } }
            // coverage-summary.json format: { "filepath": { lines: { total, covered, ... }, ... } }
            var files: [FileCoverage] = []

            for (filePath, value) in json {
                guard filePath != "total",
                      let fileData = value as? [String: Any] else { continue }

                let relative = relativize(filePath, root: root)

                // Try summary format first
                if let lines = fileData["lines"] as? [String: Any] {
                    let covered = lines["covered"] as? Int ?? 0
                    let total = lines["total"] as? Int ?? 0
                    let branchCovered = (fileData["branches"] as? [String: Any])?["covered"] as? Int ?? 0
                    let branchTotal = (fileData["branches"] as? [String: Any])?["total"] as? Int ?? 0

                    files.append(FileCoverage(
                        filePath: relative,
                        linesCovered: covered,
                        linesTotal: total,
                        branchesCovered: branchCovered,
                        branchesTotal: branchTotal
                    ))
                }
                // Try final format (statement-level)
                else if let statementMap = fileData["statementMap"] as? [String: [String: Any]],
                        let sCounts = fileData["s"] as? [String: Int] {
                    let total = statementMap.count
                    let covered = sCounts.values.filter { $0 > 0 }.count
                    var uncovered: [Int] = []
                    for (key, hits) in sCounts where hits == 0 {
                        if let loc = statementMap[key],
                           let start = loc["start"] as? [String: Any],
                           let line = start["line"] as? Int {
                            uncovered.append(line)
                        }
                    }

                    let branchMap = fileData["b"] as? [String: [Int]] ?? [:]
                    let branchTotal = branchMap.values.reduce(0) { $0 + $1.count }
                    let branchCovered = branchMap.values.reduce(0) { acc, branches in
                        acc + branches.filter { $0 > 0 }.count
                    }

                    files.append(FileCoverage(
                        filePath: relative,
                        linesCovered: covered,
                        linesTotal: total,
                        branchesCovered: branchCovered,
                        branchesTotal: branchTotal,
                        uncoveredLines: uncovered.sorted()
                    ))
                }
            }

            guard !files.isEmpty else { continue }
            return CoverageSnapshot(files: files, timestamp: Date(), source: "istanbul")
        }

        return nil
    }

    // MARK: - Python: coverage.py

    private func parseCoveragePy(root: String) -> CoverageSnapshot? {
        let path = root + "/coverage.json"
        guard let data = FileManager.default.contents(atPath: path),
              let json = decodeJSONObject(from: data, path: path),
              let filesSection = json["files"] as? [String: [String: Any]] else { return nil }

        var files: [FileCoverage] = []
        for (filePath, fileData) in filesSection {
            let summary = fileData["summary"] as? [String: Any] ?? [:]
            let covered = summary["covered_lines"] as? Int ?? 0
            let missing = summary["missing_lines"] as? Int ?? 0
            let total = covered + missing
            let branchCovered = summary["covered_branches"] as? Int ?? 0
            let branchTotal = (summary["num_branches"] as? Int) ?? 0

            let missingLines = (fileData["missing_lines"] as? [Int]) ?? []
            let relative = relativize(filePath, root: root)

            files.append(FileCoverage(
                filePath: relative,
                linesCovered: covered,
                linesTotal: total,
                branchesCovered: branchCovered,
                branchesTotal: branchTotal,
                uncoveredLines: missingLines
            ))
        }

        guard !files.isEmpty else { return nil }
        return CoverageSnapshot(files: files, timestamp: Date(), source: "coverage.py")
    }

    // MARK: - Go: cover profile

    private func parseGoCover(root: String) -> CoverageSnapshot? {
        let path = root + "/coverage.out"
        let content: String
        do {
            content = try String(contentsOfFile: path, encoding: .utf8)
        } catch {
            if (error as NSError).code != NSFileReadNoSuchFileError {
                coverageLog.error("Failed to read Go coverage profile \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            }
            return nil
        }

        let lines = content.components(separatedBy: .newlines)
        guard lines.first?.hasPrefix("mode:") == true else { return nil }

        // Format: filepath:startLine.startCol,endLine.endCol count
        var fileData: [String: CoverageFileData] = [:]
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            // Parse: "pkg/file.go:10.5,15.2 1 5" (count at end)
            guard let colonIdx = trimmed.firstIndex(of: ":") else { continue }
            let filePath = String(trimmed[..<colonIdx])
            let rest = trimmed[trimmed.index(after: colonIdx)...]

            let parts = rest.split(separator: " ")
            guard parts.count >= 2,
                  let hits = Int(parts.last ?? "0") else { continue }

            // Extract line range
            let rangePart = String(parts[0])
            let rangeParts = rangePart.split(separator: ",")
            guard rangeParts.count == 2 else { continue }
            let startLine = Int(rangeParts[0].split(separator: ".").first ?? "0") ?? 0
            let endLine = Int(rangeParts[1].split(separator: ".").first ?? "0") ?? 0

            let lineCount = max(1, endLine - startLine + 1)
            let relative = relativize(filePath, root: root)

            var entry = fileData[relative, default: CoverageFileData(covered: 0, total: 0, uncovered: [])]
            entry.total += lineCount
            if hits > 0 {
                entry.covered += lineCount
            } else {
                for l in startLine...endLine {
                    entry.uncovered.append(l)
                }
            }
            fileData[relative] = entry
        }

        guard !fileData.isEmpty else { return nil }

        let files = fileData.map { path, data in
            FileCoverage(
                filePath: path,
                linesCovered: data.covered,
                linesTotal: data.total,
                uncoveredLines: data.uncovered.sorted()
            )
        }

        return CoverageSnapshot(files: files, timestamp: Date(), source: "go-cover")
    }

    // MARK: - Rust: llvm-cov

    private func parseLlvmCov(root: String) async -> CoverageSnapshot? {
        // cargo llvm-cov generates JSON output
        let path = root + "/target/llvm-cov-target/coverage.json"
        guard let data = FileManager.default.contents(atPath: path),
              let json = decodeJSONObject(from: data, path: path),
              let dataSection = json["data"] as? [[String: Any]] else { return nil }

        // Same format as xccov (both use LLVM)
        var files: [FileCoverage] = []
        for entry in dataSection {
            guard let fileEntries = entry["files"] as? [[String: Any]] else { continue }
            for fileEntry in fileEntries {
                guard let filename = fileEntry["filename"] as? String,
                      let summary = fileEntry["summary"] as? [String: Any],
                      let lines = summary["lines"] as? [String: Any] else { continue }

                let covered = lines["covered"] as? Int ?? 0
                let total = lines["count"] as? Int ?? 0
                let relative = relativize(filename, root: root)

                files.append(FileCoverage(
                    filePath: relative,
                    linesCovered: covered,
                    linesTotal: total
                ))
            }
        }

        guard !files.isEmpty else { return nil }
        return CoverageSnapshot(files: files, timestamp: Date(), source: "llvm-cov")
    }

    // MARK: - Persistence

    private func persistSnapshot(_ snapshot: CoverageSnapshot) {
        let dir = projectRoot + "/.burin/index"
        let path = dir + "/coverage.json"
        do {
            try BurinGitignoreManager.ensureProjectBurinSubdirectory(
                projectRoot: projectRoot,
                relativePath: "index"
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(snapshot)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            coverageLog.error("Failed to persist coverage snapshot to \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func relativize(_ path: String, root: String) -> String {
        let rootWithSlash = root.hasSuffix("/") ? root : root + "/"
        if path.hasPrefix(rootWithSlash) {
            return String(path.dropFirst(rootWithSlash.count))
        }
        return path
    }

    private func decodeJSONObject(from data: Data, path: String) -> [String: Any]? {
        do {
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            coverageLog.error("Failed to decode coverage JSON \(path, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }
}
