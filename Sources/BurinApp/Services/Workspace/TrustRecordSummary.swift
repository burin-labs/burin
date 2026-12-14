import Foundation
import BurinCore

struct TrustRecordSummary: Identifiable, Equatable, Codable {
    enum AutonomyTier: String, CaseIterable, Codable, Equatable, Identifiable {
        case shadow
        case suggest
        case actWithApproval = "act_with_approval"
        case actAuto = "act_auto"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .shadow:
                return String(localized: "Shadow")
            case .suggest:
                return String(localized: "Suggest")
            case .actWithApproval:
                return String(localized: "Act with approval")
            case .actAuto:
                return String(localized: "Act auto")
            }
        }
    }

    enum Outcome: String, CaseIterable, Codable, Equatable, Identifiable {
        case success
        case failure
        case denied
        case timeout

        var id: String { rawValue }

        var label: String { rawValue.capitalized }
    }

    indirect enum MetadataValue: Codable, Equatable {
        case string(String)
        case number(Double)
        case bool(Bool)
        case object([String: MetadataValue])
        case array([MetadataValue])
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([String: MetadataValue].self) {
                self = .object(value)
            } else if let value = try? container.decode([MetadataValue].self) {
                self = .array(value)
            } else {
                throw DecodingError.typeMismatch(
                    MetadataValue.self,
                    .init(codingPath: decoder.codingPath, debugDescription: "Unsupported trust metadata value")
                )
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .string(let value):
                try container.encode(value)
            case .number(let value):
                try container.encode(value)
            case .bool(let value):
                try container.encode(value)
            case .object(let value):
                try container.encode(value)
            case .array(let value):
                try container.encode(value)
            case .null:
                try container.encodeNil()
            }
        }
    }

    let schema: String
    let recordID: String
    let agent: String
    let action: String
    let approver: String?
    let outcome: Outcome
    let traceID: String
    let autonomyTier: AutonomyTier
    let timestamp: String
    let costUSD: Double?
    let metadata: [String: MetadataValue]

    var id: String { recordID }

    var timestampDate: Date? {
        SharedISO8601.date(from: timestamp)
    }

    var timestampText: String {
        guard let timestampDate else { return timestamp }
        return timestampDate.formatted(date: .abbreviated, time: .shortened)
    }

    var rawJSON: String {
        Self.prettyJSON(self)
    }

    func matches(
        selectedTiers: Set<AutonomyTier>,
        selectedOutcomes: Set<Outcome>
    ) -> Bool {
        let tierMatches = selectedTiers.isEmpty || selectedTiers.contains(autonomyTier)
        let outcomeMatches = selectedOutcomes.isEmpty || selectedOutcomes.contains(outcome)
        return tierMatches && outcomeMatches
    }

    static func decode(from text: String) throws -> [TrustRecordSummary] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let decoder = JSONDecoder()
        let rawData = Data(trimmed.utf8)
        if let records = try? decoder.decode([TrustRecordSummary].self, from: rawData) {
            return sortChronologically(records)
        }
        if let record = try? decoder.decode(TrustRecordSummary.self, from: rawData) {
            return [record]
        }

        let lines = trimmed
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return [] }
        let records = try lines.map { line in
            try decoder.decode(TrustRecordSummary.self, from: Data(line.utf8))
        }
        return sortChronologically(records)
    }

    static func latest(_ records: [TrustRecordSummary], limit: Int) -> [TrustRecordSummary] {
        guard records.count > limit else { return sortChronologically(records) }
        return Array(sortChronologically(records).suffix(limit))
    }

    static func sortChronologically(_ records: [TrustRecordSummary]) -> [TrustRecordSummary] {
        records.sorted { lhs, rhs in
            switch compareTimestamps(lhs.timestampDate, rhs.timestampDate) {
            case .orderedAscending:
                return true
            case .orderedDescending:
                return false
            case .orderedSame:
                if lhs.timestamp != rhs.timestamp {
                    return lhs.timestamp < rhs.timestamp
                }
                if lhs.agent != rhs.agent {
                    return lhs.agent < rhs.agent
                }
                return lhs.recordID < rhs.recordID
            }
        }
    }

    private static func compareTimestamps(_ lhs: Date?, _ rhs: Date?) -> ComparisonResult {
        switch (lhs, rhs) {
        case let (lhs?, rhs?):
            if lhs < rhs {
                return .orderedAscending
            }
            if lhs > rhs {
                return .orderedDescending
            }
            return .orderedSame
        case (_?, nil):
            return .orderedAscending
        case (nil, _?):
            return .orderedDescending
        case (nil, nil):
            return .orderedSame
        }
    }

    private static func prettyJSON<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard
            let data = try? encoder.encode(value),
            let text = String(data: data, encoding: .utf8)
        else {
            return String(describing: value)
        }
        return text
    }

    enum CodingKeys: String, SnakeCaseCodingKey {
        case schema, recordID, agent, action, approver, outcome, traceID, autonomyTier, timestamp, costUSD,
            metadata
    }
}
