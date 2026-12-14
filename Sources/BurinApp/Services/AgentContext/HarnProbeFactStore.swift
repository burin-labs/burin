//
//  HarnProbeFactStore.swift
//  burin
//
//  Read-only view over Harn's project fact ledger for probe-derived facts.
//

import Foundation
import BurinCore

struct HarnProbeFact: Identifiable, Equatable {
    let id: String
    let claim: String
    let probeKind: String?
    let command: String?
    let storedAt: Date
    let confidence: Double?
    let evidence: [Evidence]

    struct Evidence: Equatable, Identifiable {
        let id: String
        let kind: String?
        let ref: String?
        let snippet: String?
    }
}

struct HarnProbeFactStore {
    private let fileManager: FileManager

    init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    func listProbeFacts(projectRoot: String) -> [HarnProbeFact] {
        guard let data = fileManager.contents(atPath: factsLedgerPath(projectRoot: projectRoot)) else {
            return []
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        let decoder = JSONDecoder()
        return text
            .split(whereSeparator: \.isNewline)
            .compactMap { line -> HarnProbeFact? in
                guard let data = String(line).data(using: .utf8),
                      let event = try? decoder.decode(HarnFactStoreEvent.self, from: data),
                      event.type == "store",
                      event.value.schema == "harn.fact.v1",
                      event.value.provenance?.source == "probe",
                      let storedAt = Self.parseHarnDate(event.storedAtRaw) else {
                    return nil
                }
                return event.probeFact(storedAt: storedAt)
            }
            .sorted { $0.storedAt > $1.storedAt }
    }

    func listRecentProbeFacts(projectRoot: String, limit: Int = 12) -> [HarnProbeFact] {
        Array(listProbeFacts(projectRoot: projectRoot).prefix(max(0, limit)))
    }

    private func factsLedgerPath(projectRoot: String) -> String {
        let root = URL(fileURLWithPath: projectRoot, isDirectory: true)
        return root
            .appendingPathComponent(".harn/memory/project/facts/events.jsonl", isDirectory: false)
            .path
    }

    private static func parseHarnDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }
}

private struct HarnFactStoreEvent: Decodable {
    let type: String
    let id: String
    let value: HarnFactValue
    let storedAtRaw: String

    func probeFact(storedAt: Date) -> HarnProbeFact {
        HarnProbeFact(
            id: value.id ?? id,
            claim: value.claim,
            probeKind: value.provenance?.probeKind,
            command: value.provenance?.command,
            storedAt: storedAt,
            confidence: value.confidence,
            evidence: value.evidence.enumerated().map { index, item in
                HarnProbeFact.Evidence(
                    id: item.ref ?? "\(value.id ?? id)-\(index)",
                    kind: item.kind,
                    ref: item.ref,
                    snippet: item.snippet
                )
            }
        )
    }

    enum CodingKeys: String, CodingKey {
        case type
        case id
        case value
        case storedAtRaw = "stored_at"
    }
}

private struct HarnFactValue: Decodable {
    let schema: String
    let id: String?
    let claim: String
    let confidence: Double?
    let evidence: [HarnFactEvidence]
    let provenance: HarnFactProvenance?
}

private struct HarnFactEvidence: Decodable {
    let kind: String?
    let ref: String?
    let snippet: String?
}

private struct HarnFactProvenance: Decodable {
    let source: String?
    let probeKind: String?
    let command: String?

    enum CodingKeys: String, SnakeCaseCodingKey { case source, probeKind, command }
}
