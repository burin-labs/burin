//
//  SymbolRecordProjectPayload.swift
//  BurinCore
//
//  Shared project.* host payload formatting for symbol records.
//

extension SymbolRecord {
    func projectHostPayload(score: Double? = nil, matchedKeywords: [String] = []) -> ACPValue {
        var payload: [String: ACPValue] = [
            "name": .string(name),
            "kind": .string(kind.rawValue),
            "file_path": .string(filePath),
            "line": .int(line),
            "signature": .string(signature),
            "container": .string(container ?? ""),
            "importance": .double(importanceScore),
            "ref_count": .int(referenceCount)
        ]
        if let score {
            payload["score"] = .double(score)
            payload["matched_keywords"] = .array(matchedKeywords.sorted().map { .string($0) })
        }
        return .object(payload)
    }
}
