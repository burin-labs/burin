//
//  DiffReview.swift
//  burin
//
//  What both reviews share: how much of a diff one question carries, and what
//  the person is told when no review comes back.
//

import BurinCore
import Foundation

/// A diff cut to what one review takes. Files stay whole, and what is left out is named.
struct DiffReview {
    /// In characters.
    static let limit = 50_000

    let diff: String
    /// Names what didn't fit, for the model and for the person. Empty when all of it did.
    let note: String

    init(_ whole: String, limit: Int = DiffReview.limit) {
        // By bytes: to Swift, a Windows line end is one character that is not "\n".
        let header = Array("diff --git ".utf8)
        let starts = whole.utf8.split(separator: UInt8(ascii: "\n")).filter { $0.starts(with: header) }.map(\.startIndex)
        var kept = "", size = 0, leftOut: [String] = []
        for (start, end) in zip(starts, starts.dropFirst() + [whole.endIndex]) {
            let file = whole[start..<end]
            let length = file.unicodeScalars.count
            if size + length <= limit {
                kept += file
                size += length
            } else {
                leftOut.append(Self.name(of: file))
            }
        }
        if kept.isEmpty, let first = starts.first {
            // Not one file fits, so the first is cut, after a whole line.
            let start = String(whole[first...].unicodeScalars.prefix(limit))
            let end = start.utf8.lastIndex(of: UInt8(ascii: "\n")).map { start.utf8.index(after: $0) }
            kept = String(start[..<(end ?? start.endIndex)])
        }
        diff = kept
        let names = leftOut.prefix(10).joined(separator: ", ") + (leftOut.count > 10 ? ", … (+\(leftOut.count - 10))" : "")
        note = leftOut.isEmpty ? "" : String(
            localized: "Burin reviews up to \(limit) characters at a time. Not reviewed, or only in part: \(names)"
        )
    }

    private static func name(of file: Substring) -> String {
        let header = file.prefix { !$0.isNewline }
        return header.range(of: " b/", options: .backwards).map { String(header[$0.upperBound...]) } ?? String(header)
    }

    /// The model's answer. When there is none, the person is told why, and nothing counts as reviewed.
    @MainActor
    func ask(_ pipeline: String, _ about: [String: HarnValue] = [:], in root: String) async -> String? {
        let about = about.merging(["diff": .string(diff), "note": .string(note)]) { _, own in own }
        do {
            let answer = try await LightweightPipelineRunner.ask(pipeline, about: about, in: root, project: root)
            if let answer = answer.trimmedNonEmpty { return answer }
            say(String(localized: "The model gave no answer. Nothing was reviewed."))
        } catch HarnVMError.trustTakenAway {
            say(String(localized: "Burin stopped this review because the folder is no longer trusted."))
        } catch HarnVMError.cancelled {
        } catch is CancellationError {
        } catch {
            say(String(localized: "Burin could not review these changes."), detail: error.localizedDescription)
        }
        return nil
    }

    @MainActor
    private func say(_ message: String, detail: String? = nil) {
        NotificationManager.shared.addNotification(.warning(message, detail: detail))
    }
}
