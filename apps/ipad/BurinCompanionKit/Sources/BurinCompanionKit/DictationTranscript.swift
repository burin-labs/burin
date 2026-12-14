import Foundation

/// Dictated speech as audio-timed pieces, shared by the IDE composer and the
/// iPad companion so both apply one revision rule. A final piece replaces
/// every piece it covers; an in-progress piece replaces only earlier
/// in-progress text. Not part of the wire contract.
public struct DictationTranscript: Sendable {
    public struct Segment: Equatable, Sendable {
        public let text: String
        public let startSeconds: Double
        public let durationSeconds: Double
        public let isFinal: Bool

        public init(text: String, startSeconds: Double, durationSeconds: Double, isFinal: Bool) {
            self.text = text
            self.startSeconds = startSeconds
            self.durationSeconds = durationSeconds
            self.isFinal = isFinal
        }
    }

    public private(set) var segments: [Segment] = []

    public init() {}

    /// The pieces in spoken order, joined by single spaces.
    public var text: String {
        segments
            .sorted { lhs, rhs in
                if lhs.startSeconds == rhs.startSeconds {
                    return lhs.isFinal && !rhs.isFinal
                }
                return lhs.startSeconds < rhs.startSeconds
            }
            .map(\.text)
            .joined(separator: " ")
    }

    public mutating func update(with segment: Segment) {
        let clean = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        let normalized = Segment(
            text: clean,
            startSeconds: segment.startSeconds,
            durationSeconds: segment.durationSeconds,
            isFinal: segment.isFinal
        )
        segments.removeAll {
            (normalized.isFinal || !$0.isFinal) && $0.covers(normalized)
        }
        segments.append(normalized)
    }

    public mutating func reset() {
        segments.removeAll()
    }
}

extension DictationTranscript.Segment {
    /// Same start within 50 ms, or overlapping audio.
    fileprivate func covers(_ other: Self) -> Bool {
        if abs(startSeconds - other.startSeconds) < 0.05 { return true }
        let end = startSeconds + max(durationSeconds, 0.05)
        let otherEnd = other.startSeconds + max(other.durationSeconds, 0.05)
        return startSeconds < otherEnd && other.startSeconds < end
    }
}
