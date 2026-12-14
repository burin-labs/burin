//
//  MultibufferService.swift
//  burin
//
//  Creates MultibufferDocuments from search results, diagnostics, or LSP references.
//

import Foundation
import os

private let multibufferLogger = Logger(subsystem: "com.burin.code", category: "Multibuffer")

@MainActor
class MultibufferService {
    static let shared = MultibufferService()

    /// Number of context lines to include above and below each match
    private let contextLineCount = 3

    /// Create a multibuffer from project search results.
    /// Groups results by file and merges overlapping line ranges.
    func createFromSearchResults(_ results: [SearchResult], query: String) -> MultibufferDocument? {
        guard !results.isEmpty else { return nil }

        // Group by file path
        var resultsByFile: [String: [SearchResult]] = [:]
        for result in results {
            resultsByFile[result.filePath, default: []].append(result)
        }

        var excerpts: [MultibufferExcerpt] = []

        for (filePath, fileResults) in resultsByFile.sorted(by: { $0.key < $1.key }) {
            guard let fileContent = readFile(atPath: filePath) else { continue }
            let lines = fileContent.components(separatedBy: "\n")
            let lineCount = lines.count

            // Sort results by line number
            let sorted = fileResults.sorted { $0.lineNumber < $1.lineNumber }

            // Merge overlapping ranges
            let ranges = mergeRanges(sorted.map { $0.lineNumber }, totalLines: lineCount, context: contextLineCount)

            for range in ranges {
                let excerptLines = lines[range.lowerBound - 1 ... min(range.upperBound - 1, lineCount - 1)]
                let content = excerptLines.joined(separator: "\n")

                excerpts.append(MultibufferExcerpt(
                    sourceFilePath: filePath,
                    sourceLineRange: range,
                    content: content,
                    originalContent: content,
                    contextLines: contextLineCount
                ))
            }
        }

        guard !excerpts.isEmpty else { return nil }

        return MultibufferDocument(
            title: "Search: \(query)",
            excerpts: excerpts
        )
    }

    /// Merge line numbers into non-overlapping ranges with context.
    /// Exposed as internal for testing via `testMergeRanges`.
    func mergeRanges(_ lineNumbers: [Int], totalLines: Int, context: Int) -> [ClosedRange<Int>] {
        guard !lineNumbers.isEmpty else { return [] }

        var ranges: [ClosedRange<Int>] = []
        var currentStart = max(1, lineNumbers[0] - context)
        var currentEnd = min(totalLines, lineNumbers[0] + context)

        for lineNum in lineNumbers.dropFirst() {
            let newStart = max(1, lineNum - context)
            let newEnd = min(totalLines, lineNum + context)

            if newStart <= currentEnd + 1 {
                // Overlapping — extend
                currentEnd = max(currentEnd, newEnd)
            } else {
                // Non-overlapping — flush previous
                ranges.append(currentStart...currentEnd)
                currentStart = newStart
                currentEnd = newEnd
            }
        }
        ranges.append(currentStart...currentEnd)

        return ranges
    }

    private func readFile(atPath filePath: String) -> String? {
        do {
            return try String(contentsOfFile: filePath, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            multibufferLogger.error("Skipped missing file while building multibuffer excerpt: \(filePath, privacy: .private(mask: .hash))")
            return nil
        } catch {
            multibufferLogger.error("Failed to read multibuffer source file \(filePath, privacy: .private(mask: .hash)): \(error.localizedDescription)")
            return nil
        }
    }
}
